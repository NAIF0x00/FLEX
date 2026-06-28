//
//  FLEXAgentServer.m
//  FLEX
//

#import "FLEXAgentServer.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>

static NSString *const FLEXAgentServerErrorDomain = @"FLEXAgentServer";

/// Cap on the bytes we will buffer for a single request, to avoid a hostile
/// or buggy client exhausting memory. Bodies (e.g. SQL queries) are tiny.
static const NSUInteger kFLEXAgentMaxRequestBytes = 4 * 1024 * 1024;

#pragma mark - Request / Response models

@interface FLEXAgentRequest ()
@property (nonatomic, readwrite) NSString *method;
@property (nonatomic, readwrite) NSString *path;
@property (nonatomic, readwrite) NSDictionary<NSString *, NSString *> *query;
@property (nonatomic, readwrite) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, readwrite) NSData *body;
@end

@implementation FLEXAgentRequest
@end

@implementation FLEXAgentResponse

+ (instancetype)json:(id)object {
    return [self json:object status:200];
}

+ (instancetype)json:(id)object status:(NSInteger)status {
    FLEXAgentResponse *response = [self new];
    response.statusCode = status;
    response.contentType = @"application/json; charset=utf-8";

    NSData *data = nil;
    if ([NSJSONSerialization isValidJSONObject:object]) {
        data = [NSJSONSerialization dataWithJSONObject:object
                                               options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                 error:nil];
    }
    if (!data) {
        // Last-resort payload so we never emit a malformed body.
        data = [@"{\"error\":\"response was not JSON-serializable\"}"
                dataUsingEncoding:NSUTF8StringEncoding];
        response.statusCode = 500;
    }
    response.body = data;
    return response;
}

+ (instancetype)error:(NSString *)message status:(NSInteger)status {
    return [self json:@{ @"error": message ?: @"unknown error" } status:status];
}

@end

#pragma mark - Server

@interface FLEXAgentServer ()
@property (nonatomic) int listenFD;
@property (nonatomic, strong) dispatch_source_t acceptSource;
@property (nonatomic, strong) dispatch_queue_t acceptQueue;
@property (nonatomic, strong) dispatch_queue_t connectionQueue;
@property (nonatomic, readwrite, getter=isRunning) BOOL running;
@end

@implementation FLEXAgentServer

- (instancetype)init {
    self = [super init];
    if (self) {
        _port = 8081;
        _loopbackOnly = YES;
        _listenFD = -1;
        _acceptQueue = dispatch_queue_create("com.flex.agent.accept", DISPATCH_QUEUE_SERIAL);
        _connectionQueue = dispatch_queue_create("com.flex.agent.conn", DISPATCH_QUEUE_CONCURRENT);
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

#pragma mark Lifecycle

- (BOOL)start:(NSError **)error {
    if (self.running) {
        return YES;
    }
    if (!self.routeHandler) {
        if (error) {
            *error = [NSError errorWithDomain:FLEXAgentServerErrorDomain code:1 userInfo:@{
                NSLocalizedDescriptionKey: @"No routeHandler was set on the agent server."
            }];
        }
        return NO;
    }

    int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) {
        return [self failWith:error code:2 message:@"socket() failed"];
    }

    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(self.port);
    addr.sin_addr.s_addr = self.loopbackOnly ? htonl(INADDR_LOOPBACK) : htonl(INADDR_ANY);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return [self failWith:error code:3
                      message:[NSString stringWithFormat:@"bind() failed on port %u (in use?)", self.port]];
    }

    if (listen(fd, 16) < 0) {
        close(fd);
        return [self failWith:error code:4 message:@"listen() failed"];
    }

    self.listenFD = fd;

    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, self.acceptQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(source, ^{
        [weakSelf acceptConnection];
    });
    dispatch_source_set_cancel_handler(source, ^{
        close(fd);
    });
    self.acceptSource = source;
    dispatch_resume(source);

    self.running = YES;
    return YES;
}

- (void)stop {
    if (!self.running && self.listenFD < 0) {
        return;
    }
    self.running = NO;
    if (self.acceptSource) {
        dispatch_source_cancel(self.acceptSource);
        self.acceptSource = nil;
    }
    self.listenFD = -1;
}

- (BOOL)failWith:(NSError **)error code:(NSInteger)code message:(NSString *)message {
    if (error) {
        *error = [NSError errorWithDomain:FLEXAgentServerErrorDomain code:code userInfo:@{
            NSLocalizedDescriptionKey: message
        }];
    }
    return NO;
}

#pragma mark Accept / serve

- (void)acceptConnection {
    struct sockaddr_in clientAddr = {0};
    socklen_t len = sizeof(clientAddr);
    int clientFD = accept(self.listenFD, (struct sockaddr *)&clientAddr, &len);
    if (clientFD < 0) {
        return;
    }

    int yes = 1;
    setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.connectionQueue, ^{
        [weakSelf serveConnection:clientFD];
        close(clientFD);
    });
}

- (void)serveConnection:(int)fd {
    NSData *requestData = [self readRequestFromFD:fd];
    if (!requestData) {
        [self writeResponse:[FLEXAgentResponse error:@"malformed or oversized request" status:400] toFD:fd];
        return;
    }

    FLEXAgentRequest *request = [self parseRequest:requestData];
    if (!request) {
        [self writeResponse:[FLEXAgentResponse error:@"could not parse request" status:400] toFD:fd];
        return;
    }

    // Optional token auth.
    if (self.authToken.length) {
        NSString *provided = request.headers[@"x-flex-token"];
        if (![provided isEqualToString:self.authToken]) {
            [self writeResponse:[FLEXAgentResponse error:@"missing or invalid X-FLEX-Token" status:401] toFD:fd];
            return;
        }
    }

    FLEXAgentResponse *response = nil;
    @try {
        response = self.routeHandler(request);
    } @catch (NSException *exception) {
        response = [FLEXAgentResponse error:
                    [NSString stringWithFormat:@"handler raised %@: %@", exception.name, exception.reason]
                                    status:500];
    }
    if (!response) {
        response = [FLEXAgentResponse error:@"no response produced" status:500];
    }
    [self writeResponse:response toFD:fd];
}

/// Reads the full request: headers up to CRLFCRLF, then Content-Length bytes.
- (NSData *)readRequestFromFD:(int)fd {
    NSMutableData *buffer = [NSMutableData data];
    char chunk[8192];
    NSRange headerEnd = NSMakeRange(NSNotFound, 0);
    NSData *terminator = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];

    // Read until we have the full header block.
    while (headerEnd.location == NSNotFound) {
        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
        if (n <= 0) {
            return nil;
        }
        [buffer appendBytes:chunk length:n];
        if (buffer.length > kFLEXAgentMaxRequestBytes) {
            return nil;
        }
        headerEnd = [buffer rangeOfData:terminator options:0 range:NSMakeRange(0, buffer.length)];
    }

    NSUInteger bodyStart = headerEnd.location + terminator.length;
    NSData *headerData = [buffer subdataWithRange:NSMakeRange(0, headerEnd.location)];
    NSUInteger contentLength = [self contentLengthFromHeaderData:headerData];

    // Read the remainder of the body if needed.
    while (buffer.length - bodyStart < contentLength) {
        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
        if (n <= 0) {
            break;
        }
        [buffer appendBytes:chunk length:n];
        if (buffer.length > kFLEXAgentMaxRequestBytes) {
            return nil;
        }
    }

    return buffer;
}

- (NSUInteger)contentLengthFromHeaderData:(NSData *)headerData {
    NSString *headers = [[NSString alloc] initWithData:headerData encoding:NSUTF8StringEncoding] ?: @"";
    for (NSString *line in [headers componentsSeparatedByString:@"\r\n"]) {
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) {
            continue;
        }
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        if ([name isEqualToString:@"content-length"]) {
            NSString *value = [[line substringFromIndex:colon.location + 1]
                               stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            return (NSUInteger)MAX(0, value.integerValue);
        }
    }
    return 0;
}

- (FLEXAgentRequest *)parseRequest:(NSData *)data {
    NSData *terminator = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange headerEnd = [data rangeOfData:terminator options:0 range:NSMakeRange(0, data.length)];
    if (headerEnd.location == NSNotFound) {
        return nil;
    }

    NSData *headerData = [data subdataWithRange:NSMakeRange(0, headerEnd.location)];
    NSString *headerString = [[NSString alloc] initWithData:headerData encoding:NSUTF8StringEncoding];
    if (!headerString) {
        return nil;
    }

    NSArray<NSString *> *lines = [headerString componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) {
        return nil;
    }

    // Request line: METHOD SP target SP HTTP/1.1
    NSArray<NSString *> *requestLine = [lines.firstObject componentsSeparatedByString:@" "];
    if (requestLine.count < 2) {
        return nil;
    }

    FLEXAgentRequest *request = [FLEXAgentRequest new];
    request.method = requestLine[0].uppercaseString;

    NSString *target = requestLine[1];
    NSString *path = target;
    NSMutableDictionary<NSString *, NSString *> *query = [NSMutableDictionary dictionary];
    NSRange q = [target rangeOfString:@"?"];
    if (q.location != NSNotFound) {
        path = [target substringToIndex:q.location];
        NSString *queryString = [target substringFromIndex:q.location + 1];
        for (NSString *pair in [queryString componentsSeparatedByString:@"&"]) {
            if (!pair.length) {
                continue;
            }
            NSRange eq = [pair rangeOfString:@"="];
            NSString *key, *value;
            if (eq.location == NSNotFound) {
                key = pair;
                value = @"";
            } else {
                key = [pair substringToIndex:eq.location];
                value = [pair substringFromIndex:eq.location + 1];
            }
            key = [key stringByRemovingPercentEncoding] ?: key;
            value = [value stringByRemovingPercentEncoding] ?: value;
            query[key] = value;
        }
    }
    request.path = [path stringByRemovingPercentEncoding] ?: path;
    request.query = query;

    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *line = lines[i];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) {
            continue;
        }
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:colon.location + 1]
                           stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        headers[name] = value;
    }
    request.headers = headers;

    NSUInteger bodyStart = headerEnd.location + terminator.length;
    request.body = bodyStart < data.length
        ? [data subdataWithRange:NSMakeRange(bodyStart, data.length - bodyStart)]
        : [NSData data];

    return request;
}

- (void)writeResponse:(FLEXAgentResponse *)response toFD:(int)fd {
    NSData *body = response.body ?: [NSData data];
    NSString *status = [self reasonPhraseForStatus:response.statusCode];
    NSString *header = [NSString stringWithFormat:
        @"HTTP/1.1 %ld %@\r\n"
        @"Content-Type: %@\r\n"
        @"Content-Length: %lu\r\n"
        @"Access-Control-Allow-Origin: *\r\n"
        @"Connection: close\r\n"
        @"\r\n",
        (long)response.statusCode, status,
        response.contentType ?: @"application/octet-stream",
        (unsigned long)body.length];

    NSMutableData *out = [[header dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [out appendData:body];
    [self writeAll:out toFD:fd];
}

- (void)writeAll:(NSData *)data toFD:(int)fd {
    const uint8_t *bytes = data.bytes;
    NSUInteger total = data.length;
    NSUInteger sent = 0;
    while (sent < total) {
        ssize_t n = send(fd, bytes + sent, total - sent, 0);
        if (n <= 0) {
            break;
        }
        sent += n;
    }
}

- (NSString *)reasonPhraseForStatus:(NSInteger)status {
    switch (status) {
        case 200: return @"OK";
        case 400: return @"Bad Request";
        case 401: return @"Unauthorized";
        case 404: return @"Not Found";
        case 500: return @"Internal Server Error";
        default:  return @"Status";
    }
}

@end
