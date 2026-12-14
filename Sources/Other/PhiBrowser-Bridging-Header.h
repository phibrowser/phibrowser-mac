// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

//  Use this file to import your target's public headers that you would like to expose to Swift.

#import "ChromiumLauncher.h"
#import "PhiApplication.h"
#import "PhiChromiumBridgeHeader.h"

#import <mach/mach.h>
#import <objc/runtime.h>
#import <string.h>
// Experimental runtime class present only in the lab framework.
@protocol PhiGuestViewProvider
+ (BOOL)supportsPairedSurface;
+ (id)connectAthenaPool:(mach_port_t)port;
- (id)openAthenaView:(NSString *)address token:(NSString *)token service:(NSString *)service
              reader:(BOOL)reader width:(int)width height:(int)height;
+ (BOOL)configureAthenaDocument:(NSString *)address token:(NSString *)token;
+ (id)attachGuest:(NSView *)page sendPort:(mach_port_t)port
            width:(int)width height:(int)height;
+ (id)attachPairedView:(NSView *)page service:(NSString *)service
                 width:(int)width height:(int)height;
- (BOOL)pairedViewConnected;
- (BOOL)resizeGuest:(int)width height:(int)height;
- (void)returnGuest;
@end

static inline BOOL PhiBindTrustedDocument(NSString *address, NSString *token) {
    Class<PhiGuestViewProvider> provider = NSClassFromString(@"PhiNativeViewLab");
    return [(id)provider respondsToSelector:@selector(configureAthenaDocument:token:)] &&
           [provider configureAthenaDocument:address token:token];
}

static inline BOOL PhiLabResize(id session, int width, int height) {
    return [(id)session respondsToSelector:@selector(resizeGuest:height:)] &&
           [(id<PhiGuestViewProvider>)session resizeGuest:width height:height];
}

static inline BOOL PhiLabDetach(id session) {
    if (![(id)session respondsToSelector:@selector(returnGuest)]) return NO;
    [(id<PhiGuestViewProvider>)session returnGuest];
    return YES;
}

// Compare against this architecture's protocol encoding, including BOOL.
// A provider, pool and page handle need not share a class.
static inline BOOL PhiGuestMethodMatches(id receiver, SEL selector) {
    if (!receiver) return NO;
    Method method = class_getInstanceMethod(object_getClass(receiver), selector);
    struct objc_method_description expected = protocol_getMethodDescription(
        @protocol(PhiGuestViewProvider), selector, YES, !object_isClass(receiver));
    const char *actual = method ? method_getTypeEncoding(method) : NULL;
    return actual && expected.types && strcmp(actual, expected.types) == 0;
}

extern mach_port_t PhiLabTakePort(void);
static inline id PhiConnectAthenaPool(void) {
    Class<PhiGuestViewProvider> provider = NSClassFromString(@"PhiNativeViewLab");
    if (!PhiGuestMethodMatches(provider, @selector(connectAthenaPool:))) return nil;
    mach_port_t send = PhiLabTakePort();
    if (!MACH_PORT_VALID(send)) return nil;
    return [provider connectAthenaPool:send];
}

static inline id PhiOpenAthenaView(id pool, NSString *address, NSString *token, NSString *service,
                                   BOOL reader, int width, int height) {
    if (!PhiGuestMethodMatches(pool, @selector(openAthenaView:token:service:reader:width:height:))) return nil;
    id child = [(id<PhiGuestViewProvider>)pool openAthenaView:address token:token service:service
                                                       reader:reader width:width height:height];
    if (!PhiGuestMethodMatches(child, @selector(returnGuest))) return nil;
    if (!PhiGuestMethodMatches(child, @selector(resizeGuest:height:)) ||
        !PhiGuestMethodMatches(child, @selector(pairedViewConnected))) {
        PhiLabDetach(child);
        return nil;
    }
    return child;
}

static inline id PhiAttachGuestView(NSView *view) {
    Class<PhiGuestViewProvider> provider = NSClassFromString(@"PhiNativeViewLab");
    if (!provider || ![view isKindOfClass:NSView.class]) return nil;
    mach_port_t send = PhiLabTakePort();
    if (!MACH_PORT_VALID(send)) return nil;
    return [provider attachGuest:view sendPort:send width:800 height:520];
}

static inline id PhiAttachPairedView(NSView *view, NSString *serviceName, int width, int height) {
    Class<PhiGuestViewProvider> provider = NSClassFromString(@"PhiNativeViewLab");
    if (![(id)provider respondsToSelector:@selector(attachPairedView:service:width:height:)]) return nil;
    return [provider attachPairedView:view service:serviceName width:width height:height];
}

static inline BOOL PhiPairedViewConnected(id session) {
    return [session respondsToSelector:@selector(pairedViewConnected)] &&
           [(id<PhiGuestViewProvider>)session pairedViewConnected];
}

static inline BOOL PhiSupportsPairedSurface(void) {
    Class<PhiGuestViewProvider> provider = NSClassFromString(@"PhiNativeViewLab");
    return [(id)provider respondsToSelector:@selector(supportsPairedSurface)] &&
           [provider supportsPairedSurface];
}
