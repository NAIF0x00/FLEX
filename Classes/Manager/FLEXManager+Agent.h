//
//  FLEXManager+Agent.h
//  FLEX
//
//  Public API for the FLEX Agent Bridge: a small HTTP/JSON server that lets an
//  external AI agent read FLEX's state (views, network, defaults, objects,
//  files, databases) programmatically instead of a human using the toolbar.
//

#import "FLEXManager.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXManager (Agent)

/// Whether the agent bridge server is currently listening.
@property (nonatomic, readonly) BOOL isAgentServerRunning;

/// The port the agent server is (or will be) bound to. Defaults to 8081.
@property (nonatomic, readonly) uint16_t agentServerPort;

/// Starts the agent bridge on the default port (8081), loopback-only.
/// @return YES on success. See -startAgentServerOnPort:loopbackOnly:authToken:error:
/// for failure details.
- (BOOL)startAgentServer;

/// Starts the agent bridge with full configuration.
/// @param port The TCP port to listen on.
/// @param loopbackOnly When YES, binds 127.0.0.1 only (reach it via a USB
///        port-forward such as `iproxy 8081 8081`). When NO, binds all
///        interfaces so the agent can connect over Wi-Fi.
/// @param authToken When non-nil, every request must send a matching
///        `X-FLEX-Token` header. Pass nil to disable auth.
/// @param error Populated on failure (e.g. the port is already in use).
- (BOOL)startAgentServerOnPort:(uint16_t)port
                  loopbackOnly:(BOOL)loopbackOnly
                     authToken:(nullable NSString *)authToken
                         error:(NSError **)error;

/// Stops the agent bridge server if running.
- (void)stopAgentServer;

@end

NS_ASSUME_NONNULL_END
