#import "PhiEmbeddedViewClient.h"
#import <assert.h>

static int detached;
static BOOL incompatible;
static NSUInteger abi = 1;
static NSUInteger capabilities = 7;
static int consumed;
static NSString *expectedPeer;
static BOOL allowPeer = YES;
static BOOL developmentAllowed;
static int developmentCalls;
BOOL PhiDevelopmentChatAllowed(void) { return developmentAllowed; }
mach_port_t PhiTakeGuestPort(void) { ++consumed; return 10; }

@interface Page : NSObject
@end
@implementation Page
- (BOOL)pairedViewConnected { return YES; }
- (BOOL)pushAthenaEvent:(NSString *)json { return YES; }
- (BOOL)resizeGuest:(int)width height:(int)height { return YES; }
- (void)returnGuest { ++detached; }
@end

@interface IncompatiblePage : NSObject
@end
@implementation IncompatiblePage
- (BOOL)pairedViewConnected { return YES; }
- (BOOL)pushAthenaEvent:(NSString *)json { return YES; }
- (BOOL)resizeGuest:(long)width height:(long)height { abort(); }
- (void)returnGuest { ++detached; }
@end

@interface Pool : NSObject
@end
@implementation Pool
- (id)openDevelopmentView:(NSString *)address bootstrap:(NSString *)bootstrap
                     send:(PhiDocumentSend)send service:(NSString *)service width:(int)width height:(int)height {
    assert([bootstrap isEqualToString:@"probe"] && width == 42 && height == 63);
    ++developmentCalls;
    if (incompatible) return [IncompatiblePage new];
    return [Page new];
}
- (id)openAthenaView:(NSString *)address playerURL:(NSString *)playerURL
                send:(PhiDocumentSend)send service:(NSString *)service
              reader:(BOOL)reader width:(int)width height:(int)height {
    if (incompatible) return [IncompatiblePage new];
    return [Page new];
}
@end

@protocol PhiEmbeddedViewBridgeProtocol <NSObject>
@end
@interface PhiEmbeddedViewBridge : NSObject <PhiEmbeddedViewBridgeProtocol>
@end
@implementation PhiEmbeddedViewBridge
+ (NSUInteger)bridgeABIVersion { return abi; }
+ (NSUInteger)bridgeCapabilities { return capabilities; }
+ (BOOL)configurePeerIdentifier:(NSString *)identifier {
    assert([identifier isEqualToString:expectedPeer]);
    return allowPeer;
}
+ (id)connectAthenaPool:(mach_port_t)port { return [Pool new]; }
@end

@interface IncompatibleProvider : NSObject
@end
@implementation IncompatibleProvider
+ (id)connectAthenaPool:(long)port { abort(); }
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 1) {
            assert(!PhiDocumentHostIdentifier() && !PhiConnectAthenaPool() && !consumed);
            return 0;
        }
        expectedPeer = [NSString stringWithUTF8String:argv[1]];
        assert([PhiDocumentHostIdentifier() isEqualToString:expectedPeer]);
        assert(!PhiGuestMethodMatches(IncompatibleProvider.class, @selector(connectAthenaPool:)));
        abi = 2;
        assert(!PhiConnectAthenaPool() && !consumed);
        abi = 1;
        capabilities = 1;
        assert(!PhiConnectAthenaPool() && !consumed);
        capabilities = 3;
        allowPeer = NO;
        assert(!PhiConnectAthenaPool() && !consumed);
        allowPeer = YES;
        id pool = PhiConnectAthenaPool();
        assert(pool && consumed == 1);
        PhiDocumentSend send = ^(NSString *method, NSData *data, PhiDocumentReply reply) {
            reply(nil);
        };
        assert(!PhiOpenAthenaView([NSObject new], @"", nil, send, @"", NO, 1, 2));
        id child = PhiOpenAthenaView(pool, @"", nil, send, @"", NO, 1, 2);
        assert(child && PhiResizeGuest(child, 1, 2) && PhiPairedViewConnected(child));
        assert(PhiPushAthenaEvent(child, @"{}"));
        assert(PhiDetachGuest(child) && detached == 1);
        incompatible = YES;
        assert(!PhiOpenAthenaView(pool, @"", nil, send, @"", YES, 1, 2));
        assert(detached == 2);

        NSDictionary *canary = @{@"CFBundleIdentifier": @"com.phibrowser.canary.athena",
                                 @"AthenaDevelopmentChat": @YES};
        assert(PhiSignedHostEnablesDevelopmentChat(canary));
        assert(!PhiSignedHostEnablesDevelopmentChat(nil));
        NSMutableDictionary *other = [canary mutableCopy];
        other[@"CFBundleIdentifier"] = @"com.phibrowser.athena";
        assert(!PhiSignedHostEnablesDevelopmentChat(other));
        other = [canary mutableCopy];
        for (id flag in @[@NO, @1, @"true"]) {
            other[@"AthenaDevelopmentChat"] = flag;
            assert(!PhiSignedHostEnablesDevelopmentChat(other));
        }
        [other removeObjectForKey:@"AthenaDevelopmentChat"];
        assert(!PhiSignedHostEnablesDevelopmentChat(other));

        incompatible = NO;
        NSString *url = @"http://localhost:18941/";
        developmentAllowed = YES;
        assert(!PhiOpenDevelopmentView(pool, url, @"probe", send, @"", 42, 63));
        capabilities |= PhiGuestDevelopmentChat;
        developmentAllowed = NO;
        assert(!PhiOpenDevelopmentView(pool, url, @"probe", send, @"", 42, 63));
        developmentAllowed = YES;
        assert(!PhiOpenDevelopmentView([NSObject new], url, @"probe", send, @"", 42, 63));
        assert(developmentCalls == 0);
        child = PhiOpenDevelopmentView(pool, url, @"probe", send, @"", 42, 63);
        assert(child && developmentCalls == 1 && PhiDetachGuest(child) && detached == 3);
        incompatible = YES;
        assert(!PhiOpenDevelopmentView(pool, url, @"probe", send, @"", 42, 63));
        assert(developmentCalls == 2 && detached == 4);
    }
}
