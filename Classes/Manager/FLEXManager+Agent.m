//
//  FLEXManager+Agent.m
//  FLEX
//

#import "FLEXManager+Agent.h"
#import "FLEXManager+Networking.h"
#import "FLEXAgentServer.h"
#import "FLEXAgentBridge.h"

@implementation FLEXManager (Agent)

/// The category owns a single process-wide server instance.
static FLEXAgentServer *sharedAgentServer = nil;

- (BOOL)isAgentServerRunning {
    return sharedAgentServer.isRunning;
}

- (uint16_t)agentServerPort {
    return sharedAgentServer ? sharedAgentServer.port : 8081;
}

- (BOOL)startAgentServer {
    return [self startAgentServerOnPort:8081 loopbackOnly:YES authToken:nil error:NULL];
}

- (BOOL)startAgentServerOnPort:(uint16_t)port
                  loopbackOnly:(BOOL)loopbackOnly
                     authToken:(NSString *)authToken
                         error:(NSError **)error {
    if (sharedAgentServer.isRunning) {
        [sharedAgentServer stop];
    }

    FLEXAgentServer *server = [FLEXAgentServer new];
    server.port = port;
    server.loopbackOnly = loopbackOnly;
    server.authToken = authToken;
    server.routeHandler = ^FLEXAgentResponse *(FLEXAgentRequest *request) {
        return [FLEXAgentBridge handleRequest:request];
    };

    if (![server start:error]) {
        return NO;
    }
    sharedAgentServer = server;

    // The bridge exists so an agent can read network traffic without a human
    // toggling "Network History" in the GUI, so turn the recorder on by default.
    if (!self.isNetworkDebuggingEnabled) {
        self.networkDebuggingEnabled = YES;
    }
    return YES;
}

- (void)stopAgentServer {
    [sharedAgentServer stop];
    sharedAgentServer = nil;
}

@end
