// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

#import "PageGuest/GuestCrashpad.h"
#import <assert.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *root = [NSString stringWithUTF8String:argv[1]];
        NSString *first = [root stringByAppendingPathComponent:@"guest one"];
        NSString *second = [root stringByAppendingPathComponent:@"guest two"];
        assert(mkdir(first.fileSystemRepresentation, 0700) == 0);
        assert(mkdir(second.fileSystemRepresentation, 0700) == 0);
        assert(setenv("BREAKPAD_DUMP_LOCATION", argv[1], 1) == 0);
        assert(PhiConfigureGuestCrashpad(first));
        NSString *database = [first stringByAppendingPathComponent:@"Crashpad"];
        assert(strcmp(getenv("BREAKPAD_DUMP_LOCATION"), database.fileSystemRepresentation) == 0);
        struct stat info;
        assert(lstat(database.fileSystemRepresentation, &info) == 0);
        assert(S_ISDIR(info.st_mode) && (info.st_mode & 0777) == 0700);
        assert(!PhiConfigureGuestCrashpad(first));

        NSString *link = [second stringByAppendingPathComponent:@"Crashpad"];
        assert(symlink(database.fileSystemRepresentation, link.fileSystemRepresentation) == 0);
        assert(!PhiConfigureGuestCrashpad(second));
        assert(unlink(link.fileSystemRepresentation) == 0);
        assert(PhiConfigureGuestCrashpad(second));
        assert(strcmp(getenv("BREAKPAD_DUMP_LOCATION"), link.fileSystemRepresentation) == 0);
    }
    return 0;
}
