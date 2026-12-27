/*
    SyphonBridgeProtocol.m
    Syphon
 */

#import "SyphonBridgeProtocol.h"

NSXPCInterface *SyphonBridgeServiceInterface(void)
{
    NSXPCInterface *interface = [NSXPCInterface interfaceWithProtocol:@protocol(SyphonBridgeService)];
    NSSet *plist = [NSSet setWithObjects:[NSDictionary class], [NSArray class], [NSString class], [NSNumber class], nil];
    [interface setClasses:plist forSelector:@selector(updateServer:description:) argumentIndex:1 ofReply:NO];
    NSSet *strings = [NSSet setWithObjects:[NSArray class], [NSString class], nil];
    [interface setClasses:strings forSelector:@selector(restoreClientsOfServer:infoClients:frameClients:) argumentIndex:1 ofReply:NO];
    [interface setClasses:strings forSelector:@selector(restoreClientsOfServer:infoClients:frameClients:) argumentIndex:2 ofReply:NO];
    return interface;
}

NSXPCInterface *SyphonBridgeHostInterface(void)
{
    NSXPCInterface *interface = [NSXPCInterface interfaceWithProtocol:@protocol(SyphonBridgeHost)];
    NSSet *strings = [NSSet setWithObjects:[NSArray class], [NSString class], nil];
    [interface setClasses:strings forSelector:@selector(bridgedServer:infoClients:frameClients:) argumentIndex:1 ofReply:NO];
    [interface setClasses:strings forSelector:@selector(bridgedServer:infoClients:frameClients:) argumentIndex:2 ofReply:NO];
    return interface;
}
