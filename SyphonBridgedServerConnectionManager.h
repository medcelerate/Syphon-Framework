/*
    SyphonBridgedServerConnectionManager.h
    Syphon

    A SyphonServerConnectionManager for sandboxed processes, which has SyphonBridge.xpc
    do the messaging and the announcing. Private.
 */

#import "SyphonServerConnectionManager.h"
#import "SyphonBridgeConnection.h"

@interface SyphonBridgedServerConnectionManager : SyphonServerConnectionManager <SyphonBridgeServerEndpoint>
- (id)initWithUUID:(NSString *)uuid options:(NSDictionary<NSString *, id> *)options bridge:(SyphonBridgeConnection *)bridge;
@end
