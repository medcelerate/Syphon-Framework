/*
    SyphonBridgeSession.m
    SyphonBridge
 */

#import "SyphonBridgeSession.h"
#import "SyphonServerConnectionManager.h"
#import "SyphonMessaging.h"
#import "SyphonPrivate.h"
#import <xpc/xpc.h>

#pragma mark Publishing

@interface SyphonServerConnectionManager (SyphonBridgeOverrides)
- (void)addInfoClient:(NSString *)clientUUID;
- (void)removeInfoClient:(NSString *)clientUUID;
- (void)addFrameClient:(NSString *)clientUUID;
- (void)removeFrameClient:(NSString *)clientUUID;
@end

/*
 Reports the server's clients as they come and go, so the process the server belongs to can give them
 to a new bridge if this one exits.
 */
@interface SyphonBridgeTrackingConnectionManager : SyphonServerConnectionManager
@property (copy) void (^clientsChanged)(NSArray<NSString *> *infoClients, NSArray<NSString *> *frameClients);
@end

@implementation SyphonBridgeTrackingConnectionManager
{
    NSMutableSet<NSString *> *_trackedInfo;
    NSMutableSet<NSString *> *_trackedFrame;
}

- (void)track:(NSString *)clientUUID in:(BOOL)isFrame add:(BOOL)add
{
    if (clientUUID == nil)
    {
        return;
    }
    NSArray<NSString *> *info, *frame;
    @synchronized (self) {
        if (_trackedInfo == nil)
        {
            _trackedInfo = [NSMutableSet set];
            _trackedFrame = [NSMutableSet set];
        }
        NSMutableSet<NSString *> *set = isFrame ? _trackedFrame : _trackedInfo;
        if (add) [set addObject:clientUUID]; else [set removeObject:clientUUID];
        info = _trackedInfo.allObjects;
        frame = _trackedFrame.allObjects;
    }
    void (^changed)(NSArray<NSString *> *, NSArray<NSString *> *) = self.clientsChanged;
    if (changed) changed(info, frame);
}

- (void)addInfoClient:(NSString *)clientUUID
{
    [super addInfoClient:clientUUID];
    [self track:clientUUID in:NO add:YES];
}

- (void)removeInfoClient:(NSString *)clientUUID
{
    [super removeInfoClient:clientUUID];
    [self track:clientUUID in:NO add:NO];
}

- (void)addFrameClient:(NSString *)clientUUID
{
    [super addFrameClient:clientUUID];
    [self track:clientUUID in:YES add:YES];
}

- (void)removeFrameClient:(NSString *)clientUUID
{
    [super removeFrameClient:clientUUID];
    [self track:clientUUID in:YES add:NO];
}

@end

/*
 Stands in for a server in a sandboxed process: owns its messaging endpoint and posts its announcements.
 Clients can't tell it from a server in an unsandboxed process.
 */
@interface SyphonBridgeServerProxy : NSObject
- (instancetype)initWithUUID:(NSString *)uuid host:(id<SyphonBridgeHost>)host;
- (BOOL)start;
- (void)setServerDescription:(NSDictionary<NSString *, id> *)description;
- (void)setSurface:(IOSurface *)surface;
- (void)publishFrame;
- (void)restoreInfoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients;
- (void)stop;
@end

@implementation SyphonBridgeServerProxy
{
    NSString *_uuid;
    id<SyphonBridgeHost> _host;
    SyphonBridgeTrackingConnectionManager *_manager;
    NSDictionary<NSString *, id> *_description;
    IOSurface *_surface;
}

- (instancetype)initWithUUID:(NSString *)uuid host:(id<SyphonBridgeHost>)host
{
    self = [super init];
    if (self)
    {
        _uuid = [uuid copy];
        _host = host;
    }
    return self;
}

- (BOOL)start
{
    SyphonBridgeTrackingConnectionManager *manager = [[SyphonBridgeTrackingConnectionManager alloc] initWithUUID:_uuid options:nil];
    id<SyphonBridgeHost> host = _host;
    NSString *uuid = _uuid;
    manager.clientsChanged = ^(NSArray<NSString *> *infoClients, NSArray<NSString *> *frameClients) {
        [host bridgedServer:uuid infoClients:infoClients frameClients:frameClients];
    };
    if (![manager start])
    {
        return NO;
    }
    [manager addObserver:self forKeyPath:@"hasClients" options:0 context:NULL];
    @synchronized (self) {
        _manager = manager;
    }
    return YES;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context
{
    [_host bridgedServer:_uuid hasClients:[(SyphonServerConnectionManager *)object hasClients]];
}

- (void)setServerDescription:(NSDictionary<NSString *, id> *)description
{
    // Take only what belongs in a description, as the right types, and never another server's UUID
    NSString *name = description[SyphonServerDescriptionNameKey];
    NSString *appName = description[SyphonServerDescriptionAppNameKey];
    if (![name isKindOfClass:[NSString class]]) name = @"";
    if (![appName isKindOfClass:[NSString class]]) appName = @"";
    BOOL isFirst;
    NSString *notification;
    NSDictionary<NSString *, id> *clean;
    @synchronized (self) {
        if (_manager == nil)
        {
            return;
        }
        clean = @{SyphonServerDescriptionDictionaryVersionKey: @(kSyphonDictionaryVersion),
                  SyphonServerDescriptionNameKey: name,
                  SyphonServerDescriptionUUIDKey: _uuid,
                  SyphonServerDescriptionAppNameKey: appName,
                  SyphonServerDescriptionSurfacesKey: @[_manager.surfaceDescription]};
        isFirst = _description == nil;
        _description = clean;
        [_manager setName:name];
    }
    if (isFirst)
    {
        [[NSDistributedNotificationCenter defaultCenter] addObserver:self
                                                            selector:@selector(handleDiscoveryRequest:)
                                                                name:SyphonServerAnnounceRequest
                                                              object:nil];
        notification = SyphonServerAnnounce;
    }
    else
    {
        notification = SyphonServerUpdate;
    }
    [self post:notification description:clean];
}

- (void)handleDiscoveryRequest:(NSNotification *)notification
{
    NSDictionary<NSString *, id> *description;
    @synchronized (self) {
        description = _description;
    }
    if (description)
    {
        [self post:SyphonServerAnnounce description:description];
    }
}

- (void)post:(NSString *)notification description:(NSDictionary<NSString *, id> *)description
{
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:notification
                                                                   object:_uuid
                                                                 userInfo:description
                                                       deliverImmediately:YES];
}

- (void)setSurface:(IOSurface *)surface
{
    @synchronized (self) {
        // Keep the surface so it stays valid for as long as its ID is the one clients have
        _surface = surface;
        [_manager setSurfaceID:surface ? IOSurfaceGetID((__bridge IOSurfaceRef)surface) : 0];
    }
}

- (void)publishFrame
{
    @synchronized (self) {
        [_manager publishNewFrame];
    }
}

- (void)restoreInfoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients
{
    SyphonBridgeTrackingConnectionManager *manager;
    @synchronized (self) {
        manager = _manager;
    }
    // A client which has gone since is dropped again when it can't be reached
    for (NSString *client in infoClients)
    {
        [manager addInfoClient:client];
    }
    for (NSString *client in frameClients)
    {
        [manager addFrameClient:client];
    }
}

- (void)stop
{
    SyphonServerConnectionManager *manager;
    NSDictionary<NSString *, id> *description;
    @synchronized (self) {
        manager = _manager;
        description = _description;
        _manager = nil;
        _description = nil;
        _surface = nil;
    }
    if (manager)
    {
        [manager removeObserver:self forKeyPath:@"hasClients"];
        [manager stop];
    }
    if (description)
    {
        [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
        [self post:SyphonServerRetire description:description];
    }
}

@end

#pragma mark Receiving

/*
 Registers with a server as a client on behalf of a sandboxed process, and passes on what the server sends.
 Servers can't tell it from a client in an unsandboxed process.
 */
@interface SyphonBridgeClientProxy : NSObject
- (instancetype)initWithServerUUID:(NSString *)uuid host:(id<SyphonBridgeHost>)host;
@property (nonatomic) BOOL wantsFrames;
- (void)invalidate;
@end

@implementation SyphonBridgeClientProxy
{
    NSString *_serverUUID;
    NSString *_myUUID;
    id<SyphonBridgeHost> _host;
    SyphonMessageReceiver *_receiver;
    SyphonMessageSender *_sender;
}

- (instancetype)initWithServerUUID:(NSString *)uuid host:(id<SyphonBridgeHost>)host
{
    self = [super init];
    if (self)
    {
        _serverUUID = [uuid copy];
        _myUUID = SyphonCreateUUIDString();
        _host = host;
        NSString *serverUUID = _serverUUID;
        // Messages arrive in order on one queue and are passed on in that order
        _receiver = [[SyphonMessageReceiver alloc] initForName:_myUUID
                                                      protocol:SyphonMessagingProtocolCFMessage
                                                allowedClasses:[NSSet setWithObjects:[NSString class], [NSNumber class], nil]
                                                       handler:^(id data, uint32_t type) {
            switch (type) {
                case SyphonMessageTypeNewFrame:
                    [host remoteServerDidPublishFrame:serverUUID];
                    break;
                case SyphonMessageTypeUpdateSurfaceID:
                {
                    IOSurfaceID surfaceID = [data isKindOfClass:[NSNumber class]] ? [(NSNumber *)data unsignedIntValue] : 0;
                    IOSurface *surface = surfaceID ? CFBridgingRelease(IOSurfaceLookup(surfaceID)) : nil;
                    [host remoteServer:serverUUID didChangeSurface:surface];
                    break;
                }
                case SyphonMessageTypeRetireServer:
                    [host remoteServerDidRetire:serverUUID];
                    break;
                default:
                    break;
            }
        }];
        _sender = [[SyphonMessageSender alloc] initForName:_serverUUID
                                                  protocol:SyphonMessagingProtocolCFMessage
                                       invalidationHandler:nil];
        if (_receiver == nil || _sender == nil)
        {
            // The server has gone
            [_receiver invalidate];
            _receiver = nil;
            [host remoteServerDidRetire:serverUUID];
            return nil;
        }
        [_sender send:_myUUID ofType:SyphonMessageTypeAddClientForInfo];
    }
    return self;
}

- (void)setWantsFrames:(BOOL)wantsFrames
{
    if (wantsFrames != _wantsFrames)
    {
        _wantsFrames = wantsFrames;
        [_sender send:_myUUID ofType:wantsFrames ? SyphonMessageTypeAddClientForFrames : SyphonMessageTypeRemoveClientForFrames];
    }
}

- (void)invalidate
{
    self.wantsFrames = NO;
    [_sender send:_myUUID ofType:SyphonMessageTypeRemoveClientForInfo];
    _sender = nil;
    [_receiver invalidate];
    _receiver = nil;
}

@end

#pragma mark -

@implementation SyphonBridgeSession
{
    id<SyphonBridgeHost> _host;
    NSMutableDictionary<NSString *, SyphonBridgeServerProxy *> *_servers;
    NSMutableDictionary<NSString *, SyphonBridgeClientProxy *> *_clients;
    BOOL _valid;
}

- (instancetype)initWithHost:(id<SyphonBridgeHost>)host
{
    self = [super init];
    if (self)
    {
        _host = host;
        _servers = [NSMutableDictionary dictionary];
        _clients = [NSMutableDictionary dictionary];
        _valid = YES;
        // Stay running for as long as a process is relying on us, even when no messages are passing
        xpc_transaction_begin();
    }
    return self;
}

- (void)invalidate
{
    NSArray<SyphonBridgeServerProxy *> *servers;
    NSArray<SyphonBridgeClientProxy *> *clients;
    @synchronized (self) {
        if (!_valid)
        {
            return;
        }
        _valid = NO;
        servers = _servers.allValues;
        clients = _clients.allValues;
        [_servers removeAllObjects];
        [_clients removeAllObjects];
    }
    [servers makeObjectsPerformSelector:@selector(stop)];
    [clients makeObjectsPerformSelector:@selector(invalidate)];
    xpc_transaction_end();
}

- (SyphonBridgeServerProxy *)serverForUUID:(NSString *)uuid
{
    @synchronized (self) {
        return _servers[uuid];
    }
}

#pragma mark SyphonBridgeService

- (void)pingWithReply:(void (^)(NSUInteger))reply
{
    reply(kSyphonBridgeProtocolVersion);
}

- (void)startServer:(NSString *)uuid reply:(void (^)(BOOL))reply
{
    // Only ever names of the form Syphon generates, so we can't be made to claim an unrelated Mach service name
    if (![uuid hasPrefix:[kSyphonIdentifier stringByAppendingString:@"."]])
    {
        reply(NO);
        return;
    }
    if ([self serverForUUID:uuid])
    {
        reply(YES);
        return;
    }
    SyphonBridgeServerProxy *server = [[SyphonBridgeServerProxy alloc] initWithUUID:uuid host:_host];
    BOOL started = [server start];
    if (started)
    {
        @synchronized (self) {
            if (_valid)
            {
                _servers[uuid] = server;
            }
            else
            {
                started = NO;
            }
        }
        if (!started) [server stop];
    }
    reply(started);
}

- (void)updateServer:(NSString *)uuid description:(NSDictionary<NSString *,id> *)description
{
    [[self serverForUUID:uuid] setServerDescription:description];
}

- (void)setSurface:(IOSurface *)surface forServer:(NSString *)uuid
{
    [[self serverForUUID:uuid] setSurface:surface];
}

- (void)publishFrameForServer:(NSString *)uuid
{
    [[self serverForUUID:uuid] publishFrame];
}

- (void)restoreClientsOfServer:(NSString *)uuid infoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients
{
    [[self serverForUUID:uuid] restoreInfoClients:infoClients frameClients:frameClients];
}

- (void)stopServer:(NSString *)uuid
{
    SyphonBridgeServerProxy *server;
    @synchronized (self) {
        server = _servers[uuid];
        [_servers removeObjectForKey:uuid];
    }
    [server stop];
}

- (void)attachToServer:(NSString *)uuid wantsFrames:(BOOL)wantsFrames
{
    SyphonBridgeClientProxy *client;
    @synchronized (self) {
        if (!_valid)
        {
            return;
        }
        client = _clients[uuid];
        if (client == nil)
        {
            // nil if the server has already gone, in which case the process has been told so
            client = [[SyphonBridgeClientProxy alloc] initWithServerUUID:uuid host:_host];
            if (client) _clients[uuid] = client;
        }
    }
    client.wantsFrames = wantsFrames;
}

- (void)detachFromServer:(NSString *)uuid
{
    SyphonBridgeClientProxy *client;
    @synchronized (self) {
        client = _clients[uuid];
        [_clients removeObjectForKey:uuid];
    }
    [client invalidate];
}

@end
