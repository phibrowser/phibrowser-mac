// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

//  Main entry point for PhiBrowser application with Chromium integration

#import <Cocoa/Cocoa.h>
#import "PhiApplication.h"
#import "ChromiumLauncher.h"
#import "PhiLogging.h"
#import "Phi-Swift.h"

#import <mach/mach.h>
// The launcher passes one send right in slot 2. Take it before AppKit
// initializes, then keep it out of the guest's own child processes.
static mach_port_t labPort;
mach_port_t PhiLabTakePort(void) {
    mach_port_t port = labPort;
    labPort = MACH_PORT_NULL;
    return port;
}
static mach_port_t inheritLabPort(void) {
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

int main(int argc, const char * argv[]) {
#if PHI_OSS_BUILD
    if (argc > 2 && !strcmp(argv[1], "--athena-native-lab") &&
        !strcmp(argv[2], "--athena-layer-probe")) {
        labPort = inheritLabPort();
    }
#endif
    BOOL pageGuest = argc > 1 && !strcmp(argv[1], "--athena-page-guest");
    if (pageGuest) {
        labPort = inheritLabPort();
        if (!MACH_PORT_VALID(labPort) || argc < 3 ||
            strncmp(argv[2], "--user-data-dir=", strlen("--user-data-dir="))) return 31;
    }
    @try {
        if (pageGuest) {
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
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    } @catch (NSException *exception) {
        AppLogError(@"Exception in main: %@ - %@", exception.name, exception.reason);
        AppLogError(@"Exception callstack: %@", exception.callStackSymbols);
        return 1;
    }
}
