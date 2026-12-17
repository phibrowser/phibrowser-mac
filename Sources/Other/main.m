// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

//  Main entry point for PhiBrowser application with Chromium integration

#import <Cocoa/Cocoa.h>
#import "PhiApplication.h"
#import "ChromiumLauncher.h"
#import "../ChromiumBridge/PhiEmbeddedViewClient.h"
#import "PhiLogging.h"
#import "Phi-Swift.h"

#import <dispatch/dispatch.h>
#import <mach/mach.h>
#import <Security/Security.h>
#import <unistd.h>
// The launcher passes one send right in slot 2. Take it before AppKit
// initializes, then keep it out of the guest's own child processes.
static mach_port_t guestPort;
mach_port_t PhiTakeGuestPort(void) {
    mach_port_t port = guestPort;
    guestPort = MACH_PORT_NULL;
    return port;
}
static mach_port_t inheritGuestPort(void) {
    mach_port_array_t ports = NULL;
    mach_msg_type_number_t count = 0;
    if (mach_ports_lookup(mach_task_self(), &ports, &count) != KERN_SUCCESS) return MACH_PORT_NULL;
    mach_port_t send = count >= 3 ? ports[2] : MACH_PORT_NULL;
    for (unsigned i = 0; i < count; ++i) {
        if (i == 2) continue;
        if (MACH_PORT_VALID(ports[i])) mach_port_deallocate(mach_task_self(), ports[i]);
    }
    if (ports) vm_deallocate(mach_task_self(), (vm_address_t)ports, sizeof(mach_port_t) * count);
    if (!MACH_PORT_VALID(send)) return MACH_PORT_NULL;
    mach_ports_register(mach_task_self(), NULL, 0);
    return send;
}

// Initialized only at page-guest launch, before any command can arrive.
static BOOL developmentChatAllowed;
BOOL PhiDevelopmentChatAllowed(void) { return developmentChatAllowed; }

// Resolve the parent before entering the isolated browser role. Only a
// private, previously unused profile under the launcher's temp root is valid.
static BOOL matchesDocumentHost(BOOL pageGuest) {
#if PHI_OSS_BUILD && !DEBUG
    return YES;
#else
    pid_t parent = getppid();
    if (parent <= 1) return NO;
#if PHI_OSS_BUILD
    if (!pageGuest) return YES;
    NSString *host = @"com.phibrowser.canary.athena";
    NSString *policy = [NSString stringWithFormat:@"identifier \"%@\"", host];
#else
    NSString *host = PhiDocumentHostIdentifier();
    if (!host) return NO;
    NSString *policy = [NSString stringWithFormat:
        @"anchor apple generic and identifier \"%@\" and certificate leaf[subject.OU] = \"87DQ3HMK5G\"", host];
#endif
    SecCodeRef code = NULL;
    SecRequirementRef requirement = NULL;
    NSDictionary *attributes = @{(__bridge NSString *)kSecGuestAttributePid: @(parent)};
    BOOL accepted = SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attributes,
                        kSecCSDefaultFlags, &code) == errSecSuccess &&
                    SecRequirementCreateWithString((__bridge CFStringRef)policy,
                        kSecCSDefaultFlags, &requirement) == errSecSuccess &&
                    SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement) == errSecSuccess &&
                    parent == getppid();
    // Only the verified Canary host can opt in. Read its sealed plist from
    // the same code object, never a path or caller-supplied launch argument.
    if (pageGuest && accepted && [host isEqualToString:@"com.phibrowser.canary.athena"]) {
        CFDictionaryRef info = NULL;
        if (SecCodeCopySigningInformation(code, kSecCSDefaultFlags, &info) == errSecSuccess) {
            NSDictionary *plist = ((__bridge NSDictionary *)info)[(__bridge NSString *)kSecCodeInfoPList];
            developmentChatAllowed = PhiSignedHostEnablesDevelopmentChat(plist);
            CFRelease(info);
        }
    }
    if (code) CFRelease(code);
    if (requirement) CFRelease(requirement);
#if PHI_OSS_BUILD
    // Keep existing local WebUI launch behavior independent of dev access.
    return YES;
#else
    return accepted;
#endif
#endif
}

// Chromium can be inside startup before the AppKit document timer and
// stdin reader exist. Keep the lifetime of this disposable process tied
// to the verified parent even if its main run loop never finishes startup.
static BOOL observeDocumentHost(pid_t parent, BOOL backgroundBrowser) {
    static dispatch_source_t parentExit;
    if (parent <= 1 || getppid() != parent) return NO;
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    parentExit = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, parent, DISPATCH_PROC_EXIT, queue);
    if (!parentExit) return NO;
    dispatch_source_set_event_handler(parentExit, ^{
        if (backgroundBrowser) {
            dispatch_async(dispatch_get_main_queue(), ^{
                // A promoted daily browser now belongs to the user. A hidden
                // one still owns real profiles, so quit through Chromium.
                if (![NSApp isKindOfClass:PhiBackgroundApplication.class] ||
                    !((PhiBackgroundApplication *)NSApp).promoted) {
                    [NSApp terminate:nil];
                }
            });
            return;
        }
        // Give normal pipe teardown a chance. On an orphan only, avoid
        // running Chromium's process destructors from a background queue.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), queue, ^{
            if (getppid() != parent) _exit(0);
        });
    });
    dispatch_resume(parentExit);
    return getppid() == parent;
}

int main(int argc, const char * argv[]) {
    BOOL backgroundBrowser = argc > 1 && !strcmp(argv[1], "--athena-background");
    for (int i = 1; i < argc; ++i) {
        if (!strncmp(argv[i], "--athena-background", strlen("--athena-background")) &&
            (i != 1 || !backgroundBrowser)) return 31;
    }
    BOOL fixture = NO;
#if ATHENA_LIVE_QA
    fixture = backgroundBrowser && argc == 3 &&
        !strncmp(argv[2], "--user-data-dir=/", strlen("--user-data-dir=/"));
#endif
    if (backgroundBrowser) {
#if PHI_OSS_BUILD
        return 47;
#else
        if (argc != 2 && !fixture) return 31;
        pid_t launcher = getppid();
        if (!matchesDocumentHost(NO) || launcher != getppid()) return 47;
        if (!fixture && !observeDocumentHost(launcher, YES)) return 48;
#endif
    }
    BOOL temporarySpace = argc > 1 && !strcmp(argv[1], "--athena-temporary-space");
    BOOL pageGuest = argc > 1 && !strcmp(argv[1], "--athena-page-guest");
#if ATHENA_LIVE_QA
    BOOL liveCheck = argc > 1 && !strcmp(argv[1], "--athena-live-check");
#else
    BOOL liveCheck = NO;
#endif
    if ((temporarySpace || liveCheck) && (argc < 3 || strncmp(argv[2], "--user-data-dir=", strlen("--user-data-dir=")))) return 31;
    if (pageGuest) {
        guestPort = inheritGuestPort();
        if (!MACH_PORT_VALID(guestPort) || argc < 3 ||
            strncmp(argv[2], "--user-data-dir=", strlen("--user-data-dir="))) return 31;
    }
    @try {
        if (pageGuest || liveCheck || temporarySpace || fixture) {
            pid_t launcher = getppid();
            NSString *path = FileSystemUtils.launchUserDataDirectory;
            NSString *parent = path.stringByDeletingLastPathComponent;
            if (!matchesDocumentHost(pageGuest) || ![path.lastPathComponent isEqualToString:@"profile"] ||
                ![parent.lastPathComponent hasPrefix:@"AthenaPage-"] ||
                ![parent.stringByResolvingSymlinksInPath isEqualToString:
                    NSFileManager.defaultManager.currentDirectoryPath.stringByResolvingSymlinksInPath] ||
                [NSFileManager.defaultManager fileExistsAtPath:path]) return 47;
            if (!observeDocumentHost(launcher, fixture)) return 48;
#if ATHENA_LIVE_QA
            // A signed two-process test stages its previous disposable
            // profile only after the empty destination and parent checks.
            NSString *prior = [parent stringByAppendingPathComponent:@"restore-prior"];
            if (fixture && [NSFileManager.defaultManager fileExistsAtPath:prior]) {
                if (![prior.stringByResolvingSymlinksInPath.stringByDeletingLastPathComponent
                        isEqualToString:parent.stringByResolvingSymlinksInPath] ||
                    ![NSFileManager.defaultManager moveItemAtPath:prior toPath:path error:nil]) return 49;
            }
#endif
            // A disposable guest must never run maintenance on the user's browser.
            [[ChromiumLauncher sharedInstance] launchChromiumWithArgc:argc argv:argv];
            return 0;
        }
        // Reassert Phi's explicit language before any code accesses Bundle.main.
        [AppLanguageBootstrap reconcileBeforeBundleAccess];

        [PhiLoggingRuntime installSharedLogging];
        AppLogInfo(@"PhiBrowser starting with main entry point...");
        AppLogInfo(@"Command line arguments: argc=%d", argc);
        
        for (int i = 0; i < argc; i++) {
            AppLogDebug(@"argv[%d]: %s", i, argv[i]);
        }
#if DEBUG
        if (EnvironmentChecker.isRunningPreview) {
            AppLogInfo(@"Running in Xcode Preview environment");
            [[NSThread currentThread] setName:@"main"];
            [PhiChromiumCoordinator.shared initApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
            return NSApplicationMain(argc, (const char **)argv);
        }
#endif

        // Finish any interrupted user-data removal before Chromium — or the
        // Time Machine bootstrap below — reads or writes any state: stops a
        // still-running detached cleaner, clears canonical-path residue, and
        // sweeps moved-aside leftovers. See UserDataRemoval.
        [UserDataRemovalBootstrap takeOverPendingRemovalIfNeeded];

        if ([TimeMachineBootstrap recoverPendingRestoreIfNeeded]) {
            AppLogInfo(@"Time Machine restore recovery is handling startup; exiting current process.");
            return 0;
        }

        [TimeMachineBootstrap prepareBackupIfNeeded];
        
        ChromiumLauncher *launcher = [ChromiumLauncher sharedInstance];
        if (!launcher) {
            AppLogError(@"Failed to create ChromiumLauncher singleton");
            return 1;
        }
        
        AppLogInfo(@"ChromiumLauncher singleton created (Chromium will initialize after app launch)");
        [launcher launchChromiumWithArgc:argc argv:(const char **)argv];
        if (!backgroundBrowser) [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    } @catch (NSException *exception) {
        AppLogError(@"Exception in main: %@ - %@", exception.name, exception.reason);
        AppLogError(@"Exception callstack: %@", exception.callStackSymbols);
        return 1;
    }
}
