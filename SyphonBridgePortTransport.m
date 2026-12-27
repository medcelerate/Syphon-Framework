/*
    SyphonBridgePortTransport.m
    Syphon
 */

#import "SyphonBridgePortTransport.h"
#import <os/lock.h>

enum {
    kMsgPing = 1,
    kMsgStartServer = 2,
    kMsgUpdateServer = 3,
    kMsgSetSurface = 4,
    kMsgPublishFrame = 5,
    kMsgStopServer = 6,
    kMsgAttach = 7,
    kMsgDetach = 8,
    kMsgRestoreClients = 9,
    kMsgHasClients = 101,
    kMsgSurfaceChanged = 102,
    kMsgFramePublished = 103,
    kMsgRetired = 104,
    kMsgClients = 105
};

#define kReplyRunLoopMode CFSTR("info.v002.Syphon.BridgeReply")

static NSSet<Class> *PayloadClasses(void)
{
    static NSSet<Class> *classes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        classes = [NSSet setWithObjects:[NSArray class], [NSDictionary class], [NSString class], [NSNumber class], nil];
    });
    return classes;
}

static NSData *Encode(NSArray *args)
{
    return args ? [NSKeyedArchiver archivedDataWithRootObject:args requiringSecureCoding:YES error:NULL] : nil;
}

static NSArray *Decode(NSData *data)
{
    if (data.length == 0) return nil;
    id decoded = [NSKeyedUnarchiver unarchivedObjectOfClasses:PayloadClasses() fromData:data error:NULL];
    return [decoded isKindOfClass:[NSArray class]] ? decoded : nil;
}

// A remote port's invalidation callback is given no context, so find the channel from the port
static os_unfair_lock sRemotesLock = OS_UNFAIR_LOCK_INIT;
static NSMapTable *sRemotes;

@interface SyphonBridgePortChannel ()
- (NSData *)receive:(SInt32)msgid data:(NSData *)data;
- (void)remoteDidInvalidate;
@end

static CFDataRef LocalPortCallback(CFMessagePortRef local, SInt32 msgid, CFDataRef data, void *info)
{
    NSData *reply = [(__bridge SyphonBridgePortChannel *)info receive:msgid data:(__bridge NSData *)data];
    return reply ? (CFDataRef)CFBridgingRetain(reply) : NULL;
}

static void RemotePortInvalidated(CFMessagePortRef port, void *info)
{
    os_unfair_lock_lock(&sRemotesLock);
    SyphonBridgePortChannel *channel = [sRemotes objectForKey:[NSValue valueWithPointer:port]];
    os_unfair_lock_unlock(&sRemotesLock);
    [channel remoteDidInvalidate];
}

@implementation SyphonBridgePortChannel
{
    CFMessagePortRef _local;
    CFMessagePortRef _remote;
    dispatch_queue_t _receiveQueue;
    dispatch_queue_t _sendQueue;
    os_unfair_lock _lock;
    BOOL _notifiedInvalid;
}

- (instancetype)initWithLocalName:(NSString *)name
{
    self = [super init];
    if (self)
    {
        _lock = OS_UNFAIR_LOCK_INIT;
        _localName = [name copy];
        CFMessagePortContext context = (CFMessagePortContext){0, (__bridge void *)self, NULL, NULL, NULL};
        _local = CFMessagePortCreateLocal(kCFAllocatorDefault, (__bridge CFStringRef)name, LocalPortCallback, &context, NULL);
        if (_local == NULL)
        {
            return nil;
        }
        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, -1);
        _receiveQueue = dispatch_queue_create("info.v002.syphon.bridge.receive", attributes);
        _sendQueue = dispatch_queue_create("info.v002.syphon.bridge.send", attributes);
        CFMessagePortSetDispatchQueue(_local, _receiveQueue);
    }
    return self;
}

- (void)dealloc
{
    [self invalidate];
}

- (BOOL)connectToRemoteName:(NSString *)name
{
    CFMessagePortRef remote = CFMessagePortCreateRemote(kCFAllocatorDefault, (__bridge CFStringRef)name);
    if (remote == NULL)
    {
        return NO;
    }
    os_unfair_lock_lock(&sRemotesLock);
    if (sRemotes == nil) sRemotes = [NSMapTable strongToWeakObjectsMapTable];
    [sRemotes setObject:self forKey:[NSValue valueWithPointer:remote]];
    os_unfair_lock_unlock(&sRemotesLock);
    os_unfair_lock_lock(&_lock);
    _remote = remote;
    os_unfair_lock_unlock(&_lock);
    CFMessagePortSetInvalidationCallBack(remote, RemotePortInvalidated);
    if (!CFMessagePortIsValid(remote))
    {
        [self remoteDidInvalidate];
        return NO;
    }
    return YES;
}

- (CFMessagePortRef)copyRemote
{
    os_unfair_lock_lock(&_lock);
    CFMessagePortRef remote = _remote;
    if (remote) CFRetain(remote);
    os_unfair_lock_unlock(&_lock);
    return remote;
}

- (void)remoteDidInvalidate
{
    os_unfair_lock_lock(&_lock);
    BOOL notify = !_notifiedInvalid && _local != NULL;
    _notifiedInvalid = YES;
    void (^handler)(void) = self.invalidationHandler;
    os_unfair_lock_unlock(&_lock);
    if (notify && handler)
    {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), handler);
    }
}

- (NSData *)receive:(SInt32)msgid data:(NSData *)data
{
    NSArray * (^handler)(SInt32, NSArray *) = self.handler;
    NSArray *reply = handler ? handler(msgid, Decode(data)) : nil;
    return Encode(reply);
}

- (void)send:(SInt32)msgid args:(NSArray *)args
{
    NSData *data = Encode(args);
    dispatch_async(_sendQueue, ^{
        CFMessagePortRef remote = [self copyRemote];
        if (remote)
        {
            SInt32 result = CFMessagePortSendRequest(remote, msgid, (__bridge CFDataRef)data, 5.0, 0, NULL, NULL);
            CFRelease(remote);
            if (result == kCFMessagePortIsInvalid || result == kCFMessagePortBecameInvalidError)
            {
                [self remoteDidInvalidate];
            }
        }
    });
}

- (NSArray *)request:(SInt32)msgid args:(NSArray *)args timeout:(CFTimeInterval)timeout
{
    NSData *data = Encode(args);
    __block NSArray *reply = nil;
    // On the send queue so it stays in order with what was sent before it
    dispatch_sync(_sendQueue, ^{
        CFMessagePortRef remote = [self copyRemote];
        if (remote)
        {
            CFDataRef returned = NULL;
            SInt32 result = CFMessagePortSendRequest(remote, msgid, (__bridge CFDataRef)data, timeout, timeout, kReplyRunLoopMode, &returned);
            CFRelease(remote);
            if (result == kCFMessagePortSuccess && returned)
            {
                reply = Decode((__bridge NSData *)returned);
            }
            else if (result == kCFMessagePortIsInvalid || result == kCFMessagePortBecameInvalidError)
            {
                [self remoteDidInvalidate];
            }
            if (returned) CFRelease(returned);
        }
    });
    return reply;
}

- (void)invalidate
{
    os_unfair_lock_lock(&_lock);
    CFMessagePortRef local = _local;
    CFMessagePortRef remote = _remote;
    _local = NULL;
    _remote = NULL;
    os_unfair_lock_unlock(&_lock);
    if (remote)
    {
        os_unfair_lock_lock(&sRemotesLock);
        [sRemotes removeObjectForKey:[NSValue valueWithPointer:remote]];
        os_unfair_lock_unlock(&sRemotesLock);
        CFMessagePortInvalidate(remote);
        CFRelease(remote);
    }
    if (local)
    {
        CFMessagePortInvalidate(local);
        CFRelease(local);
    }
}

@end

#pragma mark Proxies

static NSNumber *SurfaceNumber(IOSurface *surface)
{
    return @(surface ? IOSurfaceGetID((__bridge IOSurfaceRef)surface) : 0U);
}

static IOSurface *SurfaceForNumber(id number)
{
    IOSurfaceID surfaceID = [number isKindOfClass:[NSNumber class]] ? [(NSNumber *)number unsignedIntValue] : 0;
    return surfaceID ? CFBridgingRelease(IOSurfaceLookup(surfaceID)) : nil;
}

@implementation SyphonBridgePortServiceProxy
{
    SyphonBridgePortChannel *_channel;
}

- (instancetype)initWithChannel:(SyphonBridgePortChannel *)channel
{
    self = [super init];
    if (self)
    {
        _channel = channel;
    }
    return self;
}

- (void)pingWithReply:(void (^)(NSUInteger))reply
{
    NSArray *result = [_channel request:kMsgPing args:nil timeout:2.0];
    id version = result.firstObject;
    if ([version isKindOfClass:[NSNumber class]]) reply([version unsignedIntegerValue]);
}

- (void)startServer:(NSString *)uuid reply:(void (^)(BOOL))reply
{
    NSArray *result = [_channel request:kMsgStartServer args:@[uuid] timeout:5.0];
    id started = result.firstObject;
    reply([started isKindOfClass:[NSNumber class]] && [started boolValue]);
}

- (void)updateServer:(NSString *)uuid description:(NSDictionary<NSString *,id> *)description
{
    [_channel send:kMsgUpdateServer args:@[uuid, description]];
}

- (void)setSurface:(IOSurface *)surface forServer:(NSString *)uuid
{
    [_channel send:kMsgSetSurface args:@[uuid, SurfaceNumber(surface)]];
}

- (void)publishFrameForServer:(NSString *)uuid
{
    [_channel send:kMsgPublishFrame args:@[uuid]];
}

- (void)stopServer:(NSString *)uuid
{
    // Waits, so the server has been retired when this returns
    [_channel request:kMsgStopServer args:@[uuid] timeout:2.0];
}

- (void)restoreClientsOfServer:(NSString *)uuid infoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients
{
    [_channel send:kMsgRestoreClients args:@[uuid, infoClients, frameClients]];
}

- (void)attachToServer:(NSString *)uuid wantsFrames:(BOOL)wantsFrames
{
    [_channel send:kMsgAttach args:@[uuid, @(wantsFrames)]];
}

- (void)detachFromServer:(NSString *)uuid
{
    [_channel send:kMsgDetach args:@[uuid]];
}

@end

@implementation SyphonBridgePortHostProxy
{
    SyphonBridgePortChannel *_channel;
}

- (instancetype)initWithChannel:(SyphonBridgePortChannel *)channel
{
    self = [super init];
    if (self)
    {
        _channel = channel;
    }
    return self;
}

- (void)bridgedServer:(NSString *)uuid hasClients:(BOOL)hasClients
{
    [_channel send:kMsgHasClients args:@[uuid, @(hasClients)]];
}

- (void)bridgedServer:(NSString *)uuid infoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients
{
    [_channel send:kMsgClients args:@[uuid, infoClients, frameClients]];
}

- (void)remoteServer:(NSString *)uuid didChangeSurface:(IOSurface *)surface
{
    [_channel send:kMsgSurfaceChanged args:@[uuid, SurfaceNumber(surface)]];
}

- (void)remoteServerDidPublishFrame:(NSString *)uuid
{
    [_channel send:kMsgFramePublished args:@[uuid]];
}

- (void)remoteServerDidRetire:(NSString *)uuid
{
    [_channel send:kMsgRetired args:@[uuid]];
}

@end

#pragma mark Dispatch

static id Arg(NSArray *args, NSUInteger index, Class class)
{
    id arg = index < args.count ? args[index] : nil;
    return [arg isKindOfClass:class] ? arg : nil;
}

static NSArray<NSString *> *StringsArg(NSArray *args, NSUInteger index)
{
    NSArray *array = Arg(args, index, [NSArray class]);
    for (id element in array)
    {
        if (![element isKindOfClass:[NSString class]]) return @[];
    }
    return array ?: @[];
}

NSArray *SyphonBridgePortDispatchToService(id<SyphonBridgeService> service, SInt32 msgid, NSArray *args)
{
    if (msgid == kMsgPing)
    {
        __block NSArray *result = nil;
        [service pingWithReply:^(NSUInteger protocolVersion) {
            result = @[@(protocolVersion)];
        }];
        return result;
    }
    NSString *uuid = Arg(args, 0, [NSString class]);
    if (uuid == nil)
    {
        return nil;
    }
    switch (msgid) {
        case kMsgStartServer:
        {
            __block NSArray *result = nil;
            [service startServer:uuid reply:^(BOOL started) {
                result = @[@(started)];
            }];
            return result;
        }
        case kMsgUpdateServer:
        {
            NSDictionary *description = Arg(args, 1, [NSDictionary class]);
            if (description) [service updateServer:uuid description:description];
            break;
        }
        case kMsgSetSurface:
            [service setSurface:SurfaceForNumber(Arg(args, 1, [NSNumber class])) forServer:uuid];
            break;
        case kMsgPublishFrame:
            [service publishFrameForServer:uuid];
            break;
        case kMsgStopServer:
            [service stopServer:uuid];
            return @[];
        case kMsgRestoreClients:
            [service restoreClientsOfServer:uuid infoClients:StringsArg(args, 1) frameClients:StringsArg(args, 2)];
            break;
        case kMsgAttach:
            [service attachToServer:uuid wantsFrames:[Arg(args, 1, [NSNumber class]) boolValue]];
            break;
        case kMsgDetach:
            [service detachFromServer:uuid];
            break;
        default:
            break;
    }
    return nil;
}

void SyphonBridgePortDispatchToHost(id<SyphonBridgeHost> host, SInt32 msgid, NSArray *args)
{
    NSString *uuid = Arg(args, 0, [NSString class]);
    if (uuid == nil)
    {
        return;
    }
    switch (msgid) {
        case kMsgHasClients:
            [host bridgedServer:uuid hasClients:[Arg(args, 1, [NSNumber class]) boolValue]];
            break;
        case kMsgClients:
            [host bridgedServer:uuid infoClients:StringsArg(args, 1) frameClients:StringsArg(args, 2)];
            break;
        case kMsgSurfaceChanged:
            [host remoteServer:uuid didChangeSurface:SurfaceForNumber(Arg(args, 1, [NSNumber class]))];
            break;
        case kMsgFramePublished:
            [host remoteServerDidPublishFrame:uuid];
            break;
        case kMsgRetired:
            [host remoteServerDidRetire:uuid];
            break;
        default:
            break;
    }
}
