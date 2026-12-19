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
#import "../ChromiumBridge/AthenaHostAdmission.h"

static void quitUnpromotedBrowser(void) {
    // A promoted browser now belongs to the user.
    if (![NSApp isKindOfClass:PhiBackgroundApplication.class] ||
        !((PhiBackgroundApplication *)NSApp).promoted) {
        [NSApp terminate:nil];
    }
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
        if (!fixture && !observeDocumentHost(launcher, ^{ quitUnpromotedBrowser(); })) return 48;
        // Register the companion as an accessory after the signed parent and
        // launch role have been validated, but before Chromium starts and
        // LaunchServices publishes the process. Chromium still needs a normal
        // application object for its hidden bootstrap window.
        PhiBackgroundApplication *background = [PhiBackgroundApplication sharedApplication];
        // AppKit may reject the policy change before NSApplicationMain has
        // established the application run loop. PhiChromiumCoordinator
        // applies the same policy again during normal initialization, so a
        // false result here must not abort the authenticated background role.
        (void)[background setActivationPolicy:NSApplicationActivationPolicyAccessory];
#endif
    }
    BOOL pageGuest = argc > 1 && !strcmp(argv[1], "--athena-page-guest");
#if ATHENA_LIVE_QA
    BOOL liveCheck = argc > 1 && !strcmp(argv[1], "--athena-live-check");
#else
    BOOL liveCheck = NO;
#endif
    if (liveCheck && (argc < 3 || strncmp(argv[2], "--user-data-dir=", strlen("--user-data-dir=")))) return 31;
    if (pageGuest) {
        guestPort = inheritGuestPort();
        if (!MACH_PORT_VALID(guestPort) || argc < 3 ||
            strncmp(argv[2], "--user-data-dir=", strlen("--user-data-dir="))) return 31;
    }
    @try {
        if (pageGuest || liveCheck || fixture) {
            pid_t launcher = getppid();
            NSString *path = FileSystemUtils.launchUserDataDirectory;
            NSString *parent = path.stringByDeletingLastPathComponent;
            if (!matchesDocumentHost(pageGuest) || ![path.lastPathComponent isEqualToString:@"profile"] ||
                ![parent.lastPathComponent hasPrefix:@"AthenaPage-"] ||
                ![parent.stringByResolvingSymlinksInPath isEqualToString:
                    NSFileManager.defaultManager.currentDirectoryPath.stringByResolvingSymlinksInPath] ||
                [NSFileManager.defaultManager fileExistsAtPath:path]) return 47;
            dispatch_block_t onExit = nil;
            if (fixture) onExit = ^{ quitUnpromotedBrowser(); };
            if (!observeDocumentHost(launcher, onExit)) return 48;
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
