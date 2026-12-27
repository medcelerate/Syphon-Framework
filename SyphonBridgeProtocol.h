/*
    SyphonBridgeProtocol.h
    Syphon

    The XPC interface between a sandboxed process using Syphon and SyphonBridge.xpc,
    the unsandboxed service which speaks the regular Syphon protocol on its behalf.

    A sandboxed process can receive Syphon's distributed notifications and can open
    IOSurfaces, but it can't post server announcements or create/look up the named
    CFMessagePorts Syphon uses for messaging. Those parts are delegated to the bridge
    over NSXPCConnection, with IOSurfaces passed as objects.

    This header is private to the framework and the bridge.
 */

#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <IOSurface/IOSurfaceObjC.h>

NS_ASSUME_NONNULL_BEGIN

#define kSyphonBridgeServiceName @"info.v002.Syphon.Bridge"
#define kSyphonBridgeProtocolVersion 1U

/*
 Implemented by the sandboxed process, called by the bridge.
 */
@protocol SyphonBridgeHost <NSObject>
// A server this process publishes through the bridge gained its first or lost its last client
- (void)bridgedServer:(NSString *)uuid hasClients:(BOOL)hasClients;
// The clients of a server this process publishes through the bridge. If the bridge is restarted
// they are given back to it using -restoreClientsOfServer:... so they carry on receiving frames.
- (void)bridgedServer:(NSString *)uuid infoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients;
// A server this process is attached to has a new surface (or none)
- (void)remoteServer:(NSString *)uuid didChangeSurface:(nullable IOSurface *)surface;
- (void)remoteServerDidPublishFrame:(NSString *)uuid;
- (void)remoteServerDidRetire:(NSString *)uuid;
@end

/*
 Implemented by the bridge, called by the sandboxed process.
 */
@protocol SyphonBridgeService <NSObject>
- (void)pingWithReply:(void (^)(NSUInteger protocolVersion))reply;

// Publishing: the bridge becomes the messaging endpoint for the server with this UUID
- (void)startServer:(NSString *)uuid reply:(void (^)(BOOL started))reply;
// Supplying a description makes the server public: the bridge announces it, and announces changes
- (void)updateServer:(NSString *)uuid description:(NSDictionary<NSString *, id> *)description;
- (void)setSurface:(nullable IOSurface *)surface forServer:(NSString *)uuid;
- (void)publishFrameForServer:(NSString *)uuid;
- (void)stopServer:(NSString *)uuid;
- (void)restoreClientsOfServer:(NSString *)uuid infoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients;

// Receiving: the bridge registers with the server as a client and forwards what it is sent
- (void)attachToServer:(NSString *)uuid wantsFrames:(BOOL)wantsFrames;
- (void)detachFromServer:(NSString *)uuid;
@end

NSXPCInterface *SyphonBridgeServiceInterface(void);
NSXPCInterface *SyphonBridgeHostInterface(void);

NS_ASSUME_NONNULL_END
