#import <Foundation/Foundation.h>
#import "ChromiumGuestImage.h"
#include <assert.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc == 3);
        const void *bridge = (__bridge const void *)NSClassFromString(@"TestBridge");
        const void *provider = (__bridge const void *)NSClassFromString(@"TestProvider");
        assert(bridge && provider);
        assert(!PhiOpenLinkedGuestImage(NULL, provider));
        assert(!PhiOpenLinkedGuestImage(bridge, NULL));
        assert(!dlopen(argv[1], RTLD_NOLOAD | RTLD_LAZY));
        void *linked = PhiOpenLinkedGuestImage(bridge, provider);
        assert(linked);
        int (*entry)(void) = (int (*)(void))dlsym(linked, "ChromeMain");
        assert(entry && entry() == 7);
        assert(!dlopen(argv[1], RTLD_NOLOAD | RTLD_LAZY));
        void *other = dlopen(argv[1], RTLD_LOCAL | RTLD_LAZY);
        assert(other);
        assert(!PhiOpenLinkedGuestImage(bridge, dlsym(other, "ChromeMain")));
        void *missing = dlopen(argv[2], RTLD_LOCAL | RTLD_LAZY);
        assert(missing);
        void *marker = dlsym(missing, "Marker");
        assert(marker && !PhiOpenLinkedGuestImage(marker, marker));
        dlclose(missing);
        dlclose(other);
        dlclose(linked);
    }
    return 0;
}
