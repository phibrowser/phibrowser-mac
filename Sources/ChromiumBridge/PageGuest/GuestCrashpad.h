// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

#pragma once

#import <Foundation/Foundation.h>
#import <stdlib.h>
#import <sys/stat.h>
#import <unistd.h>

// ChromeCrashReporterClient::Create reads this override before starting
// Crashpad. The default database ignores --user-data-dir on macOS.
static inline BOOL PhiConfigureGuestCrashpad(NSString *folder) {
    NSString *path = [folder stringByAppendingPathComponent:@"Crashpad"];
    const char *directory = path.fileSystemRepresentation;
    struct stat info;
    // Every guest has a fresh private working directory. Never reuse a
    // pre-existing database or follow a link to another profile.
    return mkdir(directory, 0700) == 0 &&
        lstat(directory, &info) == 0 && S_ISDIR(info.st_mode) &&
        info.st_uid == getuid() && (info.st_mode & 0777) == 0700 &&
        setenv("BREAKPAD_DUMP_LOCATION", directory, 1) == 0;
}
