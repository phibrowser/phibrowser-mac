// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

//  Use this file to import your target's public headers that you would like to expose to Swift.

#import "ChromiumLauncher.h"
#import "PhiApplication.h"
#import "PhiChromiumBridgeHeader.h"

#if PHI_OSS_BUILD
#import <mach/mach.h>
// Experimental runtime class present only in the lab framework.
@protocol PhiGuestViewProvider
+ (id)attachGuest:(NSView *)page sendPort:(mach_port_t)port
            width:(int)width height:(int)height;
@end

extern mach_port_t PhiLabTakePort(void);
static inline id PhiAttachGuestView(NSView *view) {
    Class<PhiGuestViewProvider> provider = NSClassFromString(@"PhiNativeViewLab");
    if (!provider || ![view isKindOfClass:NSView.class]) return nil;
    mach_port_t send = PhiLabTakePort();
    if (!MACH_PORT_VALID(send)) return nil;
    return [provider attachGuest:view sendPort:send width:800 height:520];
}
#endif
