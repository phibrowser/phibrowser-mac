// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license.

#pragma once

#include <dlfcn.h>
#include <stddef.h>

// A signed guest can be running from macOS's relocated .app.bundle while
// NSBundle still names the original install. Use the bridge's already mapped
// image, including its actual Versions/... path, and never load a second copy.
static inline void *PhiOpenLinkedGuestImage(const void *bridge, const void *provider) {
    Dl_info owner = {0}, peer = {0}, entry = {0};
    if (!bridge || !provider || !dladdr(bridge, &owner) || !owner.dli_fname ||
        !dladdr(provider, &peer) || peer.dli_fbase != owner.dli_fbase) {
        return NULL;
    }
    void *handle = dlopen(owner.dli_fname, RTLD_NOLOAD | RTLD_FIRST | RTLD_LAZY | RTLD_LOCAL);
    if (!handle) return NULL;
    void *chromeMain = dlsym(handle, "ChromeMain");
    if (!chromeMain || !dladdr(chromeMain, &entry) || entry.dli_fbase != owner.dli_fbase) {
        dlclose(handle);
        return NULL;
    }
    return handle;
}
