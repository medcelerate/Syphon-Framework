/*
    SyphonBridgePortTransport.h
    Syphon

    Carries the SyphonBridgeService / SyphonBridgeHost protocols over a pair of CFMessagePorts,
    for processes which can't use the XPC service embedded in the framework - that is, apps in the
    Mac App Store, where everything in the app must be sandboxed. Those reach a bridge running as a
    launchd agent, installed by any unsandboxed app which uses this framework.

    A sandboxed process may only create and look up Mach service names which begin with one of its
    application groups, so the ports are named for the app's group. The agent is not sandboxed and
    can use any name. Surfaces are passed by IOSurfaceID.

    Private to the framework and the bridge.
 */

#import <Foundation/Foundation.h>
#import "SyphonBridgeProtocol.h"

NS_ASSUME_NONNULL_BEGIN

// Posted by a sandboxed process which wants a bridge. The object is the name of its port,
// "<application group>.SyB.<unique>". The agent answers on that port from one named the same plus ".b".
#define SyphonBridgeRequestNotification @"info.v002.Syphon.BridgeRequest"
// Posted by the agent when it starts
#define SyphonBridgeAvailableNotification @"info.v002.Syphon.BridgeAvailable"
#define kSyphonBridgePortNameInfix @".SyB."
#define kSyphonBridgePortNameAgentSuffix @".b"
// Sent by the agent once its port exists
#define kSyphonBridgePortMessageHello 100

@interface SyphonBridgePortChannel : NSObject
- (nullable instancetype)initWithLocalName:(NSString *)name;
@property (readonly) NSString *localName;
// Called on a private serial queue. Return a value only for messages which were sent with -request:
@property (copy, nullable) NSArray * _Nullable (^handler)(SInt32 msgid, NSArray * _Nullable args);
// Called once if the remote port goes away
@property (copy, nullable) void (^invalidationHandler)(void);
- (BOOL)connectToRemoteName:(NSString *)name;
// Messages are delivered in the order these are called
- (void)send:(SInt32)msgid args:(nullable NSArray *)args;
- (nullable NSArray *)request:(SInt32)msgid args:(nullable NSArray *)args timeout:(CFTimeInterval)timeout;
- (void)invalidate;
@end

// Stand-ins for the far side
@interface SyphonBridgePortServiceProxy : NSObject <SyphonBridgeService>
- (instancetype)initWithChannel:(SyphonBridgePortChannel *)channel;
@end

@interface SyphonBridgePortHostProxy : NSObject <SyphonBridgeHost>
- (instancetype)initWithChannel:(SyphonBridgePortChannel *)channel;
@end

// Deliver a received message to the real object
NSArray * _Nullable SyphonBridgePortDispatchToService(id<SyphonBridgeService> service, SInt32 msgid, NSArray * _Nullable args);
void SyphonBridgePortDispatchToHost(id<SyphonBridgeHost> host, SInt32 msgid, NSArray * _Nullable args);

NS_ASSUME_NONNULL_END
