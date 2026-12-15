// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

#pragma once

#import <Cocoa/Cocoa.h>
#import <mach/mach.h>
#import <objc/runtime.h>
#import <string.h>

NS_ASSUME_NONNULL_BEGIN

// Keep a local name for the app's expected ABI. The runtime coalesces
// protocols with the same name across images, even when signatures differ.
typedef void (^PhiDocumentReply)(NSData * _Nullable data);
typedef void (^PhiDocumentSend)(NSString *method, NSData *data, PhiDocumentReply reply);

@protocol PhiGuestViewProvider <NSObject>
+ (NSUInteger)bridgeABIVersion;
+ (NSUInteger)bridgeCapabilities;
+ (BOOL)configurePeerIdentifier:(NSString *)identifier;
+ (nullable id)connectAthenaPool:(mach_port_t)port;
- (nullable id)openAthenaView:(NSString *)address playerURL:(nullable NSString *)playerURL
                         send:(PhiDocumentSend)send service:(NSString *)service
                       reader:(BOOL)reader width:(int)width height:(int)height;
- (BOOL)pushAthenaEvent:(NSString *)json;
+ (nullable id)attachPairedView:(NSView *)page service:(NSString *)service
                          width:(int)width height:(int)height;
- (BOOL)pairedViewConnected;
- (BOOL)resizeGuest:(int)width height:(int)height;
- (void)returnGuest;
@end

enum {
    PhiGuestInheritedChannel = 1 << 0,
    PhiGuestDocumentPool = 1 << 1,
    PhiGuestPairedSurface = 1 << 2,
};

// Compare against this architecture's protocol encoding, including BOOL.
// A provider, pool and page handle need not share a class.
static inline BOOL PhiGuestMethodMatches(id _Nullable receiver, SEL selector) {
    if (!receiver) return NO;
    Method method = class_getInstanceMethod(object_getClass(receiver), selector);
    struct objc_method_description expected = protocol_getMethodDescription(
        @protocol(PhiGuestViewProvider), selector, YES, !object_isClass(receiver));
    const char *actual = method ? method_getTypeEncoding(method) : NULL;
    return actual && expected.types && strcmp(actual, expected.types) == 0;
}

static inline Class<PhiGuestViewProvider> _Nullable PhiEmbeddedViewProvider(NSUInteger required) {
    Class<PhiGuestViewProvider> provider = NSClassFromString(@"PhiEmbeddedViewBridge");
    Protocol *contract = NSProtocolFromString(@"PhiEmbeddedViewBridgeProtocol");
    if (!contract || !class_conformsToProtocol(provider, contract) ||
        !PhiGuestMethodMatches(provider, @selector(bridgeABIVersion)) ||
        !PhiGuestMethodMatches(provider, @selector(bridgeCapabilities)) ||
        [provider bridgeABIVersion] != 1 || ([provider bridgeCapabilities] & required) != required) {
        return Nil;
    }
    return provider;
}

// Both inherited guest admission and named peer discovery use the same
// signed local product policy. A remote request cannot choose its identity.
static inline NSString * _Nullable PhiDocumentHostIdentifier(void) {
    NSString *own = NSBundle.mainBundle.bundleIdentifier;
    if ([own isEqualToString:@"com.phibrowser.canary.Mac"]) return @"com.phibrowser.canary.athena";
    if ([own isEqualToString:@"com.phibrowser.Mac"]) return @"com.phibrowser.athena";
    return nil;
}

static inline BOOL PhiResizeGuest(id session, int width, int height) {
    return PhiGuestMethodMatches(session, @selector(resizeGuest:height:)) &&
           [(id<PhiGuestViewProvider>)session resizeGuest:width height:height];
}

static inline BOOL PhiDetachGuest(id session) {
    if (!PhiGuestMethodMatches(session, @selector(returnGuest))) return NO;
    [(id<PhiGuestViewProvider>)session returnGuest];
    return YES;
}

static inline id _Nullable PhiCheckGuest(id _Nullable child, BOOL document) {
    if (!PhiGuestMethodMatches(child, @selector(returnGuest))) return nil;
    if (!PhiGuestMethodMatches(child, @selector(resizeGuest:height:)) ||
        !PhiGuestMethodMatches(child, @selector(pairedViewConnected)) ||
        (document && !PhiGuestMethodMatches(child, @selector(pushAthenaEvent:)))) {
        PhiDetachGuest(child);
        return nil;
    }
    return child;
}

extern mach_port_t PhiTakeGuestPort(void);
static inline id _Nullable PhiConnectAthenaPool(void) {
    Class<PhiGuestViewProvider> provider = PhiEmbeddedViewProvider(PhiGuestInheritedChannel | PhiGuestDocumentPool);
    // Supply the same signed host identity for document pools and named
    // connections. The embedded player has no page-controlled referrer.
    NSString *peer = PhiDocumentHostIdentifier();
    if (!peer || !PhiGuestMethodMatches(provider, @selector(configurePeerIdentifier:)) ||
        !PhiGuestMethodMatches(provider, @selector(connectAthenaPool:)) ||
        ![provider configurePeerIdentifier:peer]) return nil;
    mach_port_t send = PhiTakeGuestPort();
    if (!MACH_PORT_VALID(send)) return nil;
    return [provider connectAthenaPool:send];
}

static inline id _Nullable PhiOpenAthenaView(id pool, NSString *address, NSString * _Nullable playerURL,
                                             PhiDocumentSend send, NSString *service,
                                             BOOL reader, int width, int height) {
    if (!PhiGuestMethodMatches(pool, @selector(openAthenaView:playerURL:send:service:reader:width:height:))) return nil;
    id child = [(id<PhiGuestViewProvider>)pool openAthenaView:address playerURL:playerURL
                                                        send:send service:service
                                                      reader:reader width:width height:height];
    return PhiCheckGuest(child, YES);
}

static inline BOOL PhiPushAthenaEvent(id child, NSString *json) {
    return PhiGuestMethodMatches(child, @selector(pushAthenaEvent:)) &&
           [(id<PhiGuestViewProvider>)child pushAthenaEvent:json];
}

static inline BOOL PhiSupportsPairedSurface(void) {
    Class<PhiGuestViewProvider> provider = PhiEmbeddedViewProvider(PhiGuestPairedSurface);
    NSString *peer = PhiDocumentHostIdentifier();
    return peer && PhiGuestMethodMatches(provider, @selector(configurePeerIdentifier:)) &&
           PhiGuestMethodMatches(provider, @selector(attachPairedView:service:width:height:)) &&
           [provider configurePeerIdentifier:peer];
}

static inline id _Nullable PhiAttachPairedView(NSView *view, NSString *serviceName, int width, int height) {
    if (!PhiSupportsPairedSurface()) return nil;
    Class<PhiGuestViewProvider> provider = PhiEmbeddedViewProvider(PhiGuestPairedSurface);
    return PhiCheckGuest([provider attachPairedView:view service:serviceName width:width height:height], NO);
}

static inline BOOL PhiPairedViewConnected(id session) {
    return PhiGuestMethodMatches(session, @selector(pairedViewConnected)) &&
           [(id<PhiGuestViewProvider>)session pairedViewConnected];
}

NS_ASSUME_NONNULL_END
