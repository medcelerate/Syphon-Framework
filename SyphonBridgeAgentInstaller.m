/*
    SyphonBridgeAgentInstaller.m
    Syphon
 */

#import "SyphonBridgeAgentInstaller.h"
#import "SyphonBridgeConnection.h"
#import <unistd.h>

@implementation SyphonBridgeAgentInstaller

+ (BOOL)isAllowed
{
    const char *env = getenv("SYPHON_INSTALL_BRIDGE_AGENT");
    if (env)
    {
        return atoi(env) != 0;
    }
    id setting = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"SyphonInstallBridgeAgent"];
    if ([setting respondsToSelector:@selector(boolValue)])
    {
        return [setting boolValue];
    }
    return YES;
}

+ (void)installIfNeeded
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (getenv("APP_SANDBOX_CONTAINER_ID") != NULL || ![self isAllowed])
        {
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [self install];
        });
    });
}

+ (int)launchctl:(NSArray<NSString *> *)arguments
{
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/launchctl"];
    task.arguments = arguments;
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![task launchAndReturnError:NULL])
    {
        return -1;
    }
    [task waitUntilExit];
    return task.terminationStatus;
}

+ (NSInteger)versionOfBundleAtURL:(NSURL *)url
{
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[url URLByAppendingPathComponent:@"Contents/Info.plist"]];
    id version = info[(NSString *)kCFBundleVersionKey];
    return [version respondsToSelector:@selector(integerValue)] ? [version integerValue] : -1;
}

+ (void)install
{
    NSFileManager *manager = [NSFileManager defaultManager];
    // The bridge is beside the framework's executable. A framework built for the Mac App Store doesn't have it.
    NSURL *frameworkExecutable = [[NSBundle bundleForClass:[SyphonBridgeConnection class]] executableURL];
    NSURL *source = [[[frameworkExecutable URLByResolvingSymlinksInPath] URLByDeletingLastPathComponent]
                     URLByAppendingPathComponent:@"XPCServices/SyphonBridge.xpc"];
    if (![manager fileExistsAtPath:source.path])
    {
        return;
    }
    NSURL *library = [manager URLForDirectory:NSLibraryDirectory inDomain:NSUserDomainMask appropriateForURL:nil create:NO error:NULL];
    if (library == nil)
    {
        return;
    }
    NSURL *supportDirectory = [library URLByAppendingPathComponent:@"Application Support/Syphon"];
    NSURL *destination = [supportDirectory URLByAppendingPathComponent:@"SyphonBridge.xpc"];
    NSURL *agentsDirectory = [library URLByAppendingPathComponent:@"LaunchAgents"];
    NSURL *plistURL = [agentsDirectory URLByAppendingPathComponent:[kSyphonBridgeAgentLabel stringByAppendingPathExtension:@"plist"]];
    NSString *executable = [destination URLByAppendingPathComponent:@"Contents/MacOS/SyphonBridge"].path;
    NSDictionary *plist = @{@"Label": kSyphonBridgeAgentLabel,
                            @"ProgramArguments": @[executable, @"--agent"],
                            @"RunAtLoad": @YES,
                            @"KeepAlive": @YES,
                            @"ThrottleInterval": @1,
                            @"ProcessType": @"Interactive",
                            @"LimitLoadToSessionType": @"Aqua"};
    NSString *domain = [NSString stringWithFormat:@"gui/%u", getuid()];
    NSString *target = [domain stringByAppendingFormat:@"/%@", kSyphonBridgeAgentLabel];

    // Never replace a newer bridge with an older one: apps with different versions of the framework share it
    NSInteger installedVersion = [manager fileExistsAtPath:executable] ? [self versionOfBundleAtURL:destination] : -1;
    BOOL current = installedVersion >= [self versionOfBundleAtURL:source]
                    && [[NSDictionary dictionaryWithContentsOfURL:plistURL] isEqualToDictionary:plist];
    if (current && [self launchctl:@[@"print", target]] == 0)
    {
        // Installed and loaded
        return;
    }
    if (!current)
    {
        [self launchctl:@[@"bootout", target]];
        if (![manager createDirectoryAtURL:supportDirectory withIntermediateDirectories:YES attributes:nil error:NULL]
            || ![manager createDirectoryAtURL:agentsDirectory withIntermediateDirectories:YES attributes:nil error:NULL])
        {
            return;
        }
        if (installedVersion < [self versionOfBundleAtURL:source])
        {
            [manager removeItemAtURL:destination error:NULL];
            if (![manager copyItemAtURL:source toURL:destination error:NULL])
            {
                return;
            }
        }
        if (![plist writeToURL:plistURL atomically:YES])
        {
            return;
        }
    }
    if ([self launchctl:@[@"bootstrap", domain, plistURL.path]] != 0)
    {
        NSLog(@"Syphon: could not start the bridge agent which lets sandboxed apps use Syphon.");
    }
}

@end
