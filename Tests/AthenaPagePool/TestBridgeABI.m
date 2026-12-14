#import "Bridge.h"
#import <assert.h>

static int detached;
static BOOL incompatible;
mach_port_t PhiLabTakePort(void) { return 10; }

@interface Page : NSObject
@end
@implementation Page
- (BOOL)pairedViewConnected { return YES; }
- (BOOL)resizeGuest:(int)width height:(int)height { return YES; }
- (void)returnGuest { ++detached; }
@end

@interface IncompatiblePage : NSObject
@end
@implementation IncompatiblePage
- (BOOL)pairedViewConnected { return YES; }
- (BOOL)resizeGuest:(long)width height:(long)height { abort(); }
- (void)returnGuest { ++detached; }
@end

@interface Pool : NSObject
@end
@implementation Pool
- (id)openAthenaView:(NSString *)address token:(NSString *)token service:(NSString *)service
              reader:(BOOL)reader width:(int)width height:(int)height {
    if (incompatible) return [IncompatiblePage new];
    return [Page new];
}
@end

@interface PhiNativeViewLab : NSObject
@end
@implementation PhiNativeViewLab
+ (id)connectAthenaPool:(mach_port_t)port { return [Pool new]; }
@end

@interface IncompatibleProvider : NSObject
@end
@implementation IncompatibleProvider
+ (id)connectAthenaPool:(long)port { abort(); }
@end

int main(void) {
    @autoreleasepool {
        assert(!PhiGuestMethodMatches(IncompatibleProvider.class, @selector(connectAthenaPool:)));
        id pool = PhiConnectAthenaPool();
        assert(pool);
        assert(!PhiOpenAthenaView([NSObject new], @"", @"", @"", NO, 1, 2));
        id child = PhiOpenAthenaView(pool, @"", @"", @"", NO, 1, 2);
        assert(child && PhiLabResize(child, 1, 2) && PhiPairedViewConnected(child));
        assert(PhiLabDetach(child) && detached == 1);
        incompatible = YES;
        assert(!PhiOpenAthenaView(pool, @"", @"", @"", YES, 1, 2));
        assert(detached == 2);
    }
}
