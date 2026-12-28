/*
    SyphonDirect.h
    Syphon

    A second way for servers and clients to find and message each other, which works between sandboxed
    processes with no helper at all - in particular between apps from the Mac App Store by different
    developers. Private.

    It uses the only things one sandboxed process may do which another, unrelated, sandboxed process
    can observe: post a distributed notification which has an object string but no userInfo, post a
    Darwin notification, and create a global IOSurface. Everything is carried in notification object
    strings, except frames, which are Darwin notifications so they don't need a client's main thread.

    Every server speaks it alongside the regular protocol (or the bridge). A client uses it only when
    it has no other way to reach a server. Processes using other versions of Syphon don't see it.
 */

#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>

NS_ASSUME_NONNULL_BEGIN

@interface SyphonDirectServer : NSObject
- (instancetype)initWithUUID:(NSString *)uuid;
// KVO-compliant
@property (readonly) BOOL hasClients;
// A public server announces itself, a private one only answers clients which already have its UUID
- (void)setServerDescription:(NSDictionary<NSString *, id> *)description isPublic:(BOOL)isPublic;
- (void)setSurfaceID:(IOSurfaceID)surfaceID;
- (void)publishNewFrame;
- (void)stop;
@end

@protocol SyphonDirectClientDelegate <NSObject>
// These are called on a private serial queue
- (void)directServerDidChangeSurfaceID:(IOSurfaceID)surfaceID;
- (void)directServerDidPublishFrame;
- (void)directServerDidRetire;
@end

@interface SyphonDirectClient : NSObject
- (instancetype)initWithServerUUID:(NSString *)uuid delegate:(id<SyphonDirectClientDelegate>)delegate;
- (void)stop;
@end

/*
 What SyphonServerDirectory has learned about how servers can be reached
 */
@interface SyphonDirectRegistry : NSObject
// Returns a server description if the object of a direct announcement is valid, and remembers the server speaks the direct protocol
+ (nullable NSDictionary<NSString *, id> *)descriptionForAnnouncement:(nullable id)object;
+ (void)noteRegularAnnouncementForUUID:(nullable NSString *)uuid;
+ (void)forgetUUID:(nullable NSString *)uuid;
+ (BOOL)serverSpeaksDirect:(NSString *)uuid;
+ (BOOL)serverSpeaksRegular:(NSString *)uuid;
+ (IOSurfaceID)lastSurfaceIDForUUID:(NSString *)uuid;
@end

// Notification names. All have no userInfo.
// A server is here or has changed. Object: JSON {"v","uuid","name","app","surface","public"}
extern NSString * const SyphonDirectAnnounceNotification;
// A server has gone. Object: the server's UUID
extern NSString * const SyphonDirectRetireNotification;
// A server has a new frame. Unlike the others this is a Darwin notification (notify.h), named with this prefix
// then the server's UUID, and its state is the server's surface ID
extern NSString * const SyphonDirectFrameNotificationPrefix;
// A client wants frames from a server, repeated every few seconds while it does. Object: "<server UUID>/<client UUID>"
extern NSString * const SyphonDirectAttachNotification;
extern NSString * const SyphonDirectDetachNotification;

NS_ASSUME_NONNULL_END
