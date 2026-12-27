/*
    main.m
    SyphonBridge

    Lets sandboxed processes take part in Syphon. It is not sandboxed itself. See SyphonBridgeProtocol.h.

    It runs either as an XPC service of the app which embeds Syphon.framework, or, started with --agent,
    as a launchd agent serving every sandboxed app which has no bridge of its own.
 */

#import <Foundation/Foundation.h>
#import "SyphonBridgeProtocol.h"
#import "SyphonBridgeSession.h"
#import "SyphonBridgeAgent.h"

@interface SyphonBridgeListenerDelegate : NSObject <NSXPCListenerDelegate>
@end

@implementation SyphonBridgeListenerDelegate

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection
{
    connection.exportedInterface = SyphonBridgeServiceInterface();
    connection.remoteObjectInterface = SyphonBridgeHostInterface();
    id<SyphonBridgeHost> host = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {}];
    SyphonBridgeSession *session = [[SyphonBridgeSession alloc] initWithHost:host];
    connection.exportedObject = session;
    // If the process goes away, so does everything it was doing
    connection.invalidationHandler = ^{
        [session invalidate];
    };
    connection.interruptionHandler = ^{
        [session invalidate];
    };
    [connection resume];
    return YES;
}

@end

int main(int argc, const char *argv[])
{
    // Started by launchd as an agent rather than as an app's XPC service
    for (int i = 1; i < argc; i++)
    {
        if (strcmp(argv[i], "--agent") == 0)
        {
            @autoreleasepool {
                [[[SyphonBridgeAgent alloc] init] run];
            }
            return 0;
        }
    }
    static SyphonBridgeListenerDelegate *delegate;
    delegate = [[SyphonBridgeListenerDelegate alloc] init];
    NSXPCListener *listener = [NSXPCListener serviceListener];
    listener.delegate = delegate;
    // Does not return
    [listener resume];
    return 0;
}
