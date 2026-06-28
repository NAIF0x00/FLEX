//
//  FLEXAgentServer.h
//  FLEX
//
//  A tiny, dependency-free HTTP/1.1 server that lets an external AI agent
//  query FLEX's state as JSON instead of a human driving the GUI toolbar.
//
//  This class is intentionally generic: it only knows how to accept
//  connections, parse a request, and hand it to a routing block. All
//  FLEX-specific behavior lives in FLEXAgentBridge.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A parsed inbound HTTP request handed to the routing block.
@interface FLEXAgentRequest : NSObject
/// Uppercased HTTP method, e.g. @c "GET".
@property (nonatomic, readonly) NSString *method;
/// The path component of the request line, e.g. @c "/flex/views".
@property (nonatomic, readonly) NSString *path;
/// Decoded query parameters, e.g. @c {@"ptr": @"0x10c..."}.
@property (nonatomic, readonly) NSDictionary<NSString *, NSString *> *query;
/// Lowercased header names mapped to their values.
@property (nonatomic, readonly) NSDictionary<NSString *, NSString *> *headers;
/// The raw request body, or an empty data object.
@property (nonatomic, readonly) NSData *body;
@end

/// A response produced by the routing block.
@interface FLEXAgentResponse : NSObject
@property (nonatomic) NSInteger statusCode;
@property (nonatomic, copy) NSString *contentType;
@property (nonatomic, copy) NSData *body;

/// Serializes @c object (NSDictionary/NSArray/etc.) as JSON with status 200.
+ (instancetype)json:(id)object;
/// Serializes @c object as JSON with the given status code.
+ (instancetype)json:(id)object status:(NSInteger)status;
/// A JSON error payload @c {"error": message} with the given status.
+ (instancetype)error:(NSString *)message status:(NSInteger)status;
@end

/// Block invoked on a background queue for every request. Must be thread safe;
/// handlers that touch UIKit are responsible for hopping to the main thread.
typedef FLEXAgentResponse * _Nonnull (^FLEXAgentRouteHandler)(FLEXAgentRequest *request);

@interface FLEXAgentServer : NSObject

/// The port the server listens on. Defaults to 8081. Set before -start.
@property (nonatomic) uint16_t port;

/// When YES (the default) the socket binds to loopback only (127.0.0.1), which
/// means the agent must reach the device over a USB port-forward (e.g. iproxy).
/// Set to NO to bind all interfaces so the agent can connect over Wi-Fi.
@property (nonatomic) BOOL loopbackOnly;

/// If set, every request must carry a matching @c X-FLEX-Token header,
/// otherwise the server replies 401. Nil (the default) disables auth.
@property (nonatomic, copy, nullable) NSString *authToken;

/// The block that turns a request into a response. Required before -start.
@property (nonatomic, copy, nullable) FLEXAgentRouteHandler routeHandler;

@property (nonatomic, readonly, getter=isRunning) BOOL running;

/// Starts listening. Returns NO and populates @c error on failure
/// (e.g. the port is already in use or no route handler was set).
- (BOOL)start:(NSError **)error;
- (void)stop;

@end

NS_ASSUME_NONNULL_END
