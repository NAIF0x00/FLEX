//
//  FLEXAgentBridge.m
//  FLEX
//

#import "FLEXAgentBridge.h"
#import "FLEXUtility.h"
#import "FLEXRuntimeUtility.h"
#import "FLEXMirror.h"
#import "FLEXProperty.h"
#import "FLEXIvar.h"
#import "FLEXNetworkRecorder.h"
#import "FLEXNetworkTransaction.h"
#import "FLEXSQLiteDatabaseManager.h"
#import "FLEXSQLResult.h"
#import <UIKit/UIKit.h>

/// Defensive caps so a single query can never produce an enormous payload.
static const NSInteger kFLEXAgentMaxJSONDepth = 6;
static const NSUInteger kFLEXAgentMaxCollection = 500;
static const NSUInteger kFLEXAgentMaxBodyBytes = 2 * 1024 * 1024;
static const NSInteger kFLEXAgentDefaultViewDepth = 25;

@implementation FLEXAgentBridge

#pragma mark - Routing

+ (FLEXAgentResponse *)handleRequest:(FLEXAgentRequest *)request {
    NSString *path = request.path;

    if ([path isEqualToString:@"/"] || [path isEqualToString:@"/flex"]) {
        return [FLEXAgentResponse json:[self indexPayload]];
    }
    if ([path isEqualToString:@"/flex/info"]) {
        return [self onMain:^FLEXAgentResponse *{ return [FLEXAgentResponse json:[self infoPayload]]; }];
    }
    if ([path isEqualToString:@"/flex/views"]) {
        return [self onMain:^FLEXAgentResponse *{ return [self viewsResponse:request]; }];
    }
    if ([path isEqualToString:@"/flex/network"]) {
        return [self networkListResponse:request];
    }
    if ([path isEqualToString:@"/flex/network/body"]) {
        return [self networkBodyResponse:request];
    }
    if ([path isEqualToString:@"/flex/defaults"]) {
        return [self defaultsResponse:request];
    }
    if ([path isEqualToString:@"/flex/object"]) {
        return [self onMain:^FLEXAgentResponse *{ return [self objectResponse:request]; }];
    }
    if ([path isEqualToString:@"/flex/fs"]) {
        return [self filesystemResponse:request];
    }
    if ([path isEqualToString:@"/flex/file"]) {
        return [self fileReadResponse:request];
    }
    if ([path isEqualToString:@"/flex/db/tables"]) {
        return [self dbTablesResponse:request];
    }
    if ([path isEqualToString:@"/flex/db/query"]) {
        return [self dbQueryResponse:request];
    }

    return [FLEXAgentResponse error:[NSString stringWithFormat:@"unknown route: %@", path] status:404];
}

/// Synchronously runs a response-producing block on the main thread. View and
/// object handlers must do this because they touch UIKit / live object state.
+ (FLEXAgentResponse *)onMain:(FLEXAgentResponse *(^)(void))block {
    if (NSThread.isMainThread) {
        return block();
    }
    __block FLEXAgentResponse *result = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{ result = block(); });
    return result;
}

#pragma mark - Index / Info

+ (NSDictionary *)indexPayload {
    return @{
        @"service": @"FLEX Agent Bridge",
        @"description": @"Query FLEX's in-app state as JSON instead of using the GUI.",
        @"endpoints": @{
            @"GET /flex/info": @"App + device metadata",
            @"GET /flex/views": @"View hierarchy. Params: max_depth, frames=0|1",
            @"GET /flex/network": @"Recorded HTTP transactions. Params: limit, q (filter)",
            @"GET /flex/network/body": @"Request+response bodies. Params: id (required)",
            @"GET /flex/defaults": @"NSUserDefaults. Params: suite (optional), key (optional)",
            @"GET /flex/object": @"Reflect a live object. Params: ptr=0x... OR ref=app|delegate|keyWindow|rootVC",
            @"GET /flex/fs": @"List a directory or stat a path. Params: path (default: app sandbox)",
            @"GET /flex/file": @"Read a file. Params: path (required), max_bytes",
            @"GET /flex/db/tables": @"List SQLite tables. Params: path (required)",
            @"GET /flex/db/query": @"Query a SQLite DB. Params: path (required), table OR sql",
        }
    };
}

+ (NSDictionary *)infoPayload {
    UIApplication *app = UIApplication.sharedApplication;
    NSBundle *bundle = NSBundle.mainBundle;
    UIDevice *device = UIDevice.currentDevice;
    UIWindow *keyWindow = FLEXUtility.appKeyWindow;

    return @{
        @"bundleIdentifier": bundle.bundleIdentifier ?: NSNull.null,
        @"bundleName": bundle.infoDictionary[@"CFBundleName"] ?: NSNull.null,
        @"version": bundle.infoDictionary[@"CFBundleShortVersionString"] ?: NSNull.null,
        @"build": bundle.infoDictionary[@"CFBundleVersion"] ?: NSNull.null,
        @"bundlePath": bundle.bundlePath ?: NSNull.null,
        @"sandboxPath": NSHomeDirectory() ?: NSNull.null,
        @"systemName": device.systemName ?: NSNull.null,
        @"systemVersion": device.systemVersion ?: NSNull.null,
        @"deviceModel": device.model ?: NSNull.null,
        @"deviceName": device.name ?: NSNull.null,
        @"appState": @(app.applicationState),
        @"keyWindowClass": keyWindow ? NSStringFromClass(keyWindow.class) : NSNull.null,
        @"rootViewControllerClass": keyWindow.rootViewController
            ? NSStringFromClass(keyWindow.rootViewController.class) : NSNull.null,
        @"appDelegateClass": app.delegate ? NSStringFromClass(app.delegate.class) : NSNull.null,
    };
}

#pragma mark - View hierarchy

+ (FLEXAgentResponse *)viewsResponse:(FLEXAgentRequest *)request {
    NSInteger maxDepth = request.query[@"max_depth"]
        ? request.query[@"max_depth"].integerValue : kFLEXAgentDefaultViewDepth;
    BOOL includeFrames = ![request.query[@"frames"] isEqualToString:@"0"];

    NSMutableArray *windows = [NSMutableArray array];
    for (UIWindow *window in FLEXUtility.allWindows) {
        [windows addObject:[self serializeView:window depth:maxDepth includeFrames:includeFrames]];
    }
    return [FLEXAgentResponse json:@{ @"windows": windows }];
}

+ (NSDictionary *)serializeView:(UIView *)view depth:(NSInteger)depth includeFrames:(BOOL)includeFrames {
    NSMutableDictionary *node = [NSMutableDictionary dictionary];
    node[@"class"] = NSStringFromClass(view.class);
    node[@"address"] = [FLEXUtility pointerToString:(__bridge void *)view];
    node[@"hidden"] = @(view.hidden);
    node[@"alpha"] = @(view.alpha);
    node[@"userInteractionEnabled"] = @(view.userInteractionEnabled);

    if (includeFrames) {
        CGRect f = view.frame;
        node[@"frame"] = @{ @"x": @(f.origin.x), @"y": @(f.origin.y),
                            @"width": @(f.size.width), @"height": @(f.size.height) };
    }

    // Text-bearing views are the most useful thing for an agent reading a screen.
    if ([view respondsToSelector:@selector(text)]) {
        id text = [view valueForKey:@"text"];
        if ([text isKindOfClass:NSString.class] && [text length]) {
            node[@"text"] = text;
        }
    }
    if ([view isKindOfClass:UIButton.class]) {
        NSString *title = [(UIButton *)view titleForState:UIControlStateNormal];
        if (title.length) {
            node[@"title"] = title;
        }
    }
    if (view.accessibilityLabel.length) {
        node[@"accessibilityLabel"] = view.accessibilityLabel;
    }
    if (view.accessibilityIdentifier.length) {
        node[@"accessibilityIdentifier"] = view.accessibilityIdentifier;
    }

    UIViewController *vc = [FLEXUtility viewControllerForView:view];
    if (vc) {
        node[@"viewController"] = NSStringFromClass(vc.class);
    }

    if (depth > 0 && view.subviews.count) {
        NSMutableArray *subviews = [NSMutableArray array];
        for (UIView *subview in view.subviews) {
            [subviews addObject:[self serializeView:subview depth:depth - 1 includeFrames:includeFrames]];
        }
        node[@"subviews"] = subviews;
    } else if (view.subviews.count) {
        node[@"subviewsTruncated"] = @(view.subviews.count);
    }

    return node;
}

#pragma mark - Network

+ (FLEXAgentResponse *)networkListResponse:(FLEXAgentRequest *)request {
    NSArray<FLEXHTTPTransaction *> *transactions = FLEXNetworkRecorder.defaultRecorder.HTTPTransactions;
    NSString *filter = request.query[@"q"];
    NSUInteger limit = request.query[@"limit"] ? (NSUInteger)request.query[@"limit"].integerValue : 50;

    NSMutableArray *out = [NSMutableArray array];
    for (FLEXHTTPTransaction *tx in transactions) {
        if (filter.length && ![tx matchesQuery:filter]) {
            continue;
        }
        [out addObject:[self summarizeTransaction:tx]];
        if (out.count >= limit) {
            break;
        }
    }
    return [FLEXAgentResponse json:@{ @"count": @(out.count), @"transactions": out }];
}

+ (NSDictionary *)summarizeTransaction:(FLEXHTTPTransaction *)tx {
    NSURLRequest *req = tx.request;
    NSInteger status = -1;
    NSString *mime = nil;
    if ([tx.response isKindOfClass:NSHTTPURLResponse.class]) {
        status = [(NSHTTPURLResponse *)tx.response statusCode];
    }
    mime = tx.response.MIMEType;

    return @{
        @"id": tx.requestID ?: @"",
        @"url": req.URL.absoluteString ?: @"",
        @"method": req.HTTPMethod ?: @"GET",
        @"status": @(status),
        @"mime": mime ?: NSNull.null,
        @"state": [FLEXNetworkTransaction readableStringFromTransactionState:tx.state],
        @"duration": @(tx.duration),
        @"receivedBytes": @(tx.receivedDataLength),
        @"startTime": [self isoStringFromDate:tx.startTime],
    };
}

+ (FLEXAgentResponse *)networkBodyResponse:(FLEXAgentRequest *)request {
    NSString *requestID = request.query[@"id"];
    if (!requestID.length) {
        return [FLEXAgentResponse error:@"missing required param: id" status:400];
    }

    FLEXHTTPTransaction *match = nil;
    for (FLEXHTTPTransaction *tx in FLEXNetworkRecorder.defaultRecorder.HTTPTransactions) {
        if ([tx.requestID isEqualToString:requestID]) {
            match = tx;
            break;
        }
    }
    if (!match) {
        return [FLEXAgentResponse error:[NSString stringWithFormat:@"no transaction with id %@", requestID] status:404];
    }

    NSData *responseBody = [FLEXNetworkRecorder.defaultRecorder cachedResponseBodyForTransaction:match];
    NSDictionary *responseHeaders = @{};
    if ([match.response isKindOfClass:NSHTTPURLResponse.class]) {
        responseHeaders = [(NSHTTPURLResponse *)match.response allHeaderFields] ?: @{};
    }

    return [FLEXAgentResponse json:@{
        @"id": requestID,
        @"url": match.request.URL.absoluteString ?: @"",
        @"requestHeaders": match.request.allHTTPHeaderFields ?: @{},
        @"requestBody": [self decodeBody:match.cachedRequestBody],
        @"responseHeaders": responseHeaders,
        @"responseBody": [self decodeBody:responseBody],
    }];
}

/// Renders a data blob as UTF-8 text when possible, else truncated base64.
+ (id)decodeBody:(NSData *)data {
    if (!data.length) {
        return NSNull.null;
    }
    BOOL truncated = data.length > kFLEXAgentMaxBodyBytes;
    NSData *slice = truncated ? [data subdataWithRange:NSMakeRange(0, kFLEXAgentMaxBodyBytes)] : data;

    NSString *text = [[NSString alloc] initWithData:slice encoding:NSUTF8StringEncoding];
    if (text) {
        return @{ @"encoding": @"utf8", @"length": @(data.length),
                  @"truncated": @(truncated), @"text": text };
    }
    return @{ @"encoding": @"base64", @"length": @(data.length),
              @"truncated": @(truncated), @"base64": [slice base64EncodedStringWithOptions:0] };
}

#pragma mark - NSUserDefaults

+ (FLEXAgentResponse *)defaultsResponse:(FLEXAgentRequest *)request {
    NSString *suite = request.query[@"suite"];
    NSUserDefaults *defaults = suite.length
        ? [[NSUserDefaults alloc] initWithSuiteName:suite]
        : NSUserDefaults.standardUserDefaults;
    if (!defaults) {
        return [FLEXAgentResponse error:[NSString stringWithFormat:@"could not open suite %@", suite] status:404];
    }

    NSString *key = request.query[@"key"];
    if (key.length) {
        return [FLEXAgentResponse json:@{ @"key": key,
                                          @"value": [self jsonSafe:[defaults objectForKey:key] depth:kFLEXAgentMaxJSONDepth] }];
    }

    NSDictionary *all = defaults.dictionaryRepresentation;
    return [FLEXAgentResponse json:@{ @"suite": suite ?: @"standard",
                                      @"count": @(all.count),
                                      @"values": [self jsonSafe:all depth:kFLEXAgentMaxJSONDepth] }];
}

#pragma mark - Object explorer

+ (FLEXAgentResponse *)objectResponse:(FLEXAgentRequest *)request {
    id object = nil;
    NSString *ref = request.query[@"ref"];
    NSString *ptr = request.query[@"ptr"];

    if (ref.length) {
        object = [self objectForReference:ref];
        if (!object) {
            return [FLEXAgentResponse error:[NSString stringWithFormat:@"unknown ref: %@ (try app|delegate|keyWindow|rootVC)", ref] status:400];
        }
    } else if (ptr.length) {
        unsigned long long address = 0;
        NSScanner *scanner = [NSScanner scannerWithString:ptr];
        if ([ptr hasPrefix:@"0x"] || [ptr hasPrefix:@"0X"]) {
            [scanner scanHexLongLong:&address];
        } else {
            [scanner scanUnsignedLongLong:&address];
        }
        void *raw = (void *)(uintptr_t)address;
        if (!address || ![FLEXRuntimeUtility pointerIsValidObjcObject:raw]) {
            return [FLEXAgentResponse error:[NSString stringWithFormat:@"%@ is not a valid live object pointer", ptr] status:400];
        }
        object = (__bridge id)raw;
    } else {
        return [FLEXAgentResponse error:@"provide ptr=0x... or ref=app|delegate|keyWindow|rootVC" status:400];
    }

    return [FLEXAgentResponse json:[self reflectObject:object]];
}

+ (id)objectForReference:(NSString *)ref {
    UIWindow *keyWindow = FLEXUtility.appKeyWindow;
    if ([ref isEqualToString:@"app"]) {
        return UIApplication.sharedApplication;
    }
    if ([ref isEqualToString:@"delegate"]) {
        return UIApplication.sharedApplication.delegate;
    }
    if ([ref isEqualToString:@"keyWindow"]) {
        return keyWindow;
    }
    if ([ref isEqualToString:@"rootVC"]) {
        return keyWindow.rootViewController;
    }
    return nil;
}

+ (NSDictionary *)reflectObject:(id)object {
    NSMutableArray *ivars = [NSMutableArray array];
    NSMutableArray *properties = [NSMutableArray array];

    // Walk the class chain so inherited state is visible, stopping at NSObject.
    FLEXMirror *mirror = [FLEXMirror reflect:object];
    while (mirror && ![mirror.className isEqualToString:@"NSObject"]) {
        for (FLEXIvar *ivar in mirror.ivars) {
            if (ivars.count >= kFLEXAgentMaxCollection) { break; }
            id value = [self safeValue:^id{ return [ivar getPotentiallyUnboxedValue:object]; }];
            [ivars addObject:@{
                @"name": ivar.name ?: @"",
                @"type": ivar.typeEncoding ?: @"",
                @"definedOn": mirror.className,
                @"value": [self jsonSafe:value depth:2],
            }];
        }
        for (FLEXProperty *property in mirror.properties) {
            if (properties.count >= kFLEXAgentMaxCollection) { break; }
            id value = [self safeValue:^id{ return [property getPotentiallyUnboxedValue:object]; }];
            [properties addObject:@{
                @"name": property.name ?: @"",
                @"definedOn": mirror.className,
                @"value": [self jsonSafe:value depth:2],
            }];
        }
        mirror = mirror.superMirror;
    }

    return @{
        @"class": [FLEXRuntimeUtility safeClassNameForObject:object],
        @"address": [FLEXUtility pointerToString:(__bridge void *)object],
        @"description": [FLEXRuntimeUtility safeDescriptionForObject:object] ?: @"",
        @"ivars": ivars,
        @"properties": properties,
    };
}

/// Reflecting a getter can throw or crash on some objects; isolate it.
+ (id)safeValue:(id (^)(void))block {
    @try {
        return block();
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"<error: %@>", exception.reason];
    }
}

#pragma mark - Filesystem

+ (FLEXAgentResponse *)filesystemResponse:(FLEXAgentRequest *)request {
    NSString *path = request.query[@"path"] ?: NSHomeDirectory();
    NSFileManager *fm = NSFileManager.defaultManager;

    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir]) {
        return [FLEXAgentResponse error:[NSString stringWithFormat:@"no such path: %@", path] status:404];
    }

    if (!isDir) {
        return [FLEXAgentResponse json:@{ @"path": path, @"isDirectory": @NO,
                                          @"attributes": [self attributesForPath:path] }];
    }

    NSError *error = nil;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:path error:&error];
    if (error) {
        return [FLEXAgentResponse error:error.localizedDescription status:500];
    }

    NSMutableArray *entries = [NSMutableArray array];
    for (NSString *name in names) {
        if (entries.count >= kFLEXAgentMaxCollection) { break; }
        NSString *child = [path stringByAppendingPathComponent:name];
        BOOL childIsDir = NO;
        [fm fileExistsAtPath:child isDirectory:&childIsDir];
        NSDictionary *attrs = [fm attributesOfItemAtPath:child error:nil];
        [entries addObject:@{
            @"name": name,
            @"isDirectory": @(childIsDir),
            @"size": attrs[NSFileSize] ?: @0,
            @"modified": [self isoStringFromDate:attrs[NSFileModificationDate]],
        }];
    }
    return [FLEXAgentResponse json:@{ @"path": path, @"isDirectory": @YES,
                                      @"count": @(entries.count), @"entries": entries }];
}

+ (NSDictionary *)attributesForPath:(NSString *)path {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    return @{
        @"size": attrs[NSFileSize] ?: @0,
        @"modified": [self isoStringFromDate:attrs[NSFileModificationDate]],
        @"created": [self isoStringFromDate:attrs[NSFileCreationDate]],
        @"type": attrs[NSFileType] ?: NSNull.null,
    };
}

+ (FLEXAgentResponse *)fileReadResponse:(FLEXAgentRequest *)request {
    NSString *path = request.query[@"path"];
    if (!path.length) {
        return [FLEXAgentResponse error:@"missing required param: path" status:400];
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir] || isDir) {
        return [FLEXAgentResponse error:[NSString stringWithFormat:@"not a readable file: %@", path] status:404];
    }

    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
    if (error) {
        return [FLEXAgentResponse error:error.localizedDescription status:500];
    }
    NSUInteger maxBytes = request.query[@"max_bytes"]
        ? (NSUInteger)request.query[@"max_bytes"].integerValue : kFLEXAgentMaxBodyBytes;
    NSData *capped = data;
    if (maxBytes && data.length > maxBytes) {
        capped = [data subdataWithRange:NSMakeRange(0, maxBytes)];
    }

    return [FLEXAgentResponse json:@{ @"path": path,
                                      @"totalLength": @(data.length),
                                      @"content": [self decodeBody:capped] }];
}

#pragma mark - SQLite databases

+ (FLEXAgentResponse *)dbTablesResponse:(FLEXAgentRequest *)request {
    NSString *path = request.query[@"path"];
    if (!path.length) {
        return [FLEXAgentResponse error:@"missing required param: path" status:400];
    }
    FLEXSQLiteDatabaseManager *db = [FLEXSQLiteDatabaseManager managerForDatabase:path];
    if (!db) {
        return [FLEXAgentResponse error:[NSString stringWithFormat:@"could not open database: %@", path] status:500];
    }
    return [FLEXAgentResponse json:@{ @"path": path, @"tables": [db queryAllTables] ?: @[] }];
}

+ (FLEXAgentResponse *)dbQueryResponse:(FLEXAgentRequest *)request {
    NSString *path = request.query[@"path"];
    if (!path.length) {
        return [FLEXAgentResponse error:@"missing required param: path" status:400];
    }
    FLEXSQLiteDatabaseManager *db = [FLEXSQLiteDatabaseManager managerForDatabase:path];
    if (!db) {
        return [FLEXAgentResponse error:[NSString stringWithFormat:@"could not open database: %@", path] status:500];
    }

    // Raw SQL via ?sql=... or the request body; otherwise dump a whole table.
    NSString *sql = request.query[@"sql"];
    if (!sql.length && request.body.length) {
        sql = [[NSString alloc] initWithData:request.body encoding:NSUTF8StringEncoding];
    }

    if (sql.length) {
        FLEXSQLResult *result = [db executeStatement:sql arguments:@{}];
        if (result.isError) {
            return [FLEXAgentResponse error:result.message ?: @"query failed" status:400];
        }
        return [FLEXAgentResponse json:@{
            @"sql": sql,
            @"columns": result.columns ?: @[],
            @"rows": [self jsonSafe:(result.keyedRows ?: result.rows ?: @[]) depth:kFLEXAgentMaxJSONDepth],
            @"message": result.message ?: NSNull.null,
        }];
    }

    NSString *table = request.query[@"table"];
    if (!table.length) {
        return [FLEXAgentResponse error:@"provide table=... or sql=..." status:400];
    }
    NSArray<NSString *> *columns = [db queryAllColumnsOfTable:table];
    NSArray<NSArray *> *rows = [db queryAllDataInTable:table];

    NSMutableArray *keyed = [NSMutableArray array];
    for (NSArray *row in rows) {
        if (keyed.count >= kFLEXAgentMaxCollection) { break; }
        NSMutableDictionary *rowDict = [NSMutableDictionary dictionary];
        [columns enumerateObjectsUsingBlock:^(NSString *col, NSUInteger idx, BOOL *stop) {
            rowDict[col] = idx < row.count ? [self jsonSafe:row[idx] depth:2] : NSNull.null;
        }];
        [keyed addObject:rowDict];
    }

    return [FLEXAgentResponse json:@{
        @"table": table,
        @"columns": columns ?: @[],
        @"count": @(keyed.count),
        @"rows": keyed,
    }];
}

#pragma mark - JSON helpers

/// Recursively converts an arbitrary object graph into JSON-safe values,
/// capping depth and collection sizes and summarizing unknown classes.
+ (id)jsonSafe:(id)value depth:(NSInteger)depth {
    if (value == nil || value == NSNull.null) {
        return NSNull.null;
    }
    if ([value isKindOfClass:NSString.class]) {
        return value;
    }
    if ([value isKindOfClass:NSNumber.class]) {
        double d = [(NSNumber *)value doubleValue];
        return (isnan(d) || isinf(d)) ? [value description] : value;
    }
    if (depth <= 0) {
        return [FLEXRuntimeUtility summaryForObject:value] ?: [value description];
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id element in value) {
            if (out.count >= kFLEXAgentMaxCollection) {
                [out addObject:@"…(truncated)"];
                break;
            }
            [out addObject:[self jsonSafe:element depth:depth - 1]];
        }
        return out;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        for (id key in value) {
            if (out.count >= kFLEXAgentMaxCollection) { break; }
            NSString *keyString = [key isKindOfClass:NSString.class]
                ? key : ([FLEXRuntimeUtility summaryForObject:key] ?: [key description]);
            out[keyString] = [self jsonSafe:value[key] depth:depth - 1];
        }
        return out;
    }
    if ([value isKindOfClass:NSData.class]) {
        NSData *data = value;
        NSData *slice = data.length > 1024 ? [data subdataWithRange:NSMakeRange(0, 1024)] : data;
        return @{ @"__type__": @"NSData", @"length": @(data.length),
                  @"base64Prefix": [slice base64EncodedStringWithOptions:0] };
    }
    if ([value isKindOfClass:NSDate.class]) {
        return [self isoStringFromDate:value];
    }
    // Unknown object: give the agent enough to follow the reference if it wants.
    return @{
        @"__class__": [FLEXRuntimeUtility safeClassNameForObject:value],
        @"__address__": [FLEXUtility pointerToString:(__bridge void *)value],
        @"description": [FLEXRuntimeUtility summaryForObject:value] ?: @"",
    };
}

+ (id)isoStringFromDate:(NSDate *)date {
    if (![date isKindOfClass:NSDate.class]) {
        return NSNull.null;
    }
    static NSDateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSZ";
        formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    });
    return [formatter stringFromDate:date];
}

@end
