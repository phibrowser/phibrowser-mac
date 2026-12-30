// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

#pragma once

#import "PhiEmbeddedViewClient.h"
#import <Security/Security.h>
#import <dispatch/dispatch.h>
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
static BOOL observeDocumentHost(pid_t parent, dispatch_block_t onRegularBrowserExit) {
    static dispatch_source_t parentExit;
    if (parent <= 1 || getppid() != parent) return NO;
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    parentExit = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, parent, DISPATCH_PROC_EXIT, queue);
    if (!parentExit) return NO;
    dispatch_source_set_event_handler(parentExit, ^{
        if (onRegularBrowserExit) {
            dispatch_async(dispatch_get_main_queue(), onRegularBrowserExit);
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
