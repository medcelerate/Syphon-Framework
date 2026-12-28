Syphon is an open source Mac OS X technology that allows applications to share video and still images with one another in realtime. 

See http://syphon.github.io for more information.

This project hosts the Syphon.framework for developers who want to integrate Syphon in their own software. If you are looking for the Syphon plugins for Quartz Composer, Max/Jitter, FFGL, etc, the project for the Syphon Implementations currently at http://github.com/Syphon

## Sandboxed apps (this fork)

Stock Syphon does not work in an App Sandbox. A sandboxed process may not post the distributed notifications servers announce themselves with (they carry a `userInfo`), nor create or look up the named `CFMessagePort`s servers and clients message each other on. It *can* receive announcements, post notifications which have only an object string, open global `IOSurface`s, and use Mach service names which begin with one of its own application groups.

This fork adds three ways round that. The public API is unchanged: the framework picks one for itself from the process's sandbox status, and an unsandboxed process behaves exactly as with upstream Syphon. The protocol other apps see is unchanged too, so apps using this fork interoperate with apps using stock Syphon.

| This process is | It reaches stock-Syphon apps and everything else through | Needs |
|---|---|---|
| not sandboxed | the regular protocol, as upstream | nothing |
| sandboxed, not in the Mac App Store | `SyphonBridge.xpc` embedded in `Syphon.framework`, over `NSXPCConnection`, passing `IOSurface` objects | the framework as built |
| sandboxed, in the Mac App Store | the same bridge running as a launchd agent, over ports named for the app's application group | an application group, and the agent to be installed (see below) |
| sandboxed, with neither | only other apps using this fork, by the direct protocol | nothing |

**The bridge** is modelled on out-of-process FxPlug plug-ins: a separate, unsandboxed process which mediates. It acts as the server's or client's endpoint in the regular protocol on the sandboxed process's behalf, so the other side can't tell the difference. If the bridge exits, a new one takes over the same servers and their clients.

**The agent** is that bridge installed in the user's session. Any *unsandboxed* app using this framework installs it the first time it creates a server or client: it copies the bridge to `~/Library/Application Support/Syphon` and writes `~/Library/LaunchAgents/info.v002.Syphon.Bridge.Agent.plist`. An app can opt out with a boolean `NO` for `SyphonInstallBridgeAgent` in its Info.plist. A sandboxed app finds the agent by posting a notification naming a port in its own application group, so apps from different developers each use their own group and need nothing in common.

**The direct protocol** needs no helper at all, and is what lets two Mac App Store apps from different developers share frames on a Mac with nothing else installed. Every server using this fork speaks it alongside the regular protocol: announcements are distributed notifications with an object string and no `userInfo`, new-frame signals are Darwin notifications (`notify.h`) whose state carries the surface ID, and frames are global `IOSurface`s. Clients use it only for servers they can't reach any other way. Stock Syphon apps don't see it.

### The agent installer

People who only have Mac App Store apps have nothing to install the agent for them, so it can also be given to them on its own. `Installer/build-agent-pkg.sh` builds `SyphonBridgeAgent-<version>.pkg`, which installs the agent for the user who opens it (into their home folder, so it asks for no administrator password) and never replaces a newer agent with an older one. `Installer/uninstall-agent.sh` removes it.

The `Bridge agent installer` workflow in `.github/workflows` publishes that package, signed with a Developer ID and notarized, as a GitHub release when a tag named `agent-v<version>` is pushed, where the version is the `CFBundleVersion` in `Bridge/Info.plist`. The secrets it needs are listed at the top of the workflow file. Increase that `CFBundleVersion` whenever the bridge changes: it is how an installed agent is known to be out of date.

### Building for the Mac App Store

Everything in a Mac App Store app must be sandboxed, and the bridge is not, so:

- delete `Syphon.framework/Versions/A/XPCServices` from the copy embedded in the app before signing it;
- give the app the `com.apple.security.application-groups` entitlement with a group of your own (if it has several, name the one to use in a `SyphonAppGroup` Info.plist key). Without a group the app can still use the direct protocol.

### Building for distribution outside the Mac App Store

Re-sign the nested `SyphonBridge.xpc` with your identity, without the `com.apple.security.app-sandbox` entitlement, before signing the framework and the app.

### Things to know

- A sandboxed app with neither bridge nor agent can't exchange frames with apps using stock Syphon. That needs something outside the sandbox.
- A sandboxed app looking for an agent which isn't there waits half a second, once, the first time it uses Syphon.
- The direct protocol and the agent pass surfaces by ID, which relies on global `IOSurface`s (`kIOSurfaceIsGlobal`). Apple has deprecated these; upstream Syphon depends on them in the same way.
- Direct-protocol frames are signalled with Darwin notifications and delivered on a queue of Syphon's own, so they don't wait for either app's main thread. Finding servers, attaching and retiring still arrive on the main run loop, as they do upstream, so an app needs a running main run loop to notice servers and clients coming and going.
- If the bridge embedded in an app is killed, launchd waits several seconds before starting it again. The agent restarts at once.
- `SYPHON_USE_BRIDGE=1` / `0` in the environment, or a boolean `SyphonUseBridge` key in the app's Info.plist, forces use of a bridge on or off.
