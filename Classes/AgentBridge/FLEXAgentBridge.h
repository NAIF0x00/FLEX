//
//  FLEXAgentBridge.h
//  FLEX
//
//  Translates HTTP requests from FLEXAgentServer into JSON snapshots of the
//  same state a human would browse in the FLEX GUI: the view hierarchy, the
//  network log, NSUserDefaults, live objects, the filesystem, and SQLite DBs.
//

#import "FLEXAgentServer.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXAgentBridge : NSObject

/// Routes a request to the appropriate capability handler and returns a
/// JSON response. Safe to call from a background queue; handlers that touch
/// UIKit hop to the main thread internally.
+ (FLEXAgentResponse *)handleRequest:(FLEXAgentRequest *)request;

@end

NS_ASSUME_NONNULL_END
