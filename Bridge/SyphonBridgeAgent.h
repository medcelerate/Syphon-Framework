/*
    SyphonBridgeAgent.h
    SyphonBridge

    The bridge running as a launchd agent, for sandboxed processes which don't have it as an XPC service
    of their own. See SyphonBridgePortTransport.h.
 */

#import <Foundation/Foundation.h>

@interface SyphonBridgeAgent : NSObject
// Does not return
- (void)run;
@end
