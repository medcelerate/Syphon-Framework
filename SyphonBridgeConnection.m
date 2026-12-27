/*
    SyphonBridgeConnection.m
    Syphon
 */

#import "SyphonBridgeConnection.h"
#import "SyphonBridgePortTransport.h"
#import "SyphonBridgeAgentInstaller.h"
#import <Security/Security.h>
#import <os/lock.h>

@interface SyphonBridgeConnection () <SyphonBridgeHost>
@end

@implementation SyphonBridgeConnection
{
    // The bridge is reached in one of two ways:
    // as an XPC service embedded in the framework...
    NSXPCConnection *_connection;
    // ...or, where that isn't allowed, as a launchd agent, through ports named for our application group
    NSString *_appGroup;
    SyphonBridgePortChannel *_channel;
    SyphonBridgePortServiceProxy *_portService;
    BOOL _reconnecting;
    os_unfair_lock _lock;
    NSMapTable<NSString *, id<SyphonBridgeServerEndpoint>> *_servers;
    NSMapTable<NSString *, id<SyphonBridgeClientEndpoint>> *_clients;
}

+ (BOOL)processWantsBridge
{
    static BOOL wants;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *env = getenv("SYPHON_USE_BRIDGE");
        id setting = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"SyphonUseBridge"];
        if (env)
        {
            wants = atoi(env) != 0;
        }
        else if ([setting respondsToSelector:@selector(boolValue)])
        {
            wants = [setting boolValue];
        }
        else
        {
            // Set for every process in an App Sandbox
            wants = getenv("APP_SANDBOX_CONTAINER_ID") != NULL;
        }
    });
    return wants;
}

static SyphonBridgeConnection *sShared = nil;
static BOOL sAttempted = NO;
static BOOL sAgentAnnounced = NO;

+ (SyphonBridgeConnection *)sharedConnection
{
    if (![self processWantsBridge])
    {
        // We don't need a bridge, but sandboxed apps which can't have their own rely on apps like us to provide one
        [SyphonBridgeAgentInstaller installIfNeeded];
        return nil;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [[NSDistributedNotificationCenter defaultCenter] addObserver:self
                                                            selector:@selector(agentBecameAvailable:)
                                                                name:SyphonBridgeAvailableNotification
                                                              object:nil
                                                  suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    });
    @synchronized (self) {
        // Looking for a bridge which isn't there takes a moment, so only look again if an agent has started since
        if (sShared == nil && (!sAttempted || sAgentAnnounced))
        {
            sAttempted = YES;
            sAgentAnnounced = NO;
            sShared = [[self alloc] initPrivate];
            if (sShared == nil)
            {
                NSLog(@"Syphon: this process is sandboxed and needs the Syphon bridge to use Syphon, but it could not be reached.");
            }
        }
        return sShared;
    }
}

+ (void)agentBecameAvailable:(NSNotification *)notification
{
    SyphonBridgeConnection *shared;
    @synchronized (self) {
        shared = sShared;
        if (shared == nil)
        {
            sAgentAnnounced = YES;
        }
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [shared reconnectToAgentIfNeeded];
    });
}

- (instancetype)initPrivate
{
    self = [super init];
    if (self)
    {
        _lock = OS_UNFAIR_LOCK_INIT;
        _servers = [NSMapTable strongToWeakObjectsMapTable];
        _clients = [NSMapTable strongToWeakObjectsMapTable];
        if (![self connectToService])
        {
            _appGroup = [[self class] applicationGroup];
            if (_appGroup == nil || ![self connectToAgent])
            {
                return nil;
            }
        }
    }
    return self;
}

#pragma mark XPC service

- (BOOL)connectToService
{
    NSXPCConnection *connection = [[NSXPCConnection alloc] initWithServiceName:kSyphonBridgeServiceName];
    connection.remoteObjectInterface = SyphonBridgeServiceInterface();
    connection.exportedInterface = SyphonBridgeHostInterface();
    connection.exportedObject = self;
    __weak SyphonBridgeConnection *weakSelf = self;
    connection.interruptionHandler = ^{
        // The service exited. The next message relaunches it, without any of the state we gave it.
        [weakSelf bridgeDidRestart];
    };
    [connection resume];

    __block BOOL reached = NO;
    id<SyphonBridgeService> service = [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) {}];
    [service pingWithReply:^(NSUInteger protocolVersion) {
        reached = protocolVersion == kSyphonBridgeProtocolVersion;
    }];
    if (!reached)
    {
        connection.interruptionHandler = nil;
        [connection invalidate];
        return NO;
    }
    _connection = connection;
    return YES;
}

#pragma mark Agent

/*
 In a sandbox we can only create and look up Mach service names which begin with one of our application groups.
 */
+ (NSString *)applicationGroup
{
    if (getenv("APP_SANDBOX_CONTAINER_ID") == NULL)
    {
        // Not sandboxed (the bridge has been forced on), any name will do
        return @"info.v002.Syphon";
    }
    NSArray *groups = nil;
    SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (task)
    {
        groups = CFBridgingRelease(SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL));
        CFRelease(task);
    }
    if (![groups isKindOfClass:[NSArray class]])
    {
        return nil;
    }
    // An app with several groups can say which to use
    NSString *preferred = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"SyphonAppGroup"];
    NSString *group = preferred && [groups containsObject:preferred] ? preferred : groups.firstObject;
    return [group isKindOfClass:[NSString class]] && group.length > 0 ? group : nil;
}

- (BOOL)connectToAgent
{
    NSString *unique = [[[NSUUID UUID] UUIDString] substringToIndex:8];
    NSString *name = [NSString stringWithFormat:@"%@%@%@", _appGroup, kSyphonBridgePortNameInfix, unique];
    SyphonBridgePortChannel *channel = [[SyphonBridgePortChannel alloc] initWithLocalName:name];
    if (channel == nil)
    {
        return NO;
    }
    dispatch_semaphore_t hello = dispatch_semaphore_create(0);
    __weak SyphonBridgeConnection *weakSelf = self;
    __weak SyphonBridgePortChannel *weakChannel = channel;
    channel.handler = ^NSArray *(SInt32 msgid, NSArray *args) {
        if (msgid == kSyphonBridgePortMessageHello)
        {
            // An agent has heard us and made its port
            if ([weakChannel connectToRemoteName:[name stringByAppendingString:kSyphonBridgePortNameAgentSuffix]])
            {
                dispatch_semaphore_signal(hello);
            }
        }
        else
        {
            SyphonBridgeConnection *strongSelf = weakSelf;
            if (strongSelf) SyphonBridgePortDispatchToHost(strongSelf, msgid, args);
        }
        return nil;
    };
    channel.invalidationHandler = ^{
        [weakSelf agentConnectionLost:weakChannel];
    };
    // A notification with no userInfo is one of the few things we may broadcast from a sandbox
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:SyphonBridgeRequestNotification
                                                                   object:name
                                                                 userInfo:nil
                                                       deliverImmediately:YES];
    // An agent answers in a few milliseconds. This is how long we hold up our caller if there isn't one.
    if (dispatch_semaphore_wait(hello, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2)) != 0)
    {
        [channel invalidate];
        return NO;
    }
    SyphonBridgePortServiceProxy *service = [[SyphonBridgePortServiceProxy alloc] initWithChannel:channel];
    __block BOOL reached = NO;
    [service pingWithReply:^(NSUInteger protocolVersion) {
        reached = protocolVersion == kSyphonBridgeProtocolVersion;
    }];
    if (!reached)
    {
        [channel invalidate];
        return NO;
    }
    os_unfair_lock_lock(&_lock);
    _channel = channel;
    _portService = service;
    os_unfair_lock_unlock(&_lock);
    return YES;
}

- (void)agentConnectionLost:(SyphonBridgePortChannel *)channel
{
    // The agent exited. launchd restarts it, and it posts SyphonBridgeAvailableNotification when it is ready.
    os_unfair_lock_lock(&_lock);
    BOOL isCurrent = channel != nil && _channel == channel;
    if (isCurrent)
    {
        _channel = nil;
        _portService = nil;
    }
    os_unfair_lock_unlock(&_lock);
    if (isCurrent)
    {
        [channel invalidate];
    }
}

- (void)reconnectToAgentIfNeeded
{
    if (_connection)
    {
        return;
    }
    os_unfair_lock_lock(&_lock);
    BOOL needed = _channel == nil && !_reconnecting;
    if (needed) _reconnecting = YES;
    os_unfair_lock_unlock(&_lock);
    if (needed)
    {
        BOOL connected = [self connectToAgent];
        os_unfair_lock_lock(&_lock);
        _reconnecting = NO;
        os_unfair_lock_unlock(&_lock);
        if (connected)
        {
            [self bridgeDidRestart];
        }
    }
}

#pragma mark -

- (id<SyphonBridgeService>)service
{
    if (_connection == nil)
    {
        os_unfair_lock_lock(&_lock);
        id<SyphonBridgeService> service = _portService;
        os_unfair_lock_unlock(&_lock);
        return service;
    }
    return [_connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        // An interruption is handled by the interruption handler, nothing to do for a lost message
    }];
}

- (id<SyphonBridgeService>)synchronousService
{
    if (_connection == nil)
    {
        // Over ports, the calls which have replies always wait for them
        return self.service;
    }
    return [_connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) {
        // The reply block is not called, callers treat that as failure
    }];
}

- (void)bridgeDidRestart
{
    // We have a new bridge process, without any of the state we gave the last one
    os_unfair_lock_lock(&_lock);
    NSMutableArray<id<SyphonBridgeRestartHandling>> *endpoints = [NSMutableArray array];
    for (NSString *uuid in _servers)
    {
        id endpoint = [_servers objectForKey:uuid];
        if (endpoint) [endpoints addObject:endpoint];
    }
    for (NSString *uuid in _clients)
    {
        id endpoint = [_clients objectForKey:uuid];
        if (endpoint) [endpoints addObject:endpoint];
    }
    os_unfair_lock_unlock(&_lock);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (id<SyphonBridgeRestartHandling> endpoint in endpoints)
        {
            [endpoint bridgeDidRestart];
        }
    });
}

#pragma mark Endpoints

- (void)addServer:(id<SyphonBridgeServerEndpoint>)server forUUID:(NSString *)uuid
{
    os_unfair_lock_lock(&_lock);
    [_servers setObject:server forKey:uuid];
    os_unfair_lock_unlock(&_lock);
}

- (void)removeServerForUUID:(NSString *)uuid
{
    os_unfair_lock_lock(&_lock);
    [_servers removeObjectForKey:uuid];
    os_unfair_lock_unlock(&_lock);
}

- (void)addClient:(id<SyphonBridgeClientEndpoint>)client forUUID:(NSString *)uuid
{
    os_unfair_lock_lock(&_lock);
    [_clients setObject:client forKey:uuid];
    os_unfair_lock_unlock(&_lock);
}

- (void)removeClientForUUID:(NSString *)uuid
{
    os_unfair_lock_lock(&_lock);
    [_clients removeObjectForKey:uuid];
    os_unfair_lock_unlock(&_lock);
}

- (id<SyphonBridgeServerEndpoint>)serverForUUID:(NSString *)uuid
{
    os_unfair_lock_lock(&_lock);
    id<SyphonBridgeServerEndpoint> result = [_servers objectForKey:uuid];
    os_unfair_lock_unlock(&_lock);
    return result;
}

- (id<SyphonBridgeClientEndpoint>)clientForUUID:(NSString *)uuid
{
    os_unfair_lock_lock(&_lock);
    id<SyphonBridgeClientEndpoint> result = [_clients objectForKey:uuid];
    os_unfair_lock_unlock(&_lock);
    return result;
}

#pragma mark SyphonBridgeHost

- (void)bridgedServer:(NSString *)uuid hasClients:(BOOL)hasClients
{
    [[self serverForUUID:uuid] bridgeSetHasClients:hasClients];
}

- (void)bridgedServer:(NSString *)uuid infoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients
{
    [[self serverForUUID:uuid] bridgeSetInfoClients:infoClients frameClients:frameClients];
}

- (void)remoteServer:(NSString *)uuid didChangeSurface:(IOSurface *)surface
{
    [[self clientForUUID:uuid] bridgeDidChangeSurface:surface];
}

- (void)remoteServerDidPublishFrame:(NSString *)uuid
{
    [[self clientForUUID:uuid] bridgeDidPublishFrame];
}

- (void)remoteServerDidRetire:(NSString *)uuid
{
    [[self clientForUUID:uuid] bridgeDidRetire];
}

@end
