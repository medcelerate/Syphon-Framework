/*
    SyphonBridgeConnection.h
    Syphon

    The framework's connection to SyphonBridge.xpc. Private.
 */

#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import "SyphonBridgeProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@protocol SyphonBridgeRestartHandling <NSObject>
// The bridge process was restarted and has lost its state: send it again
- (void)bridgeDidRestart;
@end

@protocol SyphonBridgeServerEndpoint <SyphonBridgeRestartHandling>
- (void)bridgeSetHasClients:(BOOL)hasClients;
- (void)bridgeSetInfoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients;
@end

@protocol SyphonBridgeClientEndpoint <SyphonBridgeRestartHandling>
- (void)bridgeDidChangeSurface:(nullable IOSurface *)surface;
- (void)bridgeDidPublishFrame;
- (void)bridgeDidRetire;
@end

@interface SyphonBridgeConnection : NSObject
/*
 Returns nil unless this process needs the bridge (it is sandboxed) and the bridge can be reached,
 in which case all Syphon messaging in this process goes through it.

 The decision is made once. It can be forced either way with the environment variable
 SYPHON_USE_BRIDGE (1 or 0) or the SyphonUseBridge key in the main bundle's Info.plist.
 */
+ (nullable SyphonBridgeConnection *)sharedConnection;

// Messages are delivered in the order they are sent
@property (readonly) id<SyphonBridgeService> service;
// Blocks until any reply block has been called
@property (readonly) id<SyphonBridgeService> synchronousService;

// Endpoints are not retained
- (void)addServer:(id<SyphonBridgeServerEndpoint>)server forUUID:(NSString *)uuid;
- (void)removeServerForUUID:(NSString *)uuid;
- (void)addClient:(id<SyphonBridgeClientEndpoint>)client forUUID:(NSString *)uuid;
- (void)removeClientForUUID:(NSString *)uuid;
@end

NS_ASSUME_NONNULL_END
