/*
    SyphonDirect.m
    Syphon
 */

#import "SyphonDirect.h"
#import "SyphonPrivate.h"
#import <os/lock.h>
#import <stdatomic.h>
#import <notify.h>

NSString * const SyphonDirectAnnounceNotification = @"info.v002.Syphon.Direct.Announce";
NSString * const SyphonDirectRetireNotification = @"info.v002.Syphon.Direct.Retire";
NSString * const SyphonDirectFrameNotificationPrefix = @"info.v002.Syphon.Direct.Frame.";
NSString * const SyphonDirectAttachNotification = @"info.v002.Syphon.Direct.Attach";
NSString * const SyphonDirectDetachNotification = @"info.v002.Syphon.Direct.Detach";

// Version 2 moved the frame signal from a distributed notification to a Darwin one
#define kSyphonDirectVersion 2
#define kSyphonDirectOldestUsableVersion 2
// Clients repeat their attach this often, and are dropped if not heard from for the timeout
#define kSyphonDirectHeartbeatInterval 2.0
#define kSyphonDirectClientTimeout 7.0

static void Post(NSString *name, NSString *object)
{
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:name object:object userInfo:nil deliverImmediately:YES];
}

static void Observe(id observer, SEL selector, NSString *name, NSString *object)
{
    [[NSDistributedNotificationCenter defaultCenter] addObserver:observer
                                                        selector:selector
                                                            name:name
                                                          object:object
                                              suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
}

/*
 Frames are signalled with a Darwin notification, which unlike a distributed notification can be
 delivered to any queue, so a client gets frames however busy its main thread is. Its state carries
 the surface ID, so a client learns of a new surface in step with the frames for it.
 */
static const char *FrameNotificationName(NSString *uuid)
{
    return [[SyphonDirectFrameNotificationPrefix stringByAppendingString:uuid] UTF8String];
}

static NSDictionary *ParseAnnouncement(id object)
{
    if (![object isKindOfClass:[NSString class]])
    {
        return nil;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:[(NSString *)object dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    if (![parsed isKindOfClass:[NSDictionary class]]
        || ![parsed[@"uuid"] isKindOfClass:[NSString class]]
        || ![parsed[@"v"] isKindOfClass:[NSNumber class]]
        || [parsed[@"v"] integerValue] > kSyphonDirectVersion
        || [parsed[@"v"] integerValue] < kSyphonDirectOldestUsableVersion)
    {
        return nil;
    }
    return parsed;
}

static IOSurfaceID SurfaceIDInAnnouncement(NSDictionary *announcement)
{
    id surface = announcement[@"surface"];
    return [surface isKindOfClass:[NSNumber class]] ? [surface unsignedIntValue] : 0;
}

#pragma mark Registry

static os_unfair_lock sRegistryLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSNumber *> *sDirectServers; // UUID to the last surface ID
static NSMutableSet<NSString *> *sRegularServers;

@implementation SyphonDirectRegistry

+ (NSDictionary<NSString *,id> *)descriptionForAnnouncement:(id)object
{
    NSDictionary *announcement = ParseAnnouncement(object);
    if (announcement == nil)
    {
        return nil;
    }
    NSString *uuid = announcement[@"uuid"];
    os_unfair_lock_lock(&sRegistryLock);
    if (sDirectServers == nil) sDirectServers = [NSMutableDictionary dictionary];
    sDirectServers[uuid] = @(SurfaceIDInAnnouncement(announcement));
    os_unfair_lock_unlock(&sRegistryLock);
    if (![announcement[@"public"] isKindOfClass:[NSNumber class]] || ![announcement[@"public"] boolValue])
    {
        return nil;
    }
    NSString *name = announcement[@"name"];
    NSString *appName = announcement[@"app"];
    return @{SyphonServerDescriptionDictionaryVersionKey: @(kSyphonDictionaryVersion),
             SyphonServerDescriptionUUIDKey: uuid,
             SyphonServerDescriptionNameKey: [name isKindOfClass:[NSString class]] ? name : @"",
             SyphonServerDescriptionAppNameKey: [appName isKindOfClass:[NSString class]] ? appName : @"",
             SyphonServerDescriptionSurfacesKey: @[@{SyphonSurfaceType: SyphonSurfaceTypeIOSurface}]};
}

+ (void)noteRegularAnnouncementForUUID:(NSString *)uuid
{
    if (uuid == nil) return;
    os_unfair_lock_lock(&sRegistryLock);
    if (sRegularServers == nil) sRegularServers = [NSMutableSet set];
    [sRegularServers addObject:uuid];
    os_unfair_lock_unlock(&sRegistryLock);
}

+ (void)forgetUUID:(NSString *)uuid
{
    if (uuid == nil) return;
    os_unfair_lock_lock(&sRegistryLock);
    [sDirectServers removeObjectForKey:uuid];
    [sRegularServers removeObject:uuid];
    os_unfair_lock_unlock(&sRegistryLock);
}

+ (BOOL)serverSpeaksDirect:(NSString *)uuid
{
    os_unfair_lock_lock(&sRegistryLock);
    BOOL result = sDirectServers[uuid] != nil;
    os_unfair_lock_unlock(&sRegistryLock);
    return result;
}

+ (BOOL)serverSpeaksRegular:(NSString *)uuid
{
    os_unfair_lock_lock(&sRegistryLock);
    BOOL result = [sRegularServers containsObject:uuid];
    os_unfair_lock_unlock(&sRegistryLock);
    return result;
}

+ (IOSurfaceID)lastSurfaceIDForUUID:(NSString *)uuid
{
    os_unfair_lock_lock(&sRegistryLock);
    IOSurfaceID result = [sDirectServers[uuid] unsignedIntValue];
    os_unfair_lock_unlock(&sRegistryLock);
    return result;
}

@end

#pragma mark Server

@implementation SyphonDirectServer
{
    NSString *_uuid;
    os_unfair_lock _lock;
    NSDictionary<NSString *, id> *_description;
    BOOL _isPublic;
    BOOL _stopped;
    IOSurfaceID _surfaceID;
    NSMutableDictionary<NSString *, NSDate *> *_clients; // client UUID to when it was last heard from
    SyphonSafeBool _hasClients;
    dispatch_source_t _timer;
    int _frameToken;
}

+ (BOOL)automaticallyNotifiesObserversForKey:(NSString *)key
{
    return [key isEqualToString:@"hasClients"] ? NO : [super automaticallyNotifiesObserversForKey:key];
}

- (instancetype)initWithUUID:(NSString *)uuid
{
    self = [super init];
    if (self)
    {
        _uuid = [uuid copy];
        _lock = OS_UNFAIR_LOCK_INIT;
        _clients = [NSMutableDictionary dictionary];
        SyphonSafeBoolSet(&_hasClients, NO);
        if (notify_register_check(FrameNotificationName(uuid), &_frameToken) != NOTIFY_STATUS_OK)
        {
            _frameToken = NOTIFY_TOKEN_INVALID;
        }
        Observe(self, @selector(handleAttach:), SyphonDirectAttachNotification, nil);
        Observe(self, @selector(handleDetach:), SyphonDirectDetachNotification, nil);
        // The regular request, which SyphonServerDirectory posts and a sandboxed process may receive
        Observe(self, @selector(handleAnnounceRequest:), SyphonServerAnnounceRequest, nil);
        // Notice clients which went away without saying so
        __weak SyphonDirectServer *weakSelf = self;
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, kSyphonDirectHeartbeatInterval * NSEC_PER_SEC),
                                  kSyphonDirectHeartbeatInterval * NSEC_PER_SEC, NSEC_PER_SEC / 2);
        dispatch_source_set_event_handler(_timer, ^{
            [weakSelf changeClient:nil add:NO];
        });
        dispatch_resume(_timer);
    }
    return self;
}

- (void)dealloc
{
    [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
    if (_timer) dispatch_source_cancel(_timer);
    if (notify_is_valid_token(_frameToken)) notify_cancel(_frameToken);
}

- (BOOL)hasClients
{
    return SyphonSafeBoolGet(&_hasClients);
}

- (void)announce
{
    os_unfair_lock_lock(&_lock);
    NSDictionary<NSString *, id> *description = _description;
    BOOL stopped = _stopped;
    NSDictionary *announcement = @{@"v": @(kSyphonDirectVersion),
                                   @"uuid": _uuid,
                                   @"name": description[SyphonServerDescriptionNameKey] ?: @"",
                                   @"app": description[SyphonServerDescriptionAppNameKey] ?: @"",
                                   @"surface": @(_surfaceID),
                                   @"public": @(_isPublic)};
    os_unfair_lock_unlock(&_lock);
    if (description == nil || stopped)
    {
        return;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:announcement options:0 error:NULL];
    if (data)
    {
        Post(SyphonDirectAnnounceNotification, [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
    }
}

- (void)setServerDescription:(NSDictionary<NSString *,id> *)description isPublic:(BOOL)isPublic
{
    os_unfair_lock_lock(&_lock);
    _description = [description copy];
    _isPublic = isPublic;
    os_unfair_lock_unlock(&_lock);
    if (isPublic)
    {
        [self announce];
    }
}

- (void)setSurfaceID:(IOSurfaceID)surfaceID
{
    os_unfair_lock_lock(&_lock);
    _surfaceID = surfaceID;
    BOOL tell = _isPublic || _clients.count > 0;
    // Set before the next frame is signalled, so clients switch surface exactly then
    notify_set_state(_frameToken, surfaceID);
    os_unfair_lock_unlock(&_lock);
    if (tell)
    {
        [self announce];
    }
}

- (void)publishNewFrame
{
    if (SyphonSafeBoolGet(&_hasClients))
    {
        notify_post(FrameNotificationName(_uuid));
    }
}

- (void)stop
{
    os_unfair_lock_lock(&_lock);
    BOOL wasStopped = _stopped;
    _stopped = YES;
    BOOL known = _isPublic || _clients.count > 0;
    os_unfair_lock_unlock(&_lock);
    if (wasStopped)
    {
        return;
    }
    [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
    dispatch_source_cancel(_timer);
    if (known)
    {
        Post(SyphonDirectRetireNotification, _uuid);
    }
    [self removeAllClients];
}

- (void)handleAnnounceRequest:(NSNotification *)notification
{
    os_unfair_lock_lock(&_lock);
    BOOL isPublic = _isPublic;
    os_unfair_lock_unlock(&_lock);
    if (isPublic)
    {
        [self announce];
    }
}

// Returns the client's UUID if the notification is about this server
- (NSString *)clientInNotification:(NSNotification *)notification
{
    NSString *object = notification.object;
    NSString *prefix = [_uuid stringByAppendingString:@"/"];
    if (![object isKindOfClass:[NSString class]] || ![object hasPrefix:prefix] || object.length == prefix.length)
    {
        return nil;
    }
    return [object substringFromIndex:prefix.length];
}

- (void)handleAttach:(NSNotification *)notification
{
    NSString *client = [self clientInNotification:notification];
    if (client)
    {
        BOOL isNew = [self changeClient:client add:YES];
        // Tells a new client the surface, and every client that we are still here
        [self announce];
        if (isNew)
        {
            os_unfair_lock_lock(&_lock);
            BOOL hasFrame = _surfaceID != 0;
            os_unfair_lock_unlock(&_lock);
            if (hasFrame) notify_post(FrameNotificationName(_uuid));
        }
    }
}

- (void)handleDetach:(NSNotification *)notification
{
    NSString *client = [self clientInNotification:notification];
    if (client)
    {
        [self changeClient:client add:NO];
    }
}

- (void)removeAllClients
{
    os_unfair_lock_lock(&_lock);
    BOOL had = _clients.count > 0;
    os_unfair_lock_unlock(&_lock);
    if (had) [self willChangeValueForKey:@"hasClients"];
    os_unfair_lock_lock(&_lock);
    [_clients removeAllObjects];
    os_unfair_lock_unlock(&_lock);
    if (had)
    {
        SyphonSafeBoolSet(&_hasClients, NO);
        [self didChangeValueForKey:@"hasClients"];
    }
}

// Adds or removes the client (or with no client, removes any which have not been heard from). Returns YES if the client is new.
- (BOOL)changeClient:(NSString *)client add:(BOOL)add
{
    BOOL isNew = NO;
    os_unfair_lock_lock(&_lock);
    if (_stopped)
    {
        os_unfair_lock_unlock(&_lock);
        return NO;
    }
    NSUInteger before = _clients.count;
    NSMutableDictionary<NSString *, NSDate *> *after = [_clients mutableCopy];
    if (client && add)
    {
        isNew = after[client] == nil;
        after[client] = [NSDate date];
    }
    else if (client)
    {
        [after removeObjectForKey:client];
    }
    else
    {
        for (NSString *key in _clients)
        {
            if (-[_clients[key] timeIntervalSinceNow] > kSyphonDirectClientTimeout) [after removeObjectForKey:key];
        }
    }
    BOOL changes = (before == 0) != (after.count == 0);
    os_unfair_lock_unlock(&_lock);
    if (changes) [self willChangeValueForKey:@"hasClients"];
    os_unfair_lock_lock(&_lock);
    _clients = after;
    os_unfair_lock_unlock(&_lock);
    if (changes)
    {
        SyphonSafeBoolSet(&_hasClients, after.count > 0);
        [self didChangeValueForKey:@"hasClients"];
    }
    return isNew;
}

@end

#pragma mark Client

@implementation SyphonDirectClient
{
    NSString *_serverUUID;
    NSString *_attachObject;
    __weak id<SyphonDirectClientDelegate> _delegate;
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    IOSurfaceID _surfaceID;
    BOOL _stopped;
    int _frameToken;
    _Atomic(CFAbsoluteTime) _lastHeard;
}

- (instancetype)initWithServerUUID:(NSString *)uuid delegate:(id<SyphonDirectClientDelegate>)delegate
{
    self = [super init];
    if (self)
    {
        _serverUUID = [uuid copy];
        _delegate = delegate;
        _attachObject = [NSString stringWithFormat:@"%@/%@", uuid, [[NSUUID UUID] UUIDString]];
        // Everything is handled on this queue, in order. Frames arrive on it directly; the rest arrives on the main thread
        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, -1);
        _queue = dispatch_queue_create("info.v002.syphon.direct.client", attributes);
        Observe(self, @selector(handleAnnounce:), SyphonDirectAnnounceNotification, nil);
        __weak SyphonDirectClient *weakClient = self;
        if (notify_register_dispatch(FrameNotificationName(uuid), &_frameToken, _queue, ^(int token) {
            [weakClient handleFrameWithToken:token];
        }) != NOTIFY_STATUS_OK)
        {
            _frameToken = NOTIFY_TOKEN_INVALID;
        }
        Observe(self, @selector(handleRetire:), SyphonDirectRetireNotification, uuid);
        IOSurfaceID known = [SyphonDirectRegistry lastSurfaceIDForUUID:uuid];
        if (known)
        {
            [self setSurfaceID:known];
        }
        NSString *attachObject = _attachObject;
        _lastHeard = CFAbsoluteTimeGetCurrent();
        __weak SyphonDirectClient *weakSelf = self;
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, kSyphonDirectHeartbeatInterval * NSEC_PER_SEC, NSEC_PER_SEC / 4);
        dispatch_source_set_event_handler(_timer, ^{
            // The server answers each of these, so if it stops answering it has gone without retiring
            [weakSelf checkServerIsAlive];
            Post(SyphonDirectAttachNotification, attachObject);
        });
        dispatch_resume(_timer);
    }
    return self;
}

- (void)dealloc
{
    [self stop];
}

- (void)stop
{
    @synchronized (self) {
        if (_stopped)
        {
            return;
        }
        _stopped = YES;
    }
    [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
    dispatch_source_cancel(_timer);
    if (notify_is_valid_token(_frameToken)) notify_cancel(_frameToken);
    Post(SyphonDirectDetachNotification, _attachObject);
}

- (void)setSurfaceID:(IOSurfaceID)surfaceID
{
    dispatch_async(_queue, ^{
        if (surfaceID != self->_surfaceID)
        {
            self->_surfaceID = surfaceID;
            [self->_delegate directServerDidChangeSurfaceID:surfaceID];
        }
    });
}

- (void)checkServerIsAlive
{
    if (CFAbsoluteTimeGetCurrent() - _lastHeard > kSyphonDirectClientTimeout)
    {
        dispatch_source_cancel(_timer);
        dispatch_async(_queue, ^{
            [self->_delegate directServerDidRetire];
        });
    }
}

- (void)handleAnnounce:(NSNotification *)notification
{
    NSDictionary *announcement = ParseAnnouncement(notification.object);
    if ([announcement[@"uuid"] isEqual:_serverUUID])
    {
        _lastHeard = CFAbsoluteTimeGetCurrent();
        [self setSurfaceID:SurfaceIDInAnnouncement(announcement)];
    }
}

// On our queue
- (void)handleFrameWithToken:(int)token
{
    @synchronized (self) {
        if (_stopped) return;
    }
    _lastHeard = CFAbsoluteTimeGetCurrent();
    uint64_t state = 0;
    if (notify_get_state(token, &state) == NOTIFY_STATUS_OK && state != 0 && (IOSurfaceID)state != _surfaceID)
    {
        _surfaceID = (IOSurfaceID)state;
        [_delegate directServerDidChangeSurfaceID:_surfaceID];
    }
    [_delegate directServerDidPublishFrame];
}

- (void)handleRetire:(NSNotification *)notification
{
    dispatch_async(_queue, ^{
        [self->_delegate directServerDidRetire];
    });
}

@end
