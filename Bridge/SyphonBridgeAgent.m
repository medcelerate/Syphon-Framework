/*
    SyphonBridgeAgent.m
    SyphonBridge
 */

#import "SyphonBridgeAgent.h"
#import "SyphonBridgeSession.h"
#import "SyphonBridgePortTransport.h"

@implementation SyphonBridgeAgent
{
    // Keyed by the requesting process's port name. Only used on the main thread.
    NSMutableDictionary<NSString *, SyphonBridgePortChannel *> *_channels;
}

- (void)run
{
    _channels = [NSMutableDictionary dictionary];
    NSDistributedNotificationCenter *center = [NSDistributedNotificationCenter defaultCenter];
    [center addObserver:self
               selector:@selector(handleRequest:)
                   name:SyphonBridgeRequestNotification
                 object:nil
     suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    // Processes which were waiting for a bridge, or were using one which has gone, ask again
    [center postNotificationName:SyphonBridgeAvailableNotification object:nil userInfo:nil deliverImmediately:YES];
    [[NSRunLoop mainRunLoop] run];
}

- (void)handleRequest:(NSNotification *)notification
{
    NSString *name = notification.object;
    // Only names of the form the framework generates, so we can't be made to claim an unrelated Mach service name
    if (![name isKindOfClass:[NSString class]]
        || name.length > 100
        || [name rangeOfString:kSyphonBridgePortNameInfix].location == NSNotFound
        || _channels[name] != nil)
    {
        return;
    }
    NSString *agentName = [name stringByAppendingString:kSyphonBridgePortNameAgentSuffix];
    SyphonBridgePortChannel *channel = [[SyphonBridgePortChannel alloc] initWithLocalName:agentName];
    if (channel == nil)
    {
        // Another agent has answered
        return;
    }
    SyphonBridgeSession *session = [[SyphonBridgeSession alloc] initWithHost:[[SyphonBridgePortHostProxy alloc] initWithChannel:channel]];
    channel.handler = ^NSArray *(SInt32 msgid, NSArray *args) {
        return SyphonBridgePortDispatchToService(session, msgid, args);
    };
    __weak SyphonBridgeAgent *weakSelf = self;
    channel.invalidationHandler = ^{
        // The process has gone, and so does everything it was doing
        [session invalidate];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf removeChannelNamed:name];
        });
    };
    _channels[name] = channel;
    if (![channel connectToRemoteName:name])
    {
        [session invalidate];
        [self removeChannelNamed:name];
        return;
    }
    [channel send:kSyphonBridgePortMessageHello args:@[@(kSyphonBridgeProtocolVersion)]];
}

- (void)removeChannelNamed:(NSString *)name
{
    [_channels[name] invalidate];
    [_channels removeObjectForKey:name];
}

@end
