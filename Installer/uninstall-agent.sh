#!/bin/sh
# Removes the Syphon bridge agent for the current user.
# An unsandboxed app which uses the framework will install it again unless it opts out.
LABEL="info.v002.Syphon.Bridge.Agent"
/bin/launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
/bin/rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
/bin/rm -rf "$HOME/Library/Application Support/Syphon/SyphonBridge.xpc" "$HOME/Library/Application Support/Syphon/Installer"
/bin/rmdir "$HOME/Library/Application Support/Syphon" 2>/dev/null
/usr/sbin/pkgutil --forget info.v002.Syphon.Bridge.Agent.pkg --volume "$HOME" > /dev/null 2>&1
echo "Removed the Syphon bridge agent."
