/*
    SyphonBridgedServerConnectionManager.m
    Syphon
 */

#import "SyphonBridgedServerConnectionManager.h"
#import "SyphonPrivate.h"
#import <os/lock.h>

@implementation SyphonBridgedServerConnectionManager
{
    SyphonBridgeConnection *_bridge;
    NSString *_bridgedUUID;
    os_unfair_lock _bridgedLock;
    BOOL _bridgedAlive;
    SyphonSafeBool _bridgedHasClients;
    IOSurfaceRef _bridgedSurface;
    NSDictionary<NSString *, id> *_bridgedDescription;
    // Our clients as the bridge last reported them, to give to a restarted bridge
    NSArray<NSString *> *_bridgedInfoClients;
    NSArray<NSString *> *_bridgedFrameClients;
}

- (id)initWithUUID:(NSString *)uuid options:(NSDictionary<NSString *, id> *)options bridge:(SyphonBridgeConnection *)bridge
{
    self = [super initWithUUID:uuid options:options];
    if (self)
    {
        _bridge = bridge;
        _bridgedUUID = [uuid copy];
        _bridgedLock = OS_UNFAIR_LOCK_INIT;
        SyphonSafeBoolSet(&_bridgedHasClients, NO);
    }
    return self;
}

- (void)dealloc
{
    if (_bridgedSurface) CFRelease(_bridgedSurface);
}

- (BOOL)handlesBroadcasts
{
    return YES;
}

- (BOOL)start
{
    __block BOOL result = NO;
    [_bridge addServer:self forUUID:_bridgedUUID];
    [_bridge.synchronousService startServer:_bridgedUUID reply:^(BOOL started) {
        result = started;
    }];
    os_unfair_lock_lock(&_bridgedLock);
    _bridgedAlive = result;
    os_unfair_lock_unlock(&_bridgedLock);
    if (!result)
    {
        [_bridge removeServerForUUID:_bridgedUUID];
    }
    return result;
}

- (void)stop
{
    os_unfair_lock_lock(&_bridgedLock);
    BOOL wasAlive = _bridgedAlive;
    _bridgedAlive = NO;
    IOSurfaceRef surface = _bridgedSurface;
    _bridgedSurface = NULL;
    os_unfair_lock_unlock(&_bridgedLock);
    if (surface) CFRelease(surface);
    if (wasAlive)
    {
        [_bridge removeServerForUUID:_bridgedUUID];
        // Synchronous so the server has been retired before a caller goes on to exit
        [_bridge.synchronousService stopServer:_bridgedUUID];
        [self bridgeSetHasClients:NO];
    }
}

- (BOOL)hasClients
{
    return SyphonSafeBoolGet(&_bridgedHasClients);
}

- (void)setName:(NSString *)name
{
    // The bridge takes the name from the server description
}

- (void)setServerDescription:(NSDictionary<NSString *, id> *)description
{
    os_unfair_lock_lock(&_bridgedLock);
    _bridgedDescription = [description copy];
    BOOL alive = _bridgedAlive;
    os_unfair_lock_unlock(&_bridgedLock);
    if (alive)
    {
        [_bridge.service updateServer:_bridgedUUID description:description];
    }
}

- (void)setSurface:(IOSurfaceRef)surface
{
    os_unfair_lock_lock(&_bridgedLock);
    IOSurfaceRef previous = _bridgedSurface;
    _bridgedSurface = surface ? (IOSurfaceRef)CFRetain(surface) : NULL;
    BOOL alive = _bridgedAlive;
    os_unfair_lock_unlock(&_bridgedLock);
    if (previous) CFRelease(previous);
    if (alive)
    {
        [_bridge.service setSurface:(__bridge IOSurface *)surface forServer:_bridgedUUID];
    }
}

- (void)setSurfaceID:(IOSurfaceID)newID
{
    // Surfaces are passed to the bridge as objects, see -setSurface:
}

- (void)publishNewFrame
{
    [_bridge.service publishFrameForServer:_bridgedUUID];
}

#pragma mark SyphonBridgeServerEndpoint

- (void)bridgeSetHasClients:(BOOL)hasClients
{
    if (SyphonSafeBoolGet(&_bridgedHasClients) != hasClients)
    {
        [self willChangeValueForKey:@"hasClients"];
        SyphonSafeBoolSet(&_bridgedHasClients, hasClients);
        [self didChangeValueForKey:@"hasClients"];
    }
}

- (void)bridgeSetInfoClients:(NSArray<NSString *> *)infoClients frameClients:(NSArray<NSString *> *)frameClients
{
    os_unfair_lock_lock(&_bridgedLock);
    _bridgedInfoClients = [infoClients copy];
    _bridgedFrameClients = [frameClients copy];
    os_unfair_lock_unlock(&_bridgedLock);
}

- (void)bridgeDidRestart
{
    os_unfair_lock_lock(&_bridgedLock);
    BOOL alive = _bridgedAlive;
    NSArray<NSString *> *infoClients = _bridgedInfoClients;
    NSArray<NSString *> *frameClients = _bridgedFrameClients;
    NSDictionary<NSString *, id> *description = _bridgedDescription;
    IOSurfaceRef surface = _bridgedSurface;
    if (surface) CFRetain(surface);
    os_unfair_lock_unlock(&_bridgedLock);
    if (alive)
    {
        id<SyphonBridgeService> service = _bridge.service;
        [service startServer:_bridgedUUID reply:^(BOOL started) {}];
        if (description) [service updateServer:_bridgedUUID description:description];
        // Clients don't know anything happened, the new bridge sends to them where the old one left off
        if (infoClients.count || frameClients.count)
        {
            [service restoreClientsOfServer:_bridgedUUID infoClients:infoClients ?: @[] frameClients:frameClients ?: @[]];
        }
        else
        {
            [self bridgeSetHasClients:NO];
        }
        if (surface)
        {
            [service setSurface:(__bridge IOSurface *)surface forServer:_bridgedUUID];
            [service publishFrameForServer:_bridgedUUID];
        }
    }
    if (surface) CFRelease(surface);
}

@end
