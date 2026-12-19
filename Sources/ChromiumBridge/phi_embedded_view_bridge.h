// Copyright 2026 The Chromium Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#ifndef CHROME_APP_SHIM_PHI_EMBEDDED_VIEW_BRIDGE_H_
#define CHROME_APP_SHIM_PHI_EMBEDDED_VIEW_BRIDGE_H_

#import <Cocoa/Cocoa.h>
#include <mach/mach.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_OPTIONS(NSUInteger, PhiEmbeddedViewCapability) {
  PhiEmbeddedViewInheritedChannel = 1 << 0,
  PhiEmbeddedViewDocumentPool = 1 << 1,
  PhiEmbeddedViewPairedSurface = 1 << 2,
  PhiEmbeddedViewDevelopmentChat = 1 << 3,
  PhiEmbeddedViewAnswerVisuals = 1 << 4,
};

// Called on the main thread. Reply once on that thread with raw bytes, or
// nil on failure. Each block belongs to exactly one page until it closes.
typedef void (^PhiEmbeddedViewReply)(NSData* _Nullable data);
typedef void (^PhiEmbeddedViewSend)(NSString* method,
                                    NSData* data,
                                    PhiEmbeddedViewReply reply);

// Look up PhiEmbeddedViewBridge in the loaded framework. Require ABI 1 and
// every capability used before transferring rights. All methods and releases
// are main-thread only. Every Mach right is consumed even on failure.
@protocol PhiEmbeddedViewBridgeProtocol <NSObject>
+ (NSUInteger)bridgeABIVersion;
+ (NSUInteger)bridgeCapabilities;

// Before using named services, both processes must pin the peer's signing
// identifier from local signed policy. Immutable for the process lifetime.
+ (BOOL)configurePeerIdentifier:(NSString*)identifier;

// Host process. Run once, then retain each connection or mapping until
// invalidateConnection. A pool shares one inherited connection across maps.
+ (int)runWithFramework:(NSString*)framework
                browser:(NSString*)browser
                profile:(NSString*)profile;
+ (nullable instancetype)connectView:(NSView*)parent
                         receivePort:(mach_port_t)port
                             process:(int)pid;
+ (nullable instancetype)mapAthenaView:(NSView*)parent
                               service:(NSString*)service;
+ (nullable instancetype)listenInView:(NSView*)parent
                              service:(NSString*)service;
- (void)invalidateConnection;

// Disposable browser. Each open returns a child that retains the pool and
// owns its WebContents. Only a player document can specify a frame URL.
+ (nullable instancetype)connectAthenaPool:(mach_port_t)port;
- (nullable instancetype)openAthenaView:(NSString*)address
                              playerURL:(nullable NSString*)playerURL
                                   send:(PhiEmbeddedViewSend)send
                                service:(NSString*)service
                                 reader:(BOOL)reader
                                  width:(int)width
                                 height:(int)height;
- (nullable instancetype)openDevelopmentView:(NSString*)address
                                   bootstrap:(NSString*)bootstrap
                                        send:(PhiEmbeddedViewSend)send
                                     service:(NSString*)service
                                       width:(int)width
                                      height:(int)height;
- (BOOL)pushAthenaEvent:(NSString*)json;

// Paired browser. The caller owns the borrowed view and restores its parent
// after returnGuest. The same lifecycle operations apply to pool children.
+ (nullable instancetype)attachPairedView:(NSView*)page
                                  service:(NSString*)service
                                    width:(int)width
                                   height:(int)height;
- (BOOL)pairedViewConnected;
- (BOOL)resizeGuest:(int)width height:(int)height;
- (void)returnGuest;
@end

@interface PhiEmbeddedViewBridge : NSObject <PhiEmbeddedViewBridgeProtocol>
@end

NS_ASSUME_NONNULL_END

#endif  // CHROME_APP_SHIM_PHI_EMBEDDED_VIEW_BRIDGE_H_
