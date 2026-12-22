// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

#import "AthenaHostAdmission.h"
#import "ChromiumGuestImage.h"
#import "PhiApplication.h"
#import "GuestCrashpad.h"
#import <sys/stat.h>
#import <errno.h>

extern void PhiStartDocumentPool(pid_t parent);

@protocol GuestBrowserBridge <NSObject>
+ (instancetype)sharedInstance;
@property(nonatomic, weak) id delegate;
- (void)applicationWillFinishLaunching:(NSNotification *)notification;
- (void)applicationDidFinishLaunching:(NSNotification *)notification;
@end

@interface DocumentApplication : NSApplication <CrAppControlProtocol>
@property(nonatomic, getter=isHandlingSendEvent) BOOL handlingSendEvent;
@end

@implementation DocumentApplication
- (BOOL)setActivationPolicy:(NSApplicationActivationPolicy)policy {
    return policy == NSApplicationActivationPolicyAccessory && [super setActivationPolicy:policy];
}
- (void)activate {}
- (void)activateIgnoringOtherApps:(BOOL)ignoreOtherApps {}
@end

@interface DocumentHost : NSObject <NSApplicationDelegate>
@property(nonatomic) pid_t parent;
@property(nonatomic, strong) id<GuestBrowserBridge> bridge;
@end

@implementation DocumentHost
- (void)initApplication {
    NSApp = [DocumentApplication sharedApplication];
    if (![NSApp isKindOfClass:DocumentApplication.class] ||
        ![NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]) _exit(59);
    NSApp.delegate = self;
}
- (void)applicationWillFinishLaunching:(NSNotification *)note {
    [self.bridge applicationWillFinishLaunching:note];
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [self.bridge applicationDidFinishLaunching:note];
    dispatch_async(dispatch_get_main_queue(), ^{ PhiStartDocumentPool(self.parent); });
}
@end

static BOOL validProfile(NSString *directory) {
    NSString *folder = NSFileManager.defaultManager.currentDirectoryPath;
    struct stat info;
    return [folder.lastPathComponent isEqualToString:@"AthenaPage-Guest"] &&
        [directory.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath
            isEqualToString:folder.stringByResolvingSymlinksInPath] &&
        [directory.lastPathComponent isEqualToString:@"profile"] &&
        lstat(folder.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode) &&
        info.st_uid == getuid() && (info.st_mode & 0077) == 0 &&
        lstat(directory.fileSystemRepresentation, &info) == -1 && errno == ENOENT;
}

int main(int argc, const char *argv[]) {
    if (argc < 4 || strcmp(argv[1], "--athena-page-guest") ||
        strncmp(argv[2], "--user-data-dir=/", strlen("--user-data-dir=/")) ||
        strcmp(argv[argc - 1], "--athena-multi-page")) return 31;
    guestPort = inheritGuestPort();
    if (!MACH_PORT_VALID(guestPort)) return 31;
    @autoreleasepool {
        pid_t parent = getppid();
        NSString *profile = [NSString stringWithUTF8String:argv[2] + strlen("--user-data-dir=")];
        if (!matchesDocumentHost(YES) || !validProfile(profile)) return 47;
        if (!PhiConfigureGuestCrashpad(NSFileManager.defaultManager.currentDirectoryPath)) return 47;
        if (!observeDocumentHost(parent, nil)) return 48;
        Class<GuestBrowserBridge> owner = (Class)NSClassFromString(@"PhiChromiumBridge");
        Class provider = PhiEmbeddedViewProvider(PhiGuestInheritedChannel | PhiGuestDocumentPool);
        void *image = PhiOpenLinkedGuestImage((__bridge const void *)owner, (__bridge const void *)provider);
        if (!image) return 53;
        int (*entry)(int, const char **) = dlsym(image, "ChromeMain");
        static DocumentHost *host;
        host = [DocumentHost new];
        host.parent = parent;
        host.bridge = [owner sharedInstance];
        host.bridge.delegate = host;
        if (host.bridge.delegate != host) return 53;
        // Only the authenticated parent supplies the profile. Do not forward
        // arbitrary switches, external URLs or debugging arguments.
        const char *arguments[] = {
            argv[0], "--athena-page-guest", argv[2], "--athena-multi-page",
            "--no-startup-window", "--no-first-run", "--no-default-browser-check",
            // The macOS notification bridge asks for permission at startup,
            // independently of the Web Notifications and Push APIs.
            "--disable-features=PhiContentSurface,NativeNotifications,SystemNotifications",
            "--disable-extensions",
            "--phi-no-embed-extensions", "--disable-sync", "--disable-background-networking",
            "--disable-backgrounding-occluded-windows", "--disable-notifications", NULL
        };
        return entry((int)(sizeof(arguments) / sizeof(arguments[0])) - 1, arguments);
    }
}
