/*
    SyphonBridgeSession.h
    SyphonBridge

    One sandboxed process's use of the bridge.
 */

#import <Foundation/Foundation.h>
#import "SyphonBridgeProtocol.h"

@interface SyphonBridgeSession : NSObject <SyphonBridgeService>
- (instancetype)initWithHost:(id<SyphonBridgeHost>)host;
// Retires every server and leaves every server the process was using
- (void)invalidate;
@end
