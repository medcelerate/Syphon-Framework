/*
    SyphonBridgeAgentInstaller.h
    Syphon

    Keeps the bridge installed as a launchd agent in the user's session, so that sandboxed apps which
    can't contain a bridge of their own (apps from the Mac App Store) can use Syphon. Private.
 */

#import <Foundation/Foundation.h>

#define kSyphonBridgeAgentLabel @"info.v002.Syphon.Bridge.Agent"

@interface SyphonBridgeAgentInstaller : NSObject
/*
 Call from any process which uses Syphon. Does its work once per process, in the background, and only
 if the process is not sandboxed and its copy of Syphon.framework contains the bridge.

 Installs or updates ~/Library/Application Support/Syphon/SyphonBridge.xpc and
 ~/Library/LaunchAgents/info.v002.Syphon.Bridge.Agent.plist, and starts the agent if it is not running.

 An app can opt out with a boolean NO for SyphonInstallBridgeAgent in its Info.plist, or
 SYPHON_INSTALL_BRIDGE_AGENT=0 in the environment.
 */
+ (void)installIfNeeded;
@end
