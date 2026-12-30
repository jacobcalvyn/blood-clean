// Native macOS bridge for Blood Clean.
// Uses Blood's native slice ABI: `[u8]` -> `(const uint8_t *ptr, size_t len)`,
// `mut [u8]` -> `(uint8_t *ptr, size_t cap)`, and `mut T` -> `T *`.

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <Security/Security.h>
#import <ServiceManagement/ServiceManagement.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/mach_time.h>
#include <mach/processor_info.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/vnode.h>
#include <time.h>
#include <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000
#endif

#define BC_SCAN_SKIP_TCC           1u
#define BC_SCAN_SKIP_CLOUD         2u
#define BC_SCAN_SKIP_PACKAGES      4u
#define BC_SCAN_INCLUDE_INSTALLERS 8u

typedef struct {
    uint64_t allocated_bytes;
    uint64_t logical_bytes;
    uint64_t file_count;
    uint64_t dir_count;
    uint64_t skipped_denied;
    uint8_t truncated;
    uint8_t _pad[7];
} BcTreeMeasure;

static _Atomic uint64_t g_bc_cancel_gen = 0;

void bc_set_cancel_gen(uint64_t gen) {
    atomic_store_explicit(&g_bc_cancel_gen, gen, memory_order_relaxed);
}

static inline int bc_is_gen_cancelled(uint64_t expected_gen) {
    return expected_gen != 0 &&
        atomic_load_explicit(&g_bc_cancel_gen, memory_order_relaxed) != expected_gen;
}

typedef struct {
    uint64_t total_bytes;
    uint64_t free_bytes;
    uint64_t available_important_bytes;
    uint64_t purgeable_bytes;
    uint64_t used_bytes;
} BcDiskStats;

typedef struct {
    uint64_t mem_total;
    uint64_t mem_used;
    uint64_t mem_wired;
    uint64_t mem_compressed;
    uint64_t mem_cached;
    uint64_t mem_free;
    uint64_t mem_swap_used;
    uint64_t mem_swap_total;
    double cpu_user_pct;
    double cpu_sys_pct;
    double cpu_idle_pct;
    uint32_t cpu_cores;
    uint32_t thermal_state;
    uint32_t mem_pressure_level;
    uint32_t _reserved_pad;
    uint64_t uptime_secs;
    int32_t battery_pct;
    int32_t battery_charging;
} BcSystemMetrics;

static size_t bc_copy_cstr(const char *src, uint8_t *dst, size_t cap) {
    if (!dst || cap == 0 || !src) return 0;
    size_t len = strlen(src);
    if (len > cap) len = cap;
    memcpy(dst, src, len);
    return len;
}

static int bc_has_nul(const uint8_t *ptr, size_t len) {
    if (!ptr) return 1;
    for (size_t i = 0; i < len; ++i) {
        if (ptr[i] == 0) return 1;
    }
    return 0;
}

static NSString *bc_nsstring(const uint8_t *ptr, size_t len) {
    if (!ptr || len == 0 || bc_has_nul(ptr, len)) return @"";
    NSString *s = [[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding];
    return s;
}

static int bc_to_cpath(const uint8_t *ptr, size_t len, char *buf, size_t cap) {
    if (!ptr || len == 0 || len >= cap) return -1;
    for (size_t i = 0; i < len; ++i) {
        if (ptr[i] == 0) return -1;
    }
    memcpy(buf, ptr, len);
    buf[len] = '\0';
    return 0;
}

static void bc_append_raw(uint8_t *dst, size_t cap, size_t *pos, const char *src) {
    if (!dst || !pos || !src || *pos >= cap) return;
    size_t len = strlen(src);
    size_t avail = cap - *pos;
    if (len > avail) len = avail;
    memcpy(dst + *pos, src, len);
    *pos += len;
}

static void bc_append_sanitized(uint8_t *dst, size_t cap, size_t *pos, const char *src) {
    if (!dst || !pos || !src || *pos >= cap) return;
    for (const unsigned char *p = (const unsigned char *)src; *p != '\0'; ++p) {
        if (*pos >= cap) break;
        unsigned char c = *p;
        if (c == '\t' || c == '\n' || c == '\r') {
            dst[(*pos)++] = (uint8_t)' ';
        } else {
            dst[(*pos)++] = (uint8_t)c;
        }
    }
}

static void bc_append_byte(uint8_t *dst, size_t cap, size_t *pos, uint8_t b) {
    if (!dst || !pos || *pos >= cap) return;
    dst[(*pos)++] = b;
}

uint64_t bc_now_epoch_secs(void) {
    time_t now = time(NULL);
    return now > 0 ? (uint64_t)now : 0;
}

int32_t bc_get_home_dir(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSString *home = NSHomeDirectory();
        if (!home) return -1;
        const char *utf8 = [home UTF8String];
        if (!utf8) return -1;
        return (int32_t)bc_copy_cstr(utf8, out_buf, out_cap);
    }
}

int32_t bc_get_macos_info(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSProcessInfo *pi = [NSProcessInfo processInfo];
        NSOperatingSystemVersion v = [pi operatingSystemVersion];

        char brand[128] = {0};
        size_t brand_len = sizeof(brand) - 1;
        if (sysctlbyname("machdep.cpu.brand_string", brand, &brand_len, NULL, 0) != 0 || brand[0] == '\0') {
            snprintf(brand, sizeof(brand), "Apple Silicon");
        }

        char formatted[256] = {0};
        snprintf(
            formatted,
            sizeof(formatted),
            "%s · macOS %ld.%ld.%ld",
            brand,
            (long)v.majorVersion,
            (long)v.minorVersion,
            (long)v.patchVersion
        );
        return (int32_t)bc_copy_cstr(formatted, out_buf, out_cap);
    }
}

int32_t bc_move_to_trash(
    const uint8_t *path_ptr,
    size_t path_len,
    uint8_t *err_buf,
    size_t err_cap,
    uint64_t *out_err_len
) {
    if (out_err_len) *out_err_len = 0;
    if (!path_ptr || path_len == 0) {
        size_t n = bc_copy_cstr("Empty path", err_buf, err_cap);
        if (out_err_len) *out_err_len = n;
        return -1;
    }
    @autoreleasepool {
        NSString *nsPath = bc_nsstring(path_ptr, path_len);
        if (!nsPath || nsPath.length == 0) {
            size_t n = bc_copy_cstr("Invalid UTF-8 path", err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }
        NSURL *url = [NSURL fileURLWithPath:nsPath];
        NSError *error = nil;
        NSURL *resulting = nil;
        BOOL ok = [[NSFileManager defaultManager] trashItemAtURL:url
                                                resultingItemURL:&resulting
                                                           error:&error];
        if (!ok) {
            const char *msg = error ? [[error localizedDescription] UTF8String] : "Failed to move item to Trash";
            size_t n = bc_copy_cstr(msg, err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }
        return 0;
    }
}

int32_t bc_resolve_parent_path(
    const uint8_t *path_ptr,
    size_t path_len,
    uint8_t *out_buf,
    size_t out_cap
) {
    char cpath[2048];
    if (bc_to_cpath(path_ptr, path_len, cpath, sizeof(cpath)) != 0) return -1;
    if (!out_buf || out_cap == 0) return -1;

    // Trim trailing slashes (keeping root "/")
    size_t len = strlen(cpath);
    while (len > 1 && cpath[len - 1] == '/') {
        cpath[--len] = '\0';
    }
    if (len == 1 && cpath[0] == '/') {
        return (int32_t)bc_copy_cstr("/", out_buf, out_cap);
    }

    char *slash = strrchr(cpath, '/');
    if (!slash) return -1;

    char parent[2048];
    const char *leaf = slash + 1;
    if (slash == cpath) {
        parent[0] = '/';
        parent[1] = '\0';
    } else {
        size_t plen = (size_t)(slash - cpath);
        if (plen >= sizeof(parent)) return -1;
        memcpy(parent, cpath, plen);
        parent[plen] = '\0';
    }

    char resolved_parent[PATH_MAX];
    if (!realpath(parent, resolved_parent)) return -1;

    char combined[PATH_MAX + 512];
    if (strcmp(resolved_parent, "/") == 0) {
        snprintf(combined, sizeof(combined), "/%s", leaf);
    } else {
        snprintf(combined, sizeof(combined), "%s/%s", resolved_parent, leaf);
    }
    return (int32_t)bc_copy_cstr(combined, out_buf, out_cap);
}

int32_t bc_remove_trash_entry(
    const uint8_t *path_ptr,
    size_t path_len,
    uint8_t *err_buf,
    size_t err_cap,
    uint64_t *out_err_len
) {
    if (out_err_len) *out_err_len = 0;
    char cpath[2048];
    if (bc_to_cpath(path_ptr, path_len, cpath, sizeof(cpath)) != 0) {
        size_t n = bc_copy_cstr("Invalid path", err_buf, err_cap);
        if (out_err_len) *out_err_len = n;
        return -1;
    }

    @autoreleasepool {
        NSString *trashDir = [NSHomeDirectory() stringByAppendingPathComponent:@".Trash"];
        const char *trash_c = [trashDir UTF8String];
        char real_trash[PATH_MAX];
        if (!trash_c || !realpath(trash_c, real_trash)) {
            size_t n = bc_copy_cstr("Could not locate ~/.Trash", err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }

        // Resolve parent directory of target and verify it lives strictly inside ~/.Trash
        size_t len = strlen(cpath);
        while (len > 1 && cpath[len - 1] == '/') cpath[--len] = '\0';
        char *slash = strrchr(cpath, '/');
        if (!slash || slash == cpath) {
            size_t n = bc_copy_cstr("Item is not inside ~/.Trash", err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }
        const char *leaf = slash + 1;
        if (leaf[0] == '\0' || strcmp(leaf, ".") == 0 || strcmp(leaf, "..") == 0 || strcmp(leaf, ".DS_Store") == 0) {
            size_t n = bc_copy_cstr("Protected Trash entry cannot be removed", err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }

        char parent[2048];
        size_t plen = (size_t)(slash - cpath);
        if (plen >= sizeof(parent)) return -1;
        memcpy(parent, cpath, plen);
        parent[plen] = '\0';

        char real_parent[PATH_MAX];
        if (!realpath(parent, real_parent)) {
            size_t n = bc_copy_cstr("Item parent directory no longer exists", err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }

        size_t tlen = strlen(real_trash);
        int inside_trash = (strcmp(real_parent, real_trash) == 0)
            || (strncmp(real_parent, real_trash, tlen) == 0 && real_parent[tlen] == '/');
        if (!inside_trash) {
            size_t n = bc_copy_cstr("Target is outside ~/.Trash", err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }

        char safe_target[PATH_MAX + 512];
        snprintf(safe_target, sizeof(safe_target), "%s/%s", real_parent, leaf);
        NSString *nsTarget = [NSString stringWithUTF8String:safe_target];
        NSFileManager *fm = [[NSFileManager alloc] init];
        NSError *rmErr = nil;
        if (![fm removeItemAtPath:nsTarget error:&rmErr]) {
            const char *msg = rmErr ? [[rmErr localizedDescription] UTF8String] : "Could not delete item from Trash";
            size_t n = bc_copy_cstr(msg, err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }
        return 0;
    }
}

int32_t bc_empty_user_trash(uint8_t *err_buf, size_t err_cap, uint64_t *out_err_len) {
    if (out_err_len) *out_err_len = 0;
    @autoreleasepool {
        NSString *trashPath = [NSHomeDirectory() stringByAppendingPathComponent:@".Trash"];
        NSFileManager *fm = [[NSFileManager alloc] init];
        NSError *listErr = nil;
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:trashPath error:&listErr];
        if (!items) {
            const char *msg = listErr ? [[listErr localizedDescription] UTF8String] : "Could not read ~/.Trash";
            size_t n = bc_copy_cstr(msg, err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }
        int32_t removed = 0;
        int32_t failed = 0;
        for (NSString *name in items) {
            if ([name isEqualToString:@".DS_Store"]) continue;
            NSString *full = [trashPath stringByAppendingPathComponent:name];
            NSError *rmErr = nil;
            if ([fm removeItemAtPath:full error:&rmErr]) {
                removed++;
            } else {
                failed++;
            }
        }
        if (failed > 0) {
            char msg[192];
            if (removed == 0) {
                snprintf(
                    msg,
                    sizeof(msg),
                    "Could not empty %d locked or in-use %s. Close apps using those files and try again.",
                    failed,
                    failed == 1 ? "item" : "items"
                );
                size_t n = bc_copy_cstr(msg, err_buf, err_cap);
                if (out_err_len) *out_err_len = n;
                return -2;
            }
            snprintf(
                msg,
                sizeof(msg),
                "Emptied %d %s; skipped %d locked or in-use %s.",
                removed,
                removed == 1 ? "item" : "items",
                failed,
                failed == 1 ? "item" : "items"
            );
            size_t n = bc_copy_cstr(msg, err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
        }
        return removed;
    }
}

int32_t bc_check_full_disk_access(void) {
    @autoreleasepool {
        NSString *home = NSHomeDirectory();
        NSArray<NSString *> *probes = @[
            [home stringByAppendingPathComponent:@"Library/Safari"],
            [home stringByAppendingPathComponent:@"Library/Mail"],
            @"/Library/Application Support/com.apple.TCC"
        ];
        for (NSString *p in probes) {
            DIR *d = opendir([p UTF8String]);
            if (d != NULL) {
                closedir(d);
                return 1;
            }
            if (errno == EPERM || errno == EACCES) {
                return 0;
            }
        }
        return 0;
    }
}

int32_t bc_open_privacy_pane(uint32_t pane_id) {
    @autoreleasepool {
        NSString *urlStr = @"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles";
        switch (pane_id) {
            case 0:
                urlStr = @"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles";
                break;
            case 1:
                urlStr = @"x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders";
                break;
            case 2:
                urlStr = @"x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles";
                break;
            case 3:
                urlStr = @"x-apple.systempreferences:com.apple.LoginItems-Settings.extension";
                break;
            default:
                return -1;
        }
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url) return -1;
        BOOL ok = [[NSWorkspace sharedWorkspace] openURL:url];
        return ok ? 0 : -1;
    }
}

int32_t bc_get_app_bundle_path(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
        if (!bundlePath || ![bundlePath hasSuffix:@".app"]) {
            return 0;
        }
        return (int32_t)bc_copy_cstr([bundlePath UTF8String], out_buf, out_cap);
    }
}

// Returns: 0 = Off (not registered), 1 = Enabled, 2 = Requires Approval, 3 = Unavailable (not inside .app bundle)
int32_t bc_get_login_item_status(void) {
    @autoreleasepool {
        NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
        if (!bundlePath || ![bundlePath hasSuffix:@".app"]) {
            return 3;
        }
        if (@available(macOS 13.0, *)) {
            SMAppServiceStatus st = [[SMAppService mainAppService] status];
            switch (st) {
                case SMAppServiceStatusEnabled:
                    return 1;
                case SMAppServiceStatusRequiresApproval:
                    return 2;
                case SMAppServiceStatusNotRegistered:
                case SMAppServiceStatusNotFound:
                default:
                    return 0;
            }
        }
        return 3;
    }
}

int32_t bc_set_login_item(
    int32_t enable,
    uint8_t *err_buf,
    size_t err_cap,
    uint64_t *out_err_len
) {
    if (out_err_len) *out_err_len = 0;
    @autoreleasepool {
        NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
        if (!bundlePath || ![bundlePath hasSuffix:@".app"]) {
            size_t n = bc_copy_cstr("Install Blood Clean in /Applications to enable Launch at Login.", err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -2;
        }
        if (@available(macOS 13.0, *)) {
            SMAppService *svc = [SMAppService mainAppService];
            NSError *err = nil;
            BOOL ok = enable
                ? [svc registerAndReturnError:&err]
                : [svc unregisterAndReturnError:&err];
            if (!ok) {
                const char *msg = err ? [[err localizedDescription] UTF8String] : "Could not update Launch at Login setting.";
                size_t n = bc_copy_cstr(msg, err_buf, err_cap);
                if (out_err_len) *out_err_len = n;
                return -1;
            }
            return bc_get_login_item_status();
        }
        size_t n = bc_copy_cstr("Launch at Login requires macOS 13 or newer.", err_buf, err_cap);
        if (out_err_len) *out_err_len = n;
        return -1;
    }
}

int32_t bc_relaunch_app(
    uint8_t *err_buf,
    size_t err_cap,
    uint64_t *out_err_len
) {
    if (out_err_len) *out_err_len = 0;
    @autoreleasepool {
        NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
        if (!bundlePath || ![bundlePath hasSuffix:@".app"]) {
            size_t n = bc_copy_cstr("Relaunch requires running Blood Clean.app from /Applications.", err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
        task.arguments = @[@"-n", bundlePath];
        NSError *err = nil;
        if (![task launchAndReturnError:&err]) {
            const char *msg = err ? [[err localizedDescription] UTF8String] : "Could not launch a fresh Blood Clean instance.";
            size_t n = bc_copy_cstr(msg, err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }
        [task waitUntilExit];
        if (task.terminationStatus != 0) {
            size_t n = bc_copy_cstr("macOS LaunchServices could not reopen Blood Clean.app.", err_buf, err_cap);
            if (out_err_len) *out_err_len = n;
            return -1;
        }
        return 0;
    }
}

void bc_activate_app(void) {
    @autoreleasepool {
        if (@available(macOS 14.0, *)) {
            [[NSApplication sharedApplication] activate];
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [[NSApplication sharedApplication] activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
        }
    }
}

static BOOL bc_is_dev_bundle_or_unbundled(void) {
    NSBundle *mb = [NSBundle mainBundle];
    NSString *bp = [mb bundlePath];
    if (!bp || ![bp hasSuffix:@".app"]) {
        return YES;
    }
    NSString *bid = [mb bundleIdentifier];
    if (bid && [bid hasSuffix:@".dev"]) {
        return YES;
    }
    return NO;
}

int32_t bc_is_dev_instance(void) {
    @autoreleasepool {
        return bc_is_dev_bundle_or_unbundled() ? 1 : 0;
    }
}

static NSUserDefaults *bc_active_defaults(void) {
    NSString *bp = [[NSBundle mainBundle] bundlePath];
    if (!bp || ![bp hasSuffix:@".app"]) {
        // Keep unbundled `blood run` preferences isolated from installed /Applications/Blood Clean.app.
        NSUserDefaults *devDefs = [[NSUserDefaults alloc] initWithSuiteName:@"dev.bloodclean.app.dev"];
        if (devDefs) return devDefs;
    }
    return [NSUserDefaults standardUserDefaults];
}

// Persistent preferences backed by standard macOS NSUserDefaults (isolated in Dev mode).
static NSArray<NSString *> *bc_pref_keys(void) {
    return @[
        @"bc_theme_style",
        @"bc_dark_mode",
        @"bc_dry_run_default",
        @"bc_show_menu_bar",
        @"bc_show_menu_bar_stats",
        @"bc_keep_running_on_close",
        @"bc_auto_scan_on_launch",
        @"bc_large_file_min_mb",
        @"bc_exclusions",
    ];
}

int32_t bc_load_prefs(uint8_t *out_buf, size_t out_cap) {
    if (!out_buf || out_cap == 0) return 0;
    @autoreleasepool {
        NSUserDefaults *defs = bc_active_defaults();
        NSMutableString *acc = [NSMutableString string];
        for (NSString *key in bc_pref_keys()) {
            id val = [defs objectForKey:key];
            if (!val) continue;
            NSString *strVal = [val isKindOfClass:[NSString class]]
                ? (NSString *)val
                : [val description];
            if (strVal) {
                [acc appendFormat:@"%@=%@\n", key, strVal];
            }
        }
        return (int32_t)bc_copy_cstr([acc UTF8String], out_buf, out_cap);
    }
}

int32_t bc_save_prefs(const uint8_t *data_ptr, size_t data_len) {
    if (!data_ptr || data_len == 0 || bc_has_nul(data_ptr, data_len)) return -1;
    @autoreleasepool {
        NSString *raw = bc_nsstring(data_ptr, data_len);
        if (!raw || [raw length] == 0) return -1;
        NSUserDefaults *defs = bc_active_defaults();
        NSSet<NSString *> *allowed = [NSSet setWithArray:bc_pref_keys()];
        NSArray<NSString *> *lines = [raw componentsSeparatedByString:@"\n"];
        for (NSString *line in lines) {
            NSRange eq = [line rangeOfString:@"="];
            if (eq.location == NSNotFound || eq.location == 0) continue;
            NSString *k = [line substringToIndex:eq.location];
            NSString *v = [line substringFromIndex:eq.location + 1];
            if ([allowed containsObject:k]) {
                [defs setObject:v forKey:k];
            }
        }
        [defs synchronize];
        return 0;
    }
}

int32_t bc_reset_prefs(void) {
    @autoreleasepool {
        NSUserDefaults *defs = bc_active_defaults();
        for (NSString *key in bc_pref_keys()) {
            [defs removeObjectForKey:key];
        }
        [defs synchronize];
        return 0;
    }
}

// Native macOS Menu Bar Status Item (NSStatusItem) without touching NSApp.delegate.
static _Atomic int32_t g_bc_menubar_action = 0;

@interface BcMenuBarController : NSObject
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenuItem *modeItem;
@property (nonatomic, strong) NSMenuItem *diskItem;
@property (nonatomic, strong) NSMenuItem *perfItem;
@property (nonatomic, assign) BOOL showStats;
@end

@implementation BcMenuBarController
- (void)onOpen:(id)sender {
    (void)sender;
    atomic_store_explicit(&g_bc_menubar_action, 1, memory_order_release);
    bc_activate_app();
}
- (void)onSmartCare:(id)sender {
    (void)sender;
    atomic_store_explicit(&g_bc_menubar_action, 2, memory_order_release);
    bc_activate_app();
}
- (void)onSettings:(id)sender {
    (void)sender;
    atomic_store_explicit(&g_bc_menubar_action, 3, memory_order_release);
    bc_activate_app();
}
- (void)onRestart:(id)sender {
    (void)sender;
    atomic_store_explicit(&g_bc_menubar_action, 4, memory_order_release);
}
- (void)onQuit:(id)sender {
    (void)sender;
    atomic_store_explicit(&g_bc_menubar_action, 5, memory_order_release);
}
@end

static BcMenuBarController *g_bc_menubar_ctrl = nil;

int32_t bc_menubar_set_enabled(int32_t enabled, int32_t show_stats) {
    @autoreleasepool {
        if (!enabled) {
            if (g_bc_menubar_ctrl && g_bc_menubar_ctrl.statusItem) {
                [[NSStatusBar systemStatusBar] removeStatusItem:g_bc_menubar_ctrl.statusItem];
                g_bc_menubar_ctrl.statusItem = nil;
            }
            return 0;
        }
        if (!g_bc_menubar_ctrl) {
            g_bc_menubar_ctrl = [[BcMenuBarController alloc] init];
        }
        g_bc_menubar_ctrl.showStats = (show_stats != 0);
        if (!g_bc_menubar_ctrl.statusItem) {
            NSStatusItem *item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
            if (!item) return -1;
            BOOL isDev = bc_is_dev_bundle_or_unbundled();
            NSString *appLabel = isDev ? @"Blood Clean (Dev)" : @"Blood Clean";
            NSStatusBarButton *btn = item.button;
            if (btn) {
                NSImage *sym = [NSImage imageWithSystemSymbolName:@"drop.fill" accessibilityDescription:appLabel];
                if (sym) {
                    [sym setTemplate:YES];
                    btn.image = sym;
                    btn.imagePosition = NSImageLeft;
                }
                btn.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightMedium];
                btn.toolTip = appLabel;
            }

            NSMenu *menu = [[NSMenu alloc] initWithTitle:appLabel];
            menu.autoenablesItems = NO;

            NSMenuItem *modeItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@ · Dry Run", appLabel] action:nil keyEquivalent:@""];
            modeItem.enabled = NO;
            [menu addItem:modeItem];

            NSMenuItem *diskItem = [[NSMenuItem alloc] initWithTitle:@"Macintosh HD: checking…" action:nil keyEquivalent:@""];
            diskItem.enabled = NO;
            [menu addItem:diskItem];

            NSMenuItem *perfItem = [[NSMenuItem alloc] initWithTitle:@"Memory & CPU: checking…" action:nil keyEquivalent:@""];
            perfItem.enabled = NO;
            [menu addItem:perfItem];

            [menu addItem:[NSMenuItem separatorItem]];

            NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Open %@", appLabel] action:@selector(onOpen:) keyEquivalent:@""];
            openItem.target = g_bc_menubar_ctrl;
            [menu addItem:openItem];

            NSMenuItem *scanItem = [[NSMenuItem alloc] initWithTitle:@"Run Smart Care Scan" action:@selector(onSmartCare:) keyEquivalent:@""];
            scanItem.target = g_bc_menubar_ctrl;
            [menu addItem:scanItem];

            NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(onSettings:) keyEquivalent:@""];
            settingsItem.target = g_bc_menubar_ctrl;
            [menu addItem:settingsItem];

            [menu addItem:[NSMenuItem separatorItem]];

            NSMenuItem *restartItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Restart %@", appLabel] action:@selector(onRestart:) keyEquivalent:@""];
            restartItem.target = g_bc_menubar_ctrl;
            [menu addItem:restartItem];

            NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Quit %@", appLabel] action:@selector(onQuit:) keyEquivalent:@""];
            quitItem.target = g_bc_menubar_ctrl;
            [menu addItem:quitItem];

            item.menu = menu;
            g_bc_menubar_ctrl.statusItem = item;
            g_bc_menubar_ctrl.modeItem = modeItem;
            g_bc_menubar_ctrl.diskItem = diskItem;
            g_bc_menubar_ctrl.perfItem = perfItem;
        }
        if (!g_bc_menubar_ctrl.showStats && g_bc_menubar_ctrl.statusItem.button) {
            g_bc_menubar_ctrl.statusItem.button.title = @"";
        }
        return 0;
    }
}

int32_t bc_menubar_update(
    const uint8_t *title_ptr,
    size_t title_len,
    const uint8_t *disk_ptr,
    size_t disk_len,
    const uint8_t *perf_ptr,
    size_t perf_len,
    int32_t dry_run
) {
    @autoreleasepool {
        if (!g_bc_menubar_ctrl || !g_bc_menubar_ctrl.statusItem) return 0;
        NSStatusBarButton *btn = g_bc_menubar_ctrl.statusItem.button;
        if (btn) {
            if (g_bc_menubar_ctrl.showStats && title_ptr && title_len > 0) {
                NSString *t = bc_nsstring(title_ptr, title_len);
                btn.title = t ? [@" " stringByAppendingString:t] : @"";
            } else {
                btn.title = @"";
            }
        }
        if (g_bc_menubar_ctrl.modeItem) {
            NSString *appLabel = bc_is_dev_bundle_or_unbundled() ? @"Blood Clean (Dev)" : @"Blood Clean";
            g_bc_menubar_ctrl.modeItem.title = dry_run
                ? [NSString stringWithFormat:@"%@ · Dry Run Mode", appLabel]
                : [NSString stringWithFormat:@"%@ · Live Safe Trash", appLabel];
        }
        if (g_bc_menubar_ctrl.diskItem && disk_ptr && disk_len > 0) {
            NSString *d = bc_nsstring(disk_ptr, disk_len);
            if (d) g_bc_menubar_ctrl.diskItem.title = d;
        }
        if (g_bc_menubar_ctrl.perfItem && perf_ptr && perf_len > 0) {
            NSString *pf = bc_nsstring(perf_ptr, perf_len);
            if (pf) g_bc_menubar_ctrl.perfItem.title = pf;
        }
        return 0;
    }
}

int32_t bc_menubar_poll_action(void) {
    return atomic_exchange_explicit(&g_bc_menubar_action, 0, memory_order_acq_rel);
}

// ============================================================================
// Floating Full Disk Access Drag-and-Drop Assistant (NSPanel + NSDraggingSource)
// ============================================================================

@interface BcDraggableAppIconView : NSView <NSDraggingSource>
@property (nonatomic, copy) NSString *bundlePath;
@property (nonatomic, strong) NSImage *iconImage;
@property (nonatomic, strong) NSEvent *mouseDownEvent;
@property (nonatomic, assign) NSPoint dragStartPoint;
@property (nonatomic, assign) BOOL didStartDrag;
@property (nonatomic, assign) BOOL cursorPushed;
@property (nonatomic, assign) BOOL isDraggable;
@end

@implementation BcDraggableAppIconView

- (instancetype)initWithFrame:(NSRect)frameRect bundlePath:(NSString *)bundlePath icon:(NSImage *)icon {
    self = [super initWithFrame:frameRect];
    if (self) {
        _bundlePath = [bundlePath copy];
        _iconImage = icon;
        _isDraggable = (bundlePath != nil && [bundlePath hasSuffix:@".app"]);
        self.wantsLayer = YES;
        self.layer.cornerRadius = 14.0;
        self.layer.borderWidth = 1.0;
        [self updateLayerColors];
    }
    return self;
}

- (void)updateLayerColors {
    if (!self.layer) return;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor = [[NSColor controlBackgroundColor] colorWithAlphaComponent:0.65].CGColor;
        self.layer.borderColor = [NSColor separatorColor].CGColor;
    }];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self updateLayerColors];
    [self setNeedsDisplay:YES];
}

- (void)resetCursorRects {
    [super resetCursorRects];
    if (self.isDraggable) {
        [self addCursorRect:self.bounds cursor:[NSCursor openHandCursor]];
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    (void)dirtyRect;

    NSRect b = self.bounds;
    // Draw dashed inner hint ring when draggable so the affordance is unmistakable
    if (self.isDraggable) {
        NSRect inset = NSInsetRect(b, 6.0, 6.0);
        NSBezierPath *dash = [NSBezierPath bezierPathWithRoundedRect:inset xRadius:10.0 yRadius:10.0];
        CGFloat pattern[2] = { 5.0, 4.0 };
        [dash setLineDash:pattern count:2 phase:0.0];
        [dash setLineWidth:1.0];
        [[[NSColor secondaryLabelColor] colorWithAlphaComponent:0.35] setStroke];
        [dash stroke];
    }

    if (self.iconImage) {
        CGFloat sz = 56.0;
        NSRect iconRect = NSMakeRect((b.size.width - sz) * 0.5, b.size.height - sz - 14.0, sz, sz);
        [self.iconImage drawInRect:iconRect
                          fromRect:NSZeroRect
                         operation:NSCompositingOperationSourceOver
                          fraction:self.isDraggable ? 1.0 : 0.55];
    }

    NSString *title = self.isDraggable ? @"Drag Blood Clean.app" : @"Install Blood Clean.app first";
    NSString *sub = self.isDraggable
        ? @"Drop into System Settings, or click + and select Blood Clean"
        : @"Install Blood Clean.app in /Applications to enable dragging";

    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;

    NSDictionary *titleAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: [NSColor labelColor],
        NSParagraphStyleAttributeName: para,
    };
    NSDictionary *subAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
        NSParagraphStyleAttributeName: para,
    };

    [title drawInRect:NSMakeRect(12.0, 25.0, b.size.width - 24.0, 17.0) withAttributes:titleAttrs];
    [sub drawInRect:NSMakeRect(12.0, 9.0, b.size.width - 24.0, 14.0) withAttributes:subAttrs];
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    self.mouseDownEvent = event;
    self.dragStartPoint = [self convertPoint:event.locationInWindow fromView:nil];
    self.didStartDrag = NO;
    if (self.isDraggable && !self.cursorPushed) {
        [[NSCursor closedHandCursor] push];
        self.cursorPushed = YES;
    }
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (self.cursorPushed) {
        [NSCursor pop];
        self.cursorPushed = NO;
    }
    self.mouseDownEvent = nil;
    self.didStartDrag = NO;
}

- (void)mouseDragged:(NSEvent *)event {
    if (!self.isDraggable || self.didStartDrag || !self.bundlePath) return;
    NSPoint cur = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat dx = cur.x - self.dragStartPoint.x;
    CGFloat dy = cur.y - self.dragStartPoint.y;
    if ((dx * dx + dy * dy) < 9.0) return;

    self.didStartDrag = YES;
    if (self.cursorPushed) {
        [NSCursor pop];
        self.cursorPushed = NO;
    }

    NSURL *bundleURL = [NSURL fileURLWithPath:self.bundlePath isDirectory:YES];
    if (!bundleURL) return;

    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:bundleURL];
    NSImage *dragImg = self.iconImage ? [self.iconImage copy] : [[NSWorkspace sharedWorkspace] iconForFile:self.bundlePath];
    dragImg.size = NSMakeSize(64.0, 64.0);
    NSRect dragFrame = NSMakeRect(cur.x - 32.0, cur.y - 32.0, 64.0, 64.0);
    [item setDraggingFrame:dragFrame contents:dragImg];

    NSEvent *startEvent = self.mouseDownEvent ? self.mouseDownEvent : event;
    self.mouseDownEvent = nil;
    [self beginDraggingSessionWithItems:@[item] event:startEvent source:self];
}

- (NSDragOperation)draggingSession:(NSDraggingSession *)session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    (void)session;
    if (context == NSDraggingContextOutsideApplication) {
        return NSDragOperationCopy | NSDragOperationLink | NSDragOperationGeneric;
    }
    return NSDragOperationNone;
}

@end

@interface BcPermCardView : NSView
@end

@implementation BcPermCardView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 10.0;
        self.layer.borderWidth = 1.0;
        [self updateCardColors];
    }
    return self;
}

- (void)updateCardColors {
    if (!self.layer) return;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor = [[NSColor controlBackgroundColor] colorWithAlphaComponent:0.55].CGColor;
        self.layer.borderColor = [NSColor separatorColor].CGColor;
    }];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self updateCardColors];
}

@end

@interface BcFdaAssistantController : NSObject <NSWindowDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSTextField *summaryLabel;
@property (nonatomic, strong) NSImageView *fdaIconView;
@property (nonatomic, strong) NSTextField *fdaSubLabel;
@property (nonatomic, strong) NSImageView *filesIconView;
@property (nonatomic, strong) NSTextField *filesSubLabel;
@property (nonatomic, strong) NSImageView *appsIconView;
@property (nonatomic, strong) NSTextField *appsSubLabel;
@property (nonatomic, strong) NSImageView *loginIconView;
@property (nonatomic, strong) NSTextField *loginSubLabel;
@property (nonatomic, strong) NSButton *relaunchButton;
@property (nonatomic, strong) NSButton *revealButton;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, copy) NSString *bundlePath;
@end

static _Atomic int32_t g_bc_fda_guide_open = 0;

@implementation BcFdaAssistantController

- (NSImage *)symbolImageNamed:(NSString *)name tint:(NSColor *)tint {
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:name];
    if (!img) return nil;
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:16.0 weight:NSFontWeightMedium];
    NSImageSymbolConfiguration *col = [NSImageSymbolConfiguration configurationWithHierarchicalColor:tint];
    img = [img imageWithSymbolConfiguration:[cfg configurationByApplyingConfiguration:col]];
    return img;
}

- (void)showWithDarkMode:(BOOL)darkMode {
    NSString *bp = [[NSBundle mainBundle] bundlePath];
    self.bundlePath = (bp && [bp hasSuffix:@".app"]) ? bp : @"";

    if (!self.panel) {
        [self buildPanel];
    }

    NSAppearanceName appName = darkMode ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
    self.panel.appearance = [NSAppearance appearanceNamed:appName];
    [self refreshStatus];

    // Position neatly on the right side of the active screen beside System Settings
    NSScreen *screen = [NSScreen mainScreen];
    if (screen) {
        NSRect vf = screen.visibleFrame;
        NSSize ps = self.panel.frame.size;
        CGFloat x = vf.origin.x + vf.size.width - ps.width - 40.0;
        CGFloat y = vf.origin.y + (vf.size.height - ps.height) * 0.54;
        if (x < vf.origin.x + 20.0) x = vf.origin.x + 20.0;
        [self.panel setFrameOrigin:NSMakePoint(x, y)];
    }

    atomic_store_explicit(&g_bc_fda_guide_open, 1, memory_order_release);
    [self.panel orderFrontRegardless];
    __weak NSPanel *weakPanel = self.panel;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(280 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [weakPanel orderFrontRegardless];
    });

    if (!self.pollTimer) {
        __weak BcFdaAssistantController *weakSelf = self;
        self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.2
                                                         repeats:YES
                                                           block:^(NSTimer *timer) {
            BcFdaAssistantController *strongSelf = weakSelf;
            if (!strongSelf) {
                [timer invalidate];
                return;
            }
            [strongSelf refreshStatus];
        }];
    }
}

- (void)addPermissionRowTo:(NSView *)card
                         y:(CGFloat)y
                     title:(NSString *)title
                   paneTag:(NSInteger)paneTag
               outIconView:(NSImageView * __strong *)outIcon
               outSubLabel:(NSTextField * __strong *)outSub {
    CGFloat cw = card.bounds.size.width;
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0.0, y, cw, 52.0)];

    NSImageView *iv = [[NSImageView alloc] initWithFrame:NSMakeRect(12.0, 15.0, 22.0, 22.0)];
    iv.imageScaling = NSImageScaleProportionallyUpOrDown;
    [row addSubview:iv];

    NSTextField *ttl = [NSTextField labelWithString:title];
    ttl.frame = NSMakeRect(42.0, 27.0, 232.0, 17.0);
    ttl.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    ttl.textColor = [NSColor labelColor];
    ttl.lineBreakMode = NSLineBreakByTruncatingTail;
    [row addSubview:ttl];

    NSTextField *sub = [NSTextField labelWithString:@"Checking…"];
    sub.frame = NSMakeRect(42.0, 9.0, 232.0, 15.0);
    sub.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
    sub.textColor = [NSColor secondaryLabelColor];
    sub.lineBreakMode = NSLineBreakByTruncatingTail;
    [row addSubview:sub];

    NSButton *btn = [NSButton buttonWithTitle:@"Open"
                                       target:self
                                       action:@selector(onOpenPane:)];
    btn.tag = paneTag;
    btn.bezelStyle = NSBezelStyleRounded;
    btn.controlSize = NSControlSizeSmall;
    btn.frame = NSMakeRect(cw - 76.0, 14.0, 64.0, 24.0);
    [row addSubview:btn];

    [card addSubview:row];
    if (outIcon) *outIcon = iv;
    if (outSub) *outSub = sub;
}

- (void)buildPanel {
    CGFloat w = 396.0;
    CGFloat h = 478.0;
    NSRect frame = NSMakeRect(0.0, 0.0, w, h);
    NSWindowStyleMask mask = NSWindowStyleMaskTitled
        | NSWindowStyleMaskClosable
        | NSWindowStyleMaskNonactivatingPanel;

    NSPanel *p = [[NSPanel alloc] initWithContentRect:frame
                                            styleMask:mask
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
    p.title = @"macOS Permissions Guide";
    p.floatingPanel = YES;
    p.level = NSFloatingWindowLevel;
    p.hidesOnDeactivate = NO;
    p.releasedWhenClosed = NO;
    p.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace
        | NSWindowCollectionBehaviorFullScreenAuxiliary;
    p.delegate = self;

    NSView *root = p.contentView;

    // 1. Draggable App Icon Well
    NSImage *icon = nil;
    if (self.bundlePath.length > 0) {
        icon = [[NSWorkspace sharedWorkspace] iconForFile:self.bundlePath];
    }
    if (!icon) {
        icon = [[NSApplication sharedApplication] applicationIconImage];
    }
    BcDraggableAppIconView *dragView = [[BcDraggableAppIconView alloc]
        initWithFrame:NSMakeRect(16.0, h - 132.0, w - 32.0, 116.0)
           bundlePath:self.bundlePath
                 icon:icon];
    [root addSubview:dragView];

    // 2. Checklist Header + Auto-checked Summary
    NSTextField *hdrLbl = [NSTextField labelWithString:@"macOS Permissions"];
    hdrLbl.frame = NSMakeRect(18.0, h - 160.0, 190.0, 18.0);
    hdrLbl.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
    hdrLbl.textColor = [NSColor secondaryLabelColor];
    [root addSubview:hdrLbl];

    NSTextField *sumLbl = [NSTextField labelWithString:@"Checking…"];
    sumLbl.frame = NSMakeRect(w - 188.0, h - 160.0, 170.0, 18.0);
    sumLbl.alignment = NSTextAlignmentRight;
    sumLbl.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightSemibold];
    sumLbl.textColor = [NSColor secondaryLabelColor];
    [root addSubview:sumLbl];
    self.summaryLabel = sumLbl;

    // 3. Grouped 4-Permission Live Checklist Card (4 rows x 52pt = 208pt)
    CGFloat cardH = 208.0;
    CGFloat cardY = h - 166.0 - cardH;
    BcPermCardView *card = [[BcPermCardView alloc] initWithFrame:NSMakeRect(16.0, cardY, w - 32.0, cardH)];

    NSImageView *fdaIv = nil, *filesIv = nil, *appsIv = nil, *loginIv = nil;
    NSTextField *fdaSub = nil, *filesSub = nil, *appsSub = nil, *loginSub = nil;

    [self addPermissionRowTo:card y:156.0 title:@"Full Disk Access" paneTag:0 outIconView:&fdaIv outSubLabel:&fdaSub];
    [self addPermissionRowTo:card y:104.0 title:@"Files & Folders" paneTag:1 outIconView:&filesIv outSubLabel:&filesSub];
    [self addPermissionRowTo:card y:52.0 title:@"App Management" paneTag:2 outIconView:&appsIv outSubLabel:&appsSub];
    [self addPermissionRowTo:card y:0.0 title:@"Login Items" paneTag:3 outIconView:&loginIv outSubLabel:&loginSub];

    for (int i = 1; i <= 3; ++i) {
        NSBox *rowSep = [[NSBox alloc] initWithFrame:NSMakeRect(12.0, (CGFloat)i * 52.0, card.bounds.size.width - 24.0, 1.0)];
        rowSep.boxType = NSBoxSeparator;
        [card addSubview:rowSep];
    }

    self.fdaIconView = fdaIv;
    self.fdaSubLabel = fdaSub;
    self.filesIconView = filesIv;
    self.filesSubLabel = filesSub;
    self.appsIconView = appsIv;
    self.appsSubLabel = appsSub;
    self.loginIconView = loginIv;
    self.loginSubLabel = loginSub;

    [root addSubview:card];

    // 4. Concise relaunch reminder (2 lines, guaranteed room)
    NSTextField *noteLbl = [NSTextField wrappingLabelWithString:
        @"If macOS prompts to choose folders, pick Bypass System Protections for Full Disk Access, then relaunch."];
    noteLbl.frame = NSMakeRect(18.0, 56.0, w - 36.0, 36.0);
    noteLbl.alignment = NSTextAlignmentCenter;
    noteLbl.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
    noteLbl.textColor = [NSColor secondaryLabelColor];
    [root addSubview:noteLbl];

    // 5. Bottom Action Bar
    NSButton *revealBtn = [NSButton buttonWithTitle:@"Reveal in Finder"
                                             target:self
                                             action:@selector(onRevealInFinder:)];
    revealBtn.frame = NSMakeRect(16.0, 16.0, 138.0, 28.0);
    revealBtn.bezelStyle = NSBezelStyleRounded;
    revealBtn.enabled = (self.bundlePath.length > 0);
    [root addSubview:revealBtn];
    self.revealButton = revealBtn;

    NSButton *relaunchBtn = [NSButton buttonWithTitle:@"Relaunch Blood Clean"
                                               target:self
                                               action:@selector(onRelaunch:)];
    relaunchBtn.frame = NSMakeRect(162.0, 16.0, w - 178.0, 28.0);
    relaunchBtn.bezelStyle = NSBezelStyleRounded;
    relaunchBtn.keyEquivalent = @"\r";
    relaunchBtn.enabled = (self.bundlePath.length > 0);
    [root addSubview:relaunchBtn];
    self.relaunchButton = relaunchBtn;

    self.panel = p;
}

- (void)refreshStatus {
    BOOL hasFda = (bc_check_full_disk_access() != 0);
    int32_t loginSt = bc_get_login_item_status();
    int verifiedActive = 0;

    // 1. Full Disk Access (silent live probe)
    if (hasFda) {
        verifiedActive++;
        self.fdaIconView.image = [self symbolImageNamed:@"checkmark.circle.fill" tint:[NSColor systemGreenColor]];
        self.fdaSubLabel.stringValue = @"Active — full disk scan unlocked";
        self.fdaSubLabel.textColor = [NSColor systemGreenColor];
    } else {
        self.fdaIconView.image = [self symbolImageNamed:@"exclamationmark.circle.fill" tint:[NSColor systemOrangeColor]];
        self.fdaSubLabel.stringValue = @"Not granted — click Open & drag icon";
        self.fdaSubLabel.textColor = [NSColor systemOrangeColor];
    }

    // 2. Files & Folders (covered automatically when Full Disk Access is active)
    if (hasFda) {
        verifiedActive++;
        self.filesIconView.image = [self symbolImageNamed:@"checkmark.circle.fill" tint:[NSColor systemGreenColor]];
        self.filesSubLabel.stringValue = @"Active via Full Disk Access";
        self.filesSubLabel.textColor = [NSColor systemGreenColor];
    } else {
        self.filesIconView.image = [self symbolImageNamed:@"circle.dashed" tint:[NSColor secondaryLabelColor]];
        self.filesSubLabel.stringValue = @"Included once Full Disk Access is active";
        self.filesSubLabel.textColor = [NSColor secondaryLabelColor];
    }

    // 3. App Management (no public macOS query API; verified by macOS on uninstall)
    self.appsIconView.image = [self symbolImageNamed:@"gearshape.circle" tint:[NSColor secondaryLabelColor]];
    self.appsSubLabel.stringValue = @"Checked on uninstall (macOS hides status)";
    self.appsSubLabel.textColor = [NSColor secondaryLabelColor];

    // 4. Login Items (live SMAppService status)
    if (loginSt == 1) {
        verifiedActive++;
        self.loginIconView.image = [self symbolImageNamed:@"checkmark.circle.fill" tint:[NSColor systemGreenColor]];
        self.loginSubLabel.stringValue = @"Enabled — starts with macOS";
        self.loginSubLabel.textColor = [NSColor systemGreenColor];
    } else if (loginSt == 2) {
        self.loginIconView.image = [self symbolImageNamed:@"exclamationmark.circle.fill" tint:[NSColor systemOrangeColor]];
        self.loginSubLabel.stringValue = @"Needs approval in Login Items";
        self.loginSubLabel.textColor = [NSColor systemOrangeColor];
    } else if (loginSt == 3) {
        self.loginIconView.image = [self symbolImageNamed:@"exclamationmark.circle.fill" tint:[NSColor systemOrangeColor]];
        self.loginSubLabel.stringValue = @"Install in /Applications first";
        self.loginSubLabel.textColor = [NSColor systemOrangeColor];
    } else {
        self.loginIconView.image = [self symbolImageNamed:@"circle.dashed" tint:[NSColor secondaryLabelColor]];
        self.loginSubLabel.stringValue = @"Optional — off";
        self.loginSubLabel.textColor = [NSColor secondaryLabelColor];
    }

    if (hasFda) {
        self.summaryLabel.stringValue = [NSString stringWithFormat:@"%d of 3 verifiable active", verifiedActive];
        self.summaryLabel.textColor = [NSColor systemGreenColor];
    } else {
        self.summaryLabel.stringValue = @"Waiting for Full Disk Access";
        self.summaryLabel.textColor = [NSColor systemOrangeColor];
    }
}

- (void)onOpenPane:(NSButton *)sender {
    uint32_t paneId = (sender.tag >= 0 && sender.tag <= 3) ? (uint32_t)sender.tag : 0u;
    bc_open_privacy_pane(paneId);
    __weak NSPanel *weakPanel = self.panel;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(280 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [weakPanel orderFrontRegardless];
    });
}

- (void)onRevealInFinder:(id)sender {
    (void)sender;
    if (self.bundlePath.length == 0) return;
    NSURL *url = [NSURL fileURLWithPath:self.bundlePath];
    if (url) {
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
    }
}

- (void)onRelaunch:(id)sender {
    (void)sender;
    [self.panel close];
    atomic_store_explicit(&g_bc_menubar_action, 4, memory_order_release);
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    atomic_store_explicit(&g_bc_fda_guide_open, 0, memory_order_release);
    if (self.pollTimer) {
        [self.pollTimer invalidate];
        self.pollTimer = nil;
    }
}

- (void)shutdown {
    atomic_store_explicit(&g_bc_fda_guide_open, 0, memory_order_release);
    if (self.pollTimer) {
        [self.pollTimer invalidate];
        self.pollTimer = nil;
    }
    if (self.panel) {
        [self.panel close];
        self.panel = nil;
    }
}

@end

static BcFdaAssistantController *g_bc_fda_ctrl = nil;

int32_t bc_open_fda_assistant(int32_t dark_mode) {
    @autoreleasepool {
        bc_open_privacy_pane(0);
        if (!g_bc_fda_ctrl) {
            g_bc_fda_ctrl = [[BcFdaAssistantController alloc] init];
        }
        [g_bc_fda_ctrl showWithDarkMode:(dark_mode != 0)];
        return 0;
    }
}

int32_t bc_is_fda_assistant_open(void) {
    return atomic_load_explicit(&g_bc_fda_guide_open, memory_order_acquire);
}

void bc_shutdown_ui_helpers(void) {
    @autoreleasepool {
        if (g_bc_fda_ctrl) {
            [g_bc_fda_ctrl shutdown];
            g_bc_fda_ctrl = nil;
        }
        bc_menubar_set_enabled(0, 0);
        g_bc_menubar_ctrl = nil;
    }
}

int32_t bc_ensure_app_icon(void) {
    @autoreleasepool {
        // Inside Blood Clean.app, macOS already loads Contents/Resources/AppIcon.icns natively.
        NSBundle *mainBundle = [NSBundle mainBundle];
        NSString *iconFile = [mainBundle objectForInfoDictionaryKey:@"CFBundleIconFile"];
        if (iconFile && [iconFile length] > 0) {
            return 0;
        }
        // Fallback for unbundled runs (e.g. `blood run --release`): bind assets/AppIcon.icns to Dock.
        NSFileManager *fm = [NSFileManager defaultManager];
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        NSString *cwd = [fm currentDirectoryPath];
        if (cwd) {
            [candidates addObject:[cwd stringByAppendingPathComponent:@"assets/AppIcon.icns"]];
        }
        NSString *execPath = [mainBundle executablePath];
        if (execPath) {
            NSString *dir = [execPath stringByDeletingLastPathComponent];
            for (int depth = 0; depth < 4 && dir && [dir length] > 1; ++depth) {
                [candidates addObject:[dir stringByAppendingPathComponent:@"assets/AppIcon.icns"]];
                dir = [dir stringByDeletingLastPathComponent];
            }
        }
        for (NSString *path in candidates) {
            if ([fm isReadableFileAtPath:path]) {
                NSImage *img = [[NSImage alloc] initWithContentsOfFile:path];
                if (img) {
                    [[NSApplication sharedApplication] setApplicationIconImage:img];
                    return 0;
                }
            }
        }
        return -1;
    }
}

int32_t bc_get_disk_stats(const uint8_t *mount_ptr, size_t mount_len, BcDiskStats *out) {
    if (!out) return -1;
    memset(out, 0, sizeof(*out));
    char cpath[1024];
    const char *target = "/";
    if (mount_ptr && mount_len > 0 && bc_to_cpath(mount_ptr, mount_len, cpath, sizeof(cpath)) == 0) {
        target = cpath;
    }

    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:target];
        NSURL *url = nsPath ? [NSURL fileURLWithPath:nsPath] : [NSURL fileURLWithPath:@"/"];

        NSNumber *totalNum = nil;
        NSNumber *availNum = nil;
        NSNumber *importantNum = nil;

        [url getResourceValue:&totalNum forKey:NSURLVolumeTotalCapacityKey error:nil];
        [url getResourceValue:&availNum forKey:NSURLVolumeAvailableCapacityKey error:nil];
        [url getResourceValue:&importantNum forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];

        uint64_t total = totalNum ? [totalNum unsignedLongLongValue] : 0;
        uint64_t avail = availNum ? [availNum unsignedLongLongValue] : 0;
        uint64_t important = importantNum ? [importantNum unsignedLongLongValue] : avail;

        if (total == 0) {
            struct statfs sfs;
            if (statfs(target, &sfs) == 0) {
                total = (uint64_t)sfs.f_blocks * (uint64_t)sfs.f_bsize;
                avail = (uint64_t)sfs.f_bavail * (uint64_t)sfs.f_bsize;
                important = avail;
            } else {
                return -1;
            }
        }

        out->total_bytes = total;
        out->free_bytes = avail;
        out->available_important_bytes = important;
        out->purgeable_bytes = (important > avail) ? (important - avail) : 0;
        out->used_bytes = (total > avail) ? (total - avail) : 0;
        return 0;
    }
}

static pthread_mutex_t g_cpu_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_prev_user = 0;
static uint64_t g_prev_sys = 0;
static uint64_t g_prev_idle = 0;
static uint64_t g_prev_nice = 0;
static int g_has_prev_cpu = 0;

int32_t bc_get_system_metrics(BcSystemMetrics *out) {
    if (!out) return -1;
    memset(out, 0, sizeof(*out));
    out->battery_pct = -1;
    out->battery_charging = -1;
    out->mem_pressure_level = 1u;

    @autoreleasepool {
        uint64_t mem_total = 0;
        size_t sz = sizeof(mem_total);
        if (sysctlbyname("hw.memsize", &mem_total, &sz, NULL, 0) == 0) {
            out->mem_total = mem_total;
        }

        struct xsw_usage xsw;
        memset(&xsw, 0, sizeof(xsw));
        size_t xsw_sz = sizeof(xsw);
        if (sysctlbyname("vm.swapusage", &xsw, &xsw_sz, NULL, 0) == 0) {
            out->mem_swap_used = (uint64_t)xsw.xsu_used;
            out->mem_swap_total = (uint64_t)xsw.xsu_total;
        }

        uint32_t press_lvl = 1u;
        size_t press_sz = sizeof(press_lvl);
        if (sysctlbyname("kern.memorystatus_vm_pressure_level", &press_lvl, &press_sz, NULL, 0) == 0) {
            if (press_lvl == 1u || press_lvl == 2u || press_lvl == 4u) {
                out->mem_pressure_level = press_lvl;
            }
        }

        mach_port_t host = mach_host_self();
        vm_size_t page_size = 4096;
        host_page_size(host, &page_size);

        vm_statistics64_data_t vm;
        mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
        if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count) == KERN_SUCCESS) {
            uint64_t ps = (uint64_t)page_size;
            uint64_t wired = (uint64_t)vm.wire_count * ps;
            uint64_t compressed = (uint64_t)vm.compressor_page_count * ps;
            uint64_t active = (uint64_t)vm.active_count * ps;
            uint64_t internal = (uint64_t)vm.internal_page_count * ps;
            uint64_t purgeable = (uint64_t)vm.purgeable_count * ps;
            uint64_t external = (uint64_t)vm.external_page_count * ps;
            uint64_t app_mem = (internal > purgeable) ? (internal - purgeable) : active;
            uint64_t used = app_mem + wired + compressed;
            if (out->mem_total > 0 && used > out->mem_total) {
                used = out->mem_total;
            }
            out->mem_wired = wired;
            out->mem_compressed = compressed;
            out->mem_cached = external + purgeable;
            out->mem_used = used;
            out->mem_free = (out->mem_total > used) ? (out->mem_total - used) : 0;
        }

        host_cpu_load_info_data_t cpu;
        mach_msg_type_number_t cpu_count = HOST_CPU_LOAD_INFO_COUNT;
        if (host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &cpu_count) == KERN_SUCCESS) {
            uint64_t u = cpu.cpu_ticks[CPU_STATE_USER];
            uint64_t s = cpu.cpu_ticks[CPU_STATE_SYSTEM];
            uint64_t id = cpu.cpu_ticks[CPU_STATE_IDLE];
            uint64_t n = cpu.cpu_ticks[CPU_STATE_NICE];

            pthread_mutex_lock(&g_cpu_mu);
            if (g_has_prev_cpu) {
                uint64_t du = (u >= g_prev_user) ? (u - g_prev_user) : 0;
                uint64_t ds = (s >= g_prev_sys) ? (s - g_prev_sys) : 0;
                uint64_t did = (id >= g_prev_idle) ? (id - g_prev_idle) : 0;
                uint64_t dn = (n >= g_prev_nice) ? (n - g_prev_nice) : 0;
                uint64_t tot = du + ds + did + dn;
                if (tot > 0) {
                    out->cpu_user_pct = 100.0 * (double)(du + dn) / (double)tot;
                    out->cpu_sys_pct = 100.0 * (double)ds / (double)tot;
                    out->cpu_idle_pct = 100.0 * (double)did / (double)tot;
                } else {
                    out->cpu_idle_pct = 100.0;
                }
            } else {
                uint64_t tot = u + s + id + n;
                if (tot > 0) {
                    out->cpu_user_pct = 100.0 * (double)(u + n) / (double)tot;
                    out->cpu_sys_pct = 100.0 * (double)s / (double)tot;
                    out->cpu_idle_pct = 100.0 * (double)id / (double)tot;
                }
                g_has_prev_cpu = 1;
            }
            g_prev_user = u;
            g_prev_sys = s;
            g_prev_idle = id;
            g_prev_nice = n;
            pthread_mutex_unlock(&g_cpu_mu);
        }
        mach_port_deallocate(mach_task_self(), host);

        NSProcessInfo *pi = [NSProcessInfo processInfo];
        out->cpu_cores = (uint32_t)[pi processorCount];
        out->thermal_state = (uint32_t)[pi thermalState];
        out->uptime_secs = (uint64_t)[pi systemUptime];

        CFTypeRef blob = IOPSCopyPowerSourcesInfo();
        if (blob) {
            CFArrayRef list = IOPSCopyPowerSourcesList(blob);
            if (list) {
                CFIndex n = CFArrayGetCount(list);
                for (CFIndex i = 0; i < n; ++i) {
                    CFDictionaryRef desc = IOPSGetPowerSourceDescription(blob, CFArrayGetValueAtIndex(list, i));
                    if (!desc) continue;
                    // Only report the Mac's internal battery (ignore Bluetooth accessories / external UPS).
                    CFStringRef ptype = CFDictionaryGetValue(desc, CFSTR(kIOPSTypeKey));
                    if (!ptype || CFStringCompare(ptype, CFSTR(kIOPSInternalBatteryType), 0) != kCFCompareEqualTo) {
                        continue;
                    }
                    CFNumberRef cur = CFDictionaryGetValue(desc, CFSTR(kIOPSCurrentCapacityKey));
                    CFNumberRef max = CFDictionaryGetValue(desc, CFSTR(kIOPSMaxCapacityKey));
                    if (cur && max) {
                        int cval = 0, mval = 0;
                        CFNumberGetValue(cur, kCFNumberIntType, &cval);
                        CFNumberGetValue(max, kCFNumberIntType, &mval);
                        if (mval > 0) {
                            out->battery_pct = (cval * 100) / mval;
                        }
                    }
                    CFBooleanRef chg = CFDictionaryGetValue(desc, CFSTR(kIOPSIsChargingKey));
                    CFStringRef state = CFDictionaryGetValue(desc, CFSTR(kIOPSPowerSourceStateKey));
                    if (chg && CFBooleanGetValue(chg)) {
                        out->battery_charging = 1;
                    } else if (state && CFStringCompare(state, CFSTR(kIOPSACPowerValue), 0) == kCFCompareEqualTo) {
                        out->battery_charging = 1;
                    } else {
                        out->battery_charging = 0;
                    }
                    break;
                }
                CFRelease(list);
            }
            CFRelease(blob);
        }
        return 0;
    }
}

int32_t bc_lstat_info(
    const uint8_t *path_ptr,
    size_t path_len,
    uint64_t *out_allocated,
    uint64_t *out_logical,
    uint64_t *out_mtime_secs,
    uint8_t *out_kind
) {
    char cpath[2048];
    if (bc_to_cpath(path_ptr, path_len, cpath, sizeof(cpath)) != 0) return -1;
    struct stat st;
    if (lstat(cpath, &st) != 0) return -1;

    uint64_t logical = st.st_size > 0 ? (uint64_t)st.st_size : 0;
    uint64_t alloc = (uint64_t)st.st_blocks * 512ULL;
    int is_dataless = S_ISREG(st.st_mode)
        && (((st.st_flags & SF_DATALESS) != 0) || (alloc == 0 && logical > 0));

    if (out_allocated) {
        *out_allocated = is_dataless ? 0ULL : alloc;
    }
    if (out_logical) {
        *out_logical = logical;
    }
    if (out_mtime_secs) {
        *out_mtime_secs = st.st_mtimespec.tv_sec > 0 ? (uint64_t)st.st_mtimespec.tv_sec : 0;
    }
    if (out_kind) {
        if (S_ISLNK(st.st_mode)) {
            *out_kind = 3;
        } else if (S_ISDIR(st.st_mode)) {
            *out_kind = 2;
        } else if (is_dataless) {
            *out_kind = 4;
        } else if (S_ISREG(st.st_mode)) {
            *out_kind = 1;
        } else {
            *out_kind = 0;
        }
    }
    return 0;
}

int32_t bc_read_app_plist(
    const uint8_t *app_ptr,
    size_t app_len,
    uint8_t *out_buf,
    size_t out_cap
) {
    if (!app_ptr || app_len == 0 || !out_buf || out_cap == 0) return -1;
    @autoreleasepool {
        NSString *nsApp = bc_nsstring(app_ptr, app_len);
        if (!nsApp || nsApp.length == 0) return -1;
        NSString *plistPath = [nsApp stringByAppendingPathComponent:@"Contents/Info.plist"];
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        if (!dict || ![dict isKindOfClass:[NSDictionary class]]) return -1;

        NSString *name = dict[@"CFBundleDisplayName"];
        if (![name isKindOfClass:[NSString class]] || name.length == 0) {
            name = dict[@"CFBundleName"];
        }
        if (![name isKindOfClass:[NSString class]] || name.length == 0) {
            name = [[nsApp lastPathComponent] stringByDeletingPathExtension];
        }
        NSString *bundleId = [dict[@"CFBundleIdentifier"] isKindOfClass:[NSString class]] ? dict[@"CFBundleIdentifier"] : @"";
        NSString *version = [dict[@"CFBundleShortVersionString"] isKindOfClass:[NSString class]] ? dict[@"CFBundleShortVersionString"] : @"";
        if (version.length == 0 && [dict[@"CFBundleVersion"] isKindOfClass:[NSString class]]) {
            version = dict[@"CFBundleVersion"];
        }
        NSString *exec = [dict[@"CFBundleExecutable"] isKindOfClass:[NSString class]] ? dict[@"CFBundleExecutable"] : @"";
        NSString *minOs = [dict[@"LSMinimumSystemVersion"] isKindOfClass:[NSString class]] ? dict[@"LSMinimumSystemVersion"] : @"";

        size_t pos = 0;
        bc_append_sanitized(out_buf, out_cap, &pos, [name UTF8String]);
        bc_append_byte(out_buf, out_cap, &pos, '\t');
        bc_append_sanitized(out_buf, out_cap, &pos, [bundleId UTF8String]);
        bc_append_byte(out_buf, out_cap, &pos, '\t');
        bc_append_sanitized(out_buf, out_cap, &pos, [version UTF8String]);
        bc_append_byte(out_buf, out_cap, &pos, '\t');
        bc_append_sanitized(out_buf, out_cap, &pos, [exec UTF8String]);
        bc_append_byte(out_buf, out_cap, &pos, '\t');
        bc_append_sanitized(out_buf, out_cap, &pos, [minOs UTF8String]);
        return (int32_t)pos;
    }
}

int32_t bc_is_app_running(const uint8_t *bid_ptr, size_t bid_len) {
    if (!bid_ptr || bid_len == 0) return 0;
    @autoreleasepool {
        NSString *bid = bc_nsstring(bid_ptr, bid_len);
        if (!bid || bid.length == 0) return 0;
        NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
        return (apps && apps.count > 0) ? 1 : 0;
    }
}

int32_t bc_list_running_bundle_ids(uint8_t *out_buf, size_t out_cap) {
    if (!out_buf || out_cap == 0) return 0;
    @autoreleasepool {
        NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
        size_t pos = 0;
        for (NSRunningApplication *app in apps) {
            NSString *bid = app.bundleIdentifier;
            if (!bid || bid.length == 0) continue;
            const char *utf8 = [bid UTF8String];
            if (!utf8 || utf8[0] == '\0') continue;
            size_t len = strlen(utf8);
            if (pos + len + 1 > out_cap) break;
            bc_append_sanitized(out_buf, out_cap, &pos, utf8);
            bc_append_byte(out_buf, out_cap, &pos, '\n');
        }
        return (int32_t)pos;
    }
}

int32_t bc_terminate_app(const uint8_t *bid_ptr, size_t bid_len) {
    if (!bid_ptr || bid_len == 0) return 0;
    @autoreleasepool {
        NSString *bid = bc_nsstring(bid_ptr, bid_len);
        if (!bid || bid.length == 0) return 0;
        pid_t selfPid = [[NSRunningApplication currentApplication] processIdentifier];
        NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
        int32_t signaled = 0;
        for (NSRunningApplication *app in apps) {
            if (app.processIdentifier == selfPid) continue;
            if ([app terminate]) {
                signaled++;
            }
        }
        return signaled;
    }
}

int32_t bc_read_app_groups(
    const uint8_t *app_ptr,
    size_t app_len,
    uint8_t *out_buf,
    size_t out_cap
) {
    if (!app_ptr || app_len == 0 || !out_buf || out_cap == 0) return 0;
    @autoreleasepool {
        NSString *nsApp = bc_nsstring(app_ptr, app_len);
        if (!nsApp || nsApp.length == 0) return 0;
        NSURL *appURL = [NSURL fileURLWithPath:nsApp];
        if (!appURL) return 0;

        SecStaticCodeRef staticCode = NULL;
        OSStatus st = SecStaticCodeCreateWithPath((__bridge CFURLRef)appURL, kSecCSDefaultFlags, &staticCode);
        if (st != errSecSuccess || !staticCode) {
            if (staticCode) CFRelease(staticCode);
            return 0;
        }

        CFDictionaryRef signingInfo = NULL;
        st = SecCodeCopySigningInformation(staticCode, kSecCSSigningInformation, &signingInfo);
        CFRelease(staticCode);
        if (st != errSecSuccess || !signingInfo) {
            if (signingInfo) CFRelease(signingInfo);
            return 0;
        }

        NSDictionary *infoDict = (__bridge_transfer NSDictionary *)signingInfo;
        NSDictionary *entitlements = infoDict[(__bridge NSString *)kSecCodeInfoEntitlementsDict];
        if (!entitlements || ![entitlements isKindOfClass:[NSDictionary class]]) {
            return 0;
        }

        id rawGroups = entitlements[@"com.apple.security.application-groups"];
        if (!rawGroups || ![rawGroups isKindOfClass:[NSArray class]]) {
            return 0;
        }

        size_t pos = 0;
        for (id item in (NSArray *)rawGroups) {
            if (![item isKindOfClass:[NSString class]]) continue;
            NSString *gid = (NSString *)item;
            if (gid.length == 0 || [gid containsString:@"/"] || [gid containsString:@".."] || [gid containsString:@"\n"]) {
                continue;
            }
            const char *utf8 = [gid UTF8String];
            if (!utf8 || utf8[0] == '\0') continue;
            size_t len = strlen(utf8);
            if (pos + len + 1 > out_cap) break;
            bc_append_sanitized(out_buf, out_cap, &pos, utf8);
            bc_append_byte(out_buf, out_cap, &pos, '\n');
        }
        return (int32_t)pos;
    }
}

int32_t bc_bootout_user_agent(const uint8_t *path_ptr, size_t path_len) {
    char cpath[2048];
    if (bc_to_cpath(path_ptr, path_len, cpath, sizeof(cpath)) != 0) return -1;
    @autoreleasepool {
        NSString *agentsDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents"];
        const char *agents_c = [agentsDir UTF8String];
        char real_agents[PATH_MAX];
        if (!agents_c || !realpath(agents_c, real_agents)) return -1;

        size_t len = strlen(cpath);
        while (len > 1 && cpath[len - 1] == '/') cpath[--len] = '\0';
        char *slash = strrchr(cpath, '/');
        if (!slash || slash == cpath) return -1;
        const char *leaf = slash + 1;
        size_t leaf_len = strlen(leaf);
        if (leaf_len < 7 || strncasecmp(leaf + leaf_len - 6, ".plist", 6) != 0) return -1;

        char parent[2048];
        size_t plen = (size_t)(slash - cpath);
        if (plen >= sizeof(parent)) return -1;
        memcpy(parent, cpath, plen);
        parent[plen] = '\0';

        char real_parent[PATH_MAX];
        if (!realpath(parent, real_parent)) return -1;
        if (strcmp(real_parent, real_agents) != 0) return -1;

        char safe_plist[PATH_MAX + 512];
        snprintf(safe_plist, sizeof(safe_plist), "%s/%s", real_parent, leaf);
        NSString *nsPlist = [NSString stringWithUTF8String:safe_plist];
        if (!nsPlist) return -1;

        NSString *domain = [NSString stringWithFormat:@"gui/%u", (unsigned int)getuid()];
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/bin/launchctl"];
        task.arguments = @[@"bootout", domain, nsPlist];
        NSFileHandle *nullFh = [NSFileHandle fileHandleWithNullDevice];
        task.standardOutput = nullFh;
        task.standardError = nullFh;
        NSError *err = nil;
        if (![task launchAndReturnError:&err]) {
            return -1;
        }
        [task waitUntilExit];
        return (task.terminationStatus == 0) ? 0 : -1;
    }
}

// Returns: 0 = independent copies, 1 = APFS clone sharing physical extents, 2 = hard link (same inode).
int32_t bc_files_share_extents(
    const uint8_t *a_ptr,
    size_t a_len,
    const uint8_t *b_ptr,
    size_t b_len
) {
    char pathA[2048];
    char pathB[2048];
    if (bc_to_cpath(a_ptr, a_len, pathA, sizeof(pathA)) != 0) return 0;
    if (bc_to_cpath(b_ptr, b_len, pathB, sizeof(pathB)) != 0) return 0;

    int fdA = open(pathA, O_RDONLY | O_NOFOLLOW);
    if (fdA < 0) return 0;
    int fdB = open(pathB, O_RDONLY | O_NOFOLLOW);
    if (fdB < 0) {
        close(fdA);
        return 0;
    }

    struct stat stA, stB;
    if (fstat(fdA, &stA) != 0 || fstat(fdB, &stB) != 0) {
        close(fdA);
        close(fdB);
        return 0;
    }

    if (!S_ISREG(stA.st_mode) || !S_ISREG(stB.st_mode)) {
        close(fdA);
        close(fdB);
        return 0;
    }

    if (stA.st_dev == stB.st_dev && stA.st_ino == stB.st_ino) {
        close(fdA);
        close(fdB);
        return 2;
    }

    if (stA.st_dev != stB.st_dev || stA.st_size != stB.st_size || stA.st_size <= 0) {
        close(fdA);
        close(fdB);
        return 0;
    }

    int32_t result = 1;
    off_t offset = 0;
    const off_t max_chunk = 16 * 1024 * 1024;
    int iters = 0;

    while (offset < stA.st_size) {
        if (++iters > 512) {
            result = 0;
            break;
        }
        off_t rem = stA.st_size - offset;
        off_t qlen = (rem > max_chunk) ? max_chunk : rem;

        struct log2phys l2pA;
        struct log2phys l2pB;
        memset(&l2pA, 0, sizeof(l2pA));
        memset(&l2pB, 0, sizeof(l2pB));
        l2pA.l2p_contigbytes = qlen;
        l2pA.l2p_devoffset = offset;
        l2pB.l2p_contigbytes = qlen;
        l2pB.l2p_devoffset = offset;

        if (fcntl(fdA, F_LOG2PHYS_EXT, &l2pA) != 0 || fcntl(fdB, F_LOG2PHYS_EXT, &l2pB) != 0) {
            result = 0;
            break;
        }
        if (l2pA.l2p_devoffset <= 0 || l2pB.l2p_devoffset <= 0 || l2pA.l2p_contigbytes <= 0) {
            result = 0;
            break;
        }
        if (l2pA.l2p_devoffset != l2pB.l2p_devoffset || l2pA.l2p_contigbytes != l2pB.l2p_contigbytes) {
            result = 0;
            break;
        }
        offset += l2pA.l2p_contigbytes;
    }

    close(fdA);
    close(fdB);
    return result;
}

typedef struct {
    int32_t pid;
    uint64_t rss;
    uint64_t cpu_ms;
    int32_t threads;
    char name[128];
    char path[PROC_PIDPATHINFO_MAXSIZE];
} BcProcRow;

static int bc_cmp_proc_desc(const void *a, const void *b) {
    const BcProcRow *pa = (const BcProcRow *)a;
    const BcProcRow *pb = (const BcProcRow *)b;
    if (pb->rss > pa->rss) return 1;
    if (pb->rss < pa->rss) return -1;
    if (pb->cpu_ms > pa->cpu_ms) return 1;
    if (pb->cpu_ms < pa->cpu_ms) return -1;
    return pa->pid - pb->pid;
}

int32_t bc_list_processes(uint8_t *out_buf, size_t out_cap, uint32_t max_items) {
    if (!out_buf || out_cap == 0) return -1;
    if (max_items == 0) max_items = 40;
    if (max_items > 128) max_items = 128;

    int bytes = proc_listallpids(NULL, 0);
    if (bytes <= 0) return -1;
    int cap_pids = (bytes / (int)sizeof(pid_t)) + 64;
    pid_t *pids = (pid_t *)calloc((size_t)cap_pids, sizeof(pid_t));
    if (!pids) return -1;

    int actual_bytes = proc_listallpids(pids, cap_pids * (int)sizeof(pid_t));
    if (actual_bytes <= 0) {
        free(pids);
        return -1;
    }
    int count = actual_bytes / (int)sizeof(pid_t);
    BcProcRow *rows = (BcProcRow *)calloc((size_t)count, sizeof(BcProcRow));
    if (!rows) {
        free(pids);
        return -1;
    }

    mach_timebase_info_data_t tb = {1, 1};
    mach_timebase_info(&tb);
    if (tb.denom == 0) {
        tb.numer = 1;
        tb.denom = 1;
    }

    int valid = 0;
    for (int i = 0; i < count; ++i) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;

        struct proc_taskinfo ti;
        memset(&ti, 0, sizeof(ti));
        int r = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, sizeof(ti));
        if (r != (int)sizeof(ti)) continue;

        BcProcRow *row = &rows[valid];
        row->pid = (int32_t)pid;
        row->rss = (uint64_t)ti.pti_resident_size;
        uint64_t ticks = (uint64_t)ti.pti_total_user + (uint64_t)ti.pti_total_system;
        uint64_t ns = (ticks / tb.denom) * tb.numer + ((ticks % tb.denom) * tb.numer) / tb.denom;
        row->cpu_ms = ns / 1000000ULL;
        row->threads = ti.pti_threadnum;
        row->name[0] = '\0';
        row->path[0] = '\0';

        proc_name(pid, row->name, (uint32_t)sizeof(row->name));
        proc_pidpath(pid, row->path, (uint32_t)sizeof(row->path));
        if (row->path[0] != '\0') {
            const char *slash = strrchr(row->path, '/');
            const char *base = slash ? slash + 1 : row->path;
            if (base[0] != '\0') {
                snprintf(row->name, sizeof(row->name), "%s", base);
            }
        }
        if (row->name[0] == '\0') {
            snprintf(row->name, sizeof(row->name), "pid-%d", (int)pid);
        }
        valid++;
    }

    qsort(rows, (size_t)valid, sizeof(BcProcRow), bc_cmp_proc_desc);

    int emit = valid < (int)max_items ? valid : (int)max_items;
    size_t pos = 0;
    for (int i = 0; i < emit; ++i) {
        char numbuf[96];
        snprintf(
            numbuf,
            sizeof(numbuf),
            "%d\t%llu\t%llu\t%d\t",
            rows[i].pid,
            (unsigned long long)rows[i].rss,
            (unsigned long long)rows[i].cpu_ms,
            rows[i].threads
        );
        size_t needed = strlen(numbuf) + strlen(rows[i].name) + 1 + strlen(rows[i].path) + 1;
        if (pos + needed > out_cap) break;
        bc_append_raw(out_buf, out_cap, &pos, numbuf);
        bc_append_sanitized(out_buf, out_cap, &pos, rows[i].name);
        bc_append_byte(out_buf, out_cap, &pos, '\t');
        bc_append_sanitized(out_buf, out_cap, &pos, rows[i].path);
        bc_append_byte(out_buf, out_cap, &pos, '\n');
    }

    free(rows);
    free(pids);
    return (int32_t)pos;
}

// ============================================================================
// Fast APFS Batch Directory Engine (`getattrlistbulk` with exFAT/readdir fallback)
// ============================================================================

typedef struct {
    char *path;
    uint32_t depth;
} BcDirStackItem;

typedef struct {
    BcDirStackItem *items;
    size_t len;
    size_t cap;
} BcDirStack;

static int bc_stack_push(BcDirStack *st, char *owned_path, uint32_t depth) {
    if (!owned_path) return -1;
    if (st->len == st->cap) {
        size_t next_cap = st->cap == 0 ? 64 : st->cap * 2;
        BcDirStackItem *grown = (BcDirStackItem *)realloc(st->items, next_cap * sizeof(BcDirStackItem));
        if (!grown) {
            free(owned_path);
            return -1;
        }
        st->items = grown;
        st->cap = next_cap;
    }
    st->items[st->len].path = owned_path;
    st->items[st->len].depth = depth;
    st->len++;
    return 0;
}

static void bc_stack_free(BcDirStack *st) {
    if (!st) return;
    for (size_t i = 0; i < st->len; ++i) {
        free(st->items[i].path);
    }
    free(st->items);
    st->items = NULL;
    st->len = 0;
    st->cap = 0;
}

static char *bc_join_cpath(const char *dir, const char *name, size_t name_len) {
    size_t dlen = strlen(dir);
    int need_slash = (dlen > 0 && dir[dlen - 1] != '/');
    size_t total = dlen + (need_slash ? 1 : 0) + name_len;
    char *out = (char *)malloc(total + 1);
    if (!out) return NULL;
    memcpy(out, dir, dlen);
    size_t pos = dlen;
    if (need_slash) out[pos++] = '/';
    memcpy(out + pos, name, name_len);
    out[pos + name_len] = '\0';
    return out;
}

static int bc_ends_with_ci(const char *s, size_t slen, const char *suffix) {
    size_t suflen = strlen(suffix);
    if (slen < suflen) return 0;
    return strncasecmp(s + (slen - suflen), suffix, suflen) == 0;
}

static int bc_is_installer_cstr(const char *name, size_t len) {
    return bc_ends_with_ci(name, len, ".dmg")
        || bc_ends_with_ci(name, len, ".pkg")
        || bc_ends_with_ci(name, len, ".iso")
        || bc_ends_with_ci(name, len, ".xip");
}

static int bc_is_package_skip_dir(const char *name, size_t len) {
    if (len == 4 && strcmp(name, ".git") == 0) return 1;
    if (len == 12 && strcmp(name, "node_modules") == 0) return 1;
    if (len == 6 && strcmp(name, ".Trash") == 0) return 1;
    if (len == 7 && strcmp(name, "Library") == 0) return 1;
    if (len == 12 && strcasecmp(name, "CloudStorage") == 0) return 1;
    if (len == 16 && strcasecmp(name, "Mobile Documents") == 0) return 1;
    return bc_ends_with_ci(name, len, ".photoslibrary")
        || bc_ends_with_ci(name, len, ".musiclibrary")
        || bc_ends_with_ci(name, len, ".tvlibrary")
        || bc_ends_with_ci(name, len, ".imovielibrary")
        || bc_ends_with_ci(name, len, ".fcpbundle")
        || bc_ends_with_ci(name, len, ".logicx")
        || bc_ends_with_ci(name, len, ".band")
        || bc_ends_with_ci(name, len, ".app")
        || bc_ends_with_ci(name, len, ".framework")
        || bc_ends_with_ci(name, len, ".bundle")
        || bc_ends_with_ci(name, len, ".kext")
        || bc_ends_with_ci(name, len, ".xcodeproj")
        || bc_ends_with_ci(name, len, ".xcworkspace")
        || bc_ends_with_ci(name, len, ".xcarchive")
        || bc_ends_with_ci(name, len, ".playground")
        || bc_ends_with_ci(name, len, ".rtfd")
        || bc_ends_with_ci(name, len, ".pages")
        || bc_ends_with_ci(name, len, ".numbers")
        || bc_ends_with_ci(name, len, ".key")
        || bc_ends_with_ci(name, len, ".sparsebundle")
        || bc_ends_with_ci(name, len, ".vmwarevm")
        || bc_ends_with_ci(name, len, ".pvm")
        || bc_ends_with_ci(name, len, ".utm");
}

// Lightweight open-addressed uint64_t hash set for hard-link inode deduplication.
typedef struct {
    uint64_t *slots;
    size_t cap;
    size_t count;
} BcInodeSet;

static uint64_t bc_mix64(uint64_t x) {
    x ^= x >> 30;
    x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27;
    x *= 0x94d049bb133111ebULL;
    x ^= x >> 31;
    return x;
}

static void bc_inodeset_free(BcInodeSet *s) {
    if (!s) return;
    free(s->slots);
    s->slots = NULL;
    s->cap = 0;
    s->count = 0;
}

static int bc_inodeset_grow(BcInodeSet *s, size_t next_cap) {
    uint64_t *ns = (uint64_t *)calloc(next_cap, sizeof(uint64_t));
    if (!ns) return -1;
    size_t mask = next_cap - 1;
    for (size_t i = 0; i < s->cap; ++i) {
        uint64_t k = s->slots[i];
        if (k == 0) continue;
        size_t idx = (size_t)(bc_mix64(k) & mask);
        while (ns[idx] != 0) idx = (idx + 1) & mask;
        ns[idx] = k;
    }
    free(s->slots);
    s->slots = ns;
    s->cap = next_cap;
    return 0;
}

// Returns 1 if `key` was already seen, 0 if newly inserted (or on invalid/OOM).
static int bc_inodeset_seen_or_insert(BcInodeSet *s, uint64_t key) {
    if (!s || key == 0) return 0;
    if (s->cap == 0) {
        if (bc_inodeset_grow(s, 256) != 0) return 0;
    } else if ((s->count + 1) * 10 >= s->cap * 7) {
        if (bc_inodeset_grow(s, s->cap * 2) != 0) return 0;
    }
    size_t mask = s->cap - 1;
    size_t idx = (size_t)(bc_mix64(key) & mask);
    while (s->slots[idx] != 0) {
        if (s->slots[idx] == key) return 1;
        idx = (idx + 1) & mask;
    }
    s->slots[idx] = key;
    s->count++;
    return 0;
}

static const char *bc_home_rel_suffix(const char *path, const char *home, size_t home_len) {
    if (!path || !home || home_len == 0) return NULL;
    if (strncasecmp(path, home, home_len) != 0) return NULL;
    if (path[home_len] != '/') return NULL;
    return path + home_len + 1;
}

static int bc_is_cloud_rel(const char *rel) {
    if (!rel) return 0;
    return strcasecmp(rel, "Library/CloudStorage") == 0
        || strncasecmp(rel, "Library/CloudStorage/", 21) == 0
        || strcasecmp(rel, "Library/Mobile Documents") == 0
        || strncasecmp(rel, "Library/Mobile Documents/", 25) == 0;
}

static int bc_is_tcc_rel(const char *rel) {
    if (!rel) return 0;
    static const char * const kProtected[] = {
        "Library/Containers",
        "Library/Group Containers",
        "Library/Safari",
        "Library/Mail",
        "Library/Messages",
        "Library/Calendars",
        "Library/Cookies",
        "Library/HomeKit",
        "Library/IdentityServices",
        "Library/Photos",
        "Library/PersonalizationPortrait",
        "Library/Suggestions",
        "Library/Metadata/CoreSpotlight",
        "Library/Accounts",
        "Library/Application Support/AddressBook",
        "Library/Application Support/CallHistoryDB",
        "Library/Application Support/CloudDocs",
        "Library/Application Support/MobileSync",
        ".Trash",
    };
    for (size_t i = 0; i < sizeof(kProtected) / sizeof(kProtected[0]); ++i) {
        size_t plen = strlen(kProtected[i]);
        if (strncasecmp(rel, kProtected[i], plen) == 0
            && (rel[plen] == '\0' || rel[plen] == '/'))
        {
            return 1;
        }
    }
    return 0;
}

static int bc_should_skip_child_dir(
    const char *child_path,
    const char *name,
    size_t name_len,
    const char *home,
    size_t home_len,
    uint32_t flags,
    int *out_is_tcc
) {
    if (out_is_tcc) *out_is_tcc = 0;
    if ((flags & BC_SCAN_SKIP_PACKAGES) && bc_is_package_skip_dir(name, name_len)) {
        return 1;
    }
    const char *rel = bc_home_rel_suffix(child_path, home, home_len);
    if (!rel) return 0;
    if ((flags & BC_SCAN_SKIP_CLOUD) && bc_is_cloud_rel(rel)) {
        return 1;
    }
    if ((flags & BC_SCAN_SKIP_TCC) && bc_is_tcc_rel(rel)) {
        if (out_is_tcc) *out_is_tcc = 1;
        return 1;
    }
    return 0;
}

static void bc_get_home_cstr(char *buf, size_t cap) {
    if (!buf || cap == 0) return;
    buf[0] = '\0';
    const char *env = getenv("HOME");
    if (env && env[0] == '/') {
        snprintf(buf, cap, "%s", env);
        size_t n = strlen(buf);
        while (n > 1 && buf[n - 1] == '/') buf[--n] = '\0';
        return;
    }
    @autoreleasepool {
        NSString *home = NSHomeDirectory();
        if (home) {
            const char *u = [home UTF8String];
            if (u) snprintf(buf, cap, "%s", u);
        }
    }
    size_t n = strlen(buf);
    while (n > 1 && buf[n - 1] == '/') buf[--n] = '\0';
}

int32_t bc_measure_tree(
    const uint8_t *root_ptr,
    size_t root_len,
    uint64_t max_entries,
    uint32_t max_depth,
    uint64_t expected_gen,
    uint32_t flags,
    BcTreeMeasure *out
) {
    if (!out) return -1;
    memset(out, 0, sizeof(*out));

    char cpath[2048];
    if (bc_to_cpath(root_ptr, root_len, cpath, sizeof(cpath)) != 0) return -1;

    struct stat root_st;
    if (lstat(cpath, &root_st) != 0) {
        if (errno == EACCES || errno == EPERM) {
            out->skipped_denied = 1;
            return 0;
        }
        return -1;
    }

    uint64_t root_logical = root_st.st_size > 0 ? (uint64_t)root_st.st_size : 0ULL;
    uint64_t root_alloc = (uint64_t)root_st.st_blocks * 512ULL;
    if (S_ISLNK(root_st.st_mode)) {
        out->allocated_bytes = root_alloc;
        out->logical_bytes = root_logical;
        out->file_count = 1;
        return 0;
    }
    if (S_ISREG(root_st.st_mode)) {
        int dataless = ((root_st.st_flags & SF_DATALESS) != 0) || (root_alloc == 0 && root_logical > 0);
        out->allocated_bytes = dataless ? 0ULL : root_alloc;
        out->logical_bytes = root_logical;
        out->file_count = 1;
        return 0;
    }
    if (!S_ISDIR(root_st.st_mode)) {
        out->file_count = 1;
        return 0;
    }

    char home_buf[1024];
    bc_get_home_cstr(home_buf, sizeof(home_buf));
    size_t home_len = strlen(home_buf);

    uint8_t *bulk_buf = (uint8_t *)malloc(65536);
    if (!bulk_buf) return -1;

    BcDirStack stack = {0};
    char *root_dup = strdup(cpath);
    if (bc_stack_push(&stack, root_dup, 0u) != 0) {
        free(bulk_buf);
        return -1;
    }

    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    al.dirattr = ATTR_DIR_MOUNTSTATUS;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH;

    BcInodeSet seen_inodes = {0};
    uint64_t visited = 0;

    while (stack.len > 0) {
        if (bc_is_gen_cancelled(expected_gen)) {
            out->truncated = 1;
            break;
        }
        if (visited >= max_entries) {
            out->truncated = 1;
            break;
        }

        BcDirStackItem cur = stack.items[--stack.len];
        out->dir_count++;

        int dirfd = open(cur.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK);
        if (dirfd < 0) {
            if (errno == EACCES || errno == EPERM) {
                out->skipped_denied++;
            }
            free(cur.path);
            continue;
        }

        if (cur.depth > 0) {
            struct statfs sfs;
            if (fstatfs(dirfd, &sfs) == 0 && (sfs.f_flags & MNT_LOCAL) == 0) {
                close(dirfd);
                free(cur.path);
                continue;
            }
        }

        int use_fallback = 0;
        for (;;) {
            if (bc_is_gen_cancelled(expected_gen) || visited >= max_entries) {
                out->truncated = 1;
                break;
            }

            int retcount = getattrlistbulk(dirfd, &al, bulk_buf, 65536, 0);
            if (retcount < 0) {
                if (errno == EACCES || errno == EPERM) {
                    out->skipped_denied++;
                } else if (errno == ENOTSUP || errno == EINVAL) {
                    use_fallback = 1;
                }
                break;
            }
            if (retcount == 0) {
                break;
            }

            const uint8_t *entry_start = bulk_buf;
            const uint8_t *buf_end = bulk_buf + 65536;

            for (int i = 0; i < retcount; ++i) {
                if (visited >= max_entries) {
                    out->truncated = 1;
                    break;
                }
                if (entry_start + sizeof(uint32_t) + sizeof(attribute_set_t) > buf_end) {
                    break;
                }

                uint32_t entry_len = 0;
                memcpy(&entry_len, entry_start, sizeof(entry_len));
                if (entry_len < sizeof(uint32_t) + sizeof(attribute_set_t) || entry_start + entry_len > buf_end) {
                    break;
                }

                const uint8_t *entry_end = entry_start + entry_len;
                const uint8_t *field = entry_start + sizeof(uint32_t);
                entry_start += entry_len;

                attribute_set_t ret;
                memcpy(&ret, field, sizeof(ret));
                field += sizeof(ret);

                uint32_t entry_err = 0;
                if (ret.commonattr & ATTR_CMN_ERROR) {
                    if (field + sizeof(uint32_t) > entry_end) continue;
                    memcpy(&entry_err, field, sizeof(entry_err));
                    field += sizeof(uint32_t);
                    if (entry_err != 0) {
                        if (entry_err == EACCES || entry_err == EPERM) {
                            out->skipped_denied++;
                        }
                        continue;
                    }
                }

                const char *name = NULL;
                size_t name_len = 0;
                if (ret.commonattr & ATTR_CMN_NAME) {
                    if (field + sizeof(attrreference_t) > entry_end) continue;
                    const uint8_t *name_field = field;
                    attrreference_t nref;
                    memcpy(&nref, field, sizeof(nref));
                    field += sizeof(attrreference_t);
                    if (nref.attr_dataoffset >= 0 && nref.attr_length > 0) {
                        const uint8_t *nptr = name_field + nref.attr_dataoffset;
                        if (nptr >= entry_end - entry_len && nptr + nref.attr_length <= entry_end) {
                            name = (const char *)nptr;
                            name_len = strnlen(name, (size_t)nref.attr_length);
                        }
                    }
                }

                fsobj_type_t obj_type = VNON;
                if (ret.commonattr & ATTR_CMN_OBJTYPE) {
                    if (field + sizeof(obj_type) > entry_end) continue;
                    memcpy(&obj_type, field, sizeof(obj_type));
                    field += sizeof(obj_type);
                }

                uint32_t cmn_flags = 0;
                if (ret.commonattr & ATTR_CMN_FLAGS) {
                    if (field + sizeof(cmn_flags) > entry_end) continue;
                    memcpy(&cmn_flags, field, sizeof(cmn_flags));
                    field += sizeof(cmn_flags);
                }

                uint64_t file_id = 0;
                if (ret.commonattr & ATTR_CMN_FILEID) {
                    if (field + sizeof(file_id) > entry_end) continue;
                    memcpy(&file_id, field, sizeof(file_id));
                    field += sizeof(file_id);
                }

                uint32_t mnt_status = 0;
                if (ret.dirattr & ATTR_DIR_MOUNTSTATUS) {
                    if (field + sizeof(mnt_status) > entry_end) continue;
                    memcpy(&mnt_status, field, sizeof(mnt_status));
                    field += sizeof(mnt_status);
                }

                uint32_t link_count = 1;
                if (ret.fileattr & ATTR_FILE_LINKCOUNT) {
                    if (field + sizeof(link_count) > entry_end) continue;
                    memcpy(&link_count, field, sizeof(link_count));
                    field += sizeof(link_count);
                }

                off_t alloc_size = 0;
                int has_alloc = 0;
                if (ret.fileattr & ATTR_FILE_ALLOCSIZE) {
                    if (field + sizeof(alloc_size) > entry_end) continue;
                    memcpy(&alloc_size, field, sizeof(alloc_size));
                    field += sizeof(alloc_size);
                    has_alloc = 1;
                }

                off_t data_len = 0;
                if (ret.fileattr & ATTR_FILE_DATALENGTH) {
                    if (field + sizeof(data_len) > entry_end) continue;
                    memcpy(&data_len, field, sizeof(data_len));
                    field += sizeof(data_len);
                }

                if (!name || name_len == 0) continue;
                if ((name_len == 1 && name[0] == '.') || (name_len == 2 && name[0] == '.' && name[1] == '.')) {
                    continue;
                }

                visited++;

                if (obj_type == VDIR) {
                    if ((mnt_status & (DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER)) != 0) {
                        continue;
                    }
                    if (cur.depth < max_depth) {
                        char *child = bc_join_cpath(cur.path, name, name_len);
                        if (!child) continue;
                        int is_tcc = 0;
                        if (bc_should_skip_child_dir(child, name, name_len, home_buf, home_len, flags, &is_tcc)) {
                            if (is_tcc) out->skipped_denied++;
                            free(child);
                            continue;
                        }
                        if (bc_stack_push(&stack, child, cur.depth + 1u) != 0) {
                            out->truncated = 1;
                            break;
                        }
                    }
                } else if (obj_type == VREG) {
                    uint64_t logical = data_len > 0 ? (uint64_t)data_len : 0ULL;
                    uint64_t alloc = (has_alloc && alloc_size > 0) ? (uint64_t)alloc_size : (has_alloc ? 0ULL : logical);
                    int dataless = ((cmn_flags & SF_DATALESS) != 0) || (alloc == 0 && logical > 0);
                    int dup_hardlink = (link_count > 1u && file_id != 0 && bc_inodeset_seen_or_insert(&seen_inodes, file_id));
                    if (!dataless && !dup_hardlink) {
                        out->allocated_bytes += alloc;
                    }
                    if (!dup_hardlink) {
                        out->logical_bytes += logical;
                    }
                    out->file_count++;
                } else {
                    out->file_count++;
                }
            }
        }

        if (use_fallback) {
            DIR *d = fdopendir(dirfd);
            if (d) {
                struct dirent *ent = NULL;
                while ((ent = readdir(d)) != NULL) {
                    if (bc_is_gen_cancelled(expected_gen) || visited >= max_entries) {
                        out->truncated = 1;
                        break;
                    }
                    if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
                    visited++;
                    struct stat st;
                    if (fstatat(dirfd, ent->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
                        if (errno == EACCES || errno == EPERM) out->skipped_denied++;
                        continue;
                    }
                    if (S_ISDIR(st.st_mode)) {
                        if (cur.depth < max_depth) {
                            size_t nlen = strlen(ent->d_name);
                            char *child = bc_join_cpath(cur.path, ent->d_name, nlen);
                            if (!child) continue;
                            int is_tcc = 0;
                            if (bc_should_skip_child_dir(child, ent->d_name, nlen, home_buf, home_len, flags, &is_tcc)) {
                                if (is_tcc) out->skipped_denied++;
                                free(child);
                                continue;
                            }
                            if (bc_stack_push(&stack, child, cur.depth + 1u) != 0) {
                                out->truncated = 1;
                                break;
                            }
                        }
                    } else if (S_ISREG(st.st_mode)) {
                        uint64_t logical = st.st_size > 0 ? (uint64_t)st.st_size : 0ULL;
                        uint64_t alloc = (uint64_t)st.st_blocks * 512ULL;
                        int dataless = ((st.st_flags & SF_DATALESS) != 0) || (alloc == 0 && logical > 0);
                        int dup_hardlink = (st.st_nlink > 1 && st.st_ino != 0 && bc_inodeset_seen_or_insert(&seen_inodes, (uint64_t)st.st_ino));
                        if (!dataless && !dup_hardlink) out->allocated_bytes += alloc;
                        if (!dup_hardlink) out->logical_bytes += logical;
                        out->file_count++;
                    } else {
                        out->file_count++;
                    }
                }
                closedir(d);
                dirfd = -1;
            }
        }

        if (dirfd >= 0) close(dirfd);
        free(cur.path);
    }

    bc_inodeset_free(&seen_inodes);
    bc_stack_free(&stack);
    free(bulk_buf);
    return 0;
}

int32_t bc_collect_files(
    const uint8_t *root_ptr,
    size_t root_len,
    uint64_t min_bytes,
    uint64_t max_entries,
    uint32_t max_depth,
    uint64_t expected_gen,
    uint32_t flags,
    uint8_t *out_buf,
    size_t out_cap,
    uint64_t *out_skipped_denied
) {
    if (out_skipped_denied) *out_skipped_denied = 0;
    if (!out_buf || out_cap == 0) return -1;

    char cpath[2048];
    if (bc_to_cpath(root_ptr, root_len, cpath, sizeof(cpath)) != 0) return -1;

    struct stat root_st;
    if (lstat(cpath, &root_st) != 0) {
        if ((errno == EACCES || errno == EPERM) && out_skipped_denied) {
            *out_skipped_denied = 1;
            return 0;
        }
        return -1;
    }
    if (!S_ISDIR(root_st.st_mode)) return 0;

    char home_buf[1024];
    bc_get_home_cstr(home_buf, sizeof(home_buf));
    size_t home_len = strlen(home_buf);

    uint8_t *bulk_buf = (uint8_t *)malloc(65536);
    if (!bulk_buf) return -1;

    BcDirStack stack = {0};
    char *root_dup = strdup(cpath);
    if (bc_stack_push(&stack, root_dup, 0u) != 0) {
        free(bulk_buf);
        return -1;
    }

    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    al.dirattr = ATTR_DIR_MOUNTSTATUS;
    al.fileattr = ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH;

    size_t pos = 0;
    uint64_t visited = 0;
    uint64_t denied = 0;
    int include_installers = (flags & BC_SCAN_INCLUDE_INSTALLERS) != 0;

    while (stack.len > 0) {
        if (bc_is_gen_cancelled(expected_gen) || visited >= max_entries) {
            break;
        }

        BcDirStackItem cur = stack.items[--stack.len];
        int dirfd = open(cur.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK);
        if (dirfd < 0) {
            if (errno == EACCES || errno == EPERM) denied++;
            free(cur.path);
            continue;
        }

        if (cur.depth > 0) {
            struct statfs sfs;
            if (fstatfs(dirfd, &sfs) == 0 && (sfs.f_flags & MNT_LOCAL) == 0) {
                close(dirfd);
                free(cur.path);
                continue;
            }
        }

        int out_full = 0;
        int use_fallback = 0;
        for (;;) {
            if (bc_is_gen_cancelled(expected_gen) || visited >= max_entries || out_full) {
                break;
            }
            int retcount = getattrlistbulk(dirfd, &al, bulk_buf, 65536, 0);
            if (retcount < 0) {
                if (errno == EACCES || errno == EPERM) {
                    denied++;
                } else if (errno == ENOTSUP || errno == EINVAL) {
                    use_fallback = 1;
                }
                break;
            }
            if (retcount == 0) break;

            const uint8_t *entry_start = bulk_buf;
            const uint8_t *buf_end = bulk_buf + 65536;

            for (int i = 0; i < retcount; ++i) {
                if (visited >= max_entries || out_full) break;
                if (entry_start + sizeof(uint32_t) + sizeof(attribute_set_t) > buf_end) break;

                uint32_t entry_len = 0;
                memcpy(&entry_len, entry_start, sizeof(entry_len));
                if (entry_len < sizeof(uint32_t) + sizeof(attribute_set_t) || entry_start + entry_len > buf_end) break;

                const uint8_t *entry_end = entry_start + entry_len;
                const uint8_t *field = entry_start + sizeof(uint32_t);
                entry_start += entry_len;

                attribute_set_t ret;
                memcpy(&ret, field, sizeof(ret));
                field += sizeof(ret);

                if (ret.commonattr & ATTR_CMN_ERROR) {
                    if (field + sizeof(uint32_t) > entry_end) continue;
                    uint32_t entry_err = 0;
                    memcpy(&entry_err, field, sizeof(entry_err));
                    field += sizeof(uint32_t);
                    if (entry_err != 0) {
                        if (entry_err == EACCES || entry_err == EPERM) denied++;
                        continue;
                    }
                }

                const char *name = NULL;
                size_t name_len = 0;
                if (ret.commonattr & ATTR_CMN_NAME) {
                    if (field + sizeof(attrreference_t) > entry_end) continue;
                    const uint8_t *name_field = field;
                    attrreference_t nref;
                    memcpy(&nref, field, sizeof(nref));
                    field += sizeof(attrreference_t);
                    if (nref.attr_dataoffset >= 0 && nref.attr_length > 0) {
                        const uint8_t *nptr = name_field + nref.attr_dataoffset;
                        if (nptr >= entry_end - entry_len && nptr + nref.attr_length <= entry_end) {
                            name = (const char *)nptr;
                            name_len = strnlen(name, (size_t)nref.attr_length);
                        }
                    }
                }

                fsobj_type_t obj_type = VNON;
                if (ret.commonattr & ATTR_CMN_OBJTYPE) {
                    if (field + sizeof(obj_type) > entry_end) continue;
                    memcpy(&obj_type, field, sizeof(obj_type));
                    field += sizeof(obj_type);
                }

                struct timespec mtime = {0, 0};
                if (ret.commonattr & ATTR_CMN_MODTIME) {
                    if (field + sizeof(mtime) > entry_end) continue;
                    memcpy(&mtime, field, sizeof(mtime));
                    field += sizeof(mtime);
                }

                uint32_t cmn_flags = 0;
                if (ret.commonattr & ATTR_CMN_FLAGS) {
                    if (field + sizeof(cmn_flags) > entry_end) continue;
                    memcpy(&cmn_flags, field, sizeof(cmn_flags));
                    field += sizeof(cmn_flags);
                }

                uint64_t file_id = 0;
                if (ret.commonattr & ATTR_CMN_FILEID) {
                    if (field + sizeof(file_id) > entry_end) continue;
                    memcpy(&file_id, field, sizeof(file_id));
                    field += sizeof(file_id);
                }

                uint32_t mnt_status = 0;
                if (ret.dirattr & ATTR_DIR_MOUNTSTATUS) {
                    if (field + sizeof(mnt_status) > entry_end) continue;
                    memcpy(&mnt_status, field, sizeof(mnt_status));
                    field += sizeof(mnt_status);
                }

                off_t alloc_size = 0;
                int has_alloc = 0;
                if (ret.fileattr & ATTR_FILE_ALLOCSIZE) {
                    if (field + sizeof(alloc_size) > entry_end) continue;
                    memcpy(&alloc_size, field, sizeof(alloc_size));
                    field += sizeof(alloc_size);
                    has_alloc = 1;
                }

                off_t data_len = 0;
                if (ret.fileattr & ATTR_FILE_DATALENGTH) {
                    if (field + sizeof(data_len) > entry_end) continue;
                    memcpy(&data_len, field, sizeof(data_len));
                    field += sizeof(data_len);
                }

                if (!name || name_len == 0) continue;
                if ((name_len == 1 && name[0] == '.') || (name_len == 2 && name[0] == '.' && name[1] == '.')) continue;

                visited++;

                if (obj_type == VDIR) {
                    if ((mnt_status & (DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER)) != 0) continue;
                    if (cur.depth < max_depth) {
                        char *child = bc_join_cpath(cur.path, name, name_len);
                        if (!child) continue;
                        int is_tcc = 0;
                        if (bc_should_skip_child_dir(child, name, name_len, home_buf, home_len, flags, &is_tcc)) {
                            if (is_tcc) denied++;
                            free(child);
                            continue;
                        }
                        if (bc_stack_push(&stack, child, cur.depth + 1u) != 0) {
                            break;
                        }
                    }
                } else if (obj_type == VREG) {
                    uint64_t logical = data_len > 0 ? (uint64_t)data_len : 0ULL;
                    uint64_t alloc = (has_alloc && alloc_size > 0) ? (uint64_t)alloc_size : (has_alloc ? 0ULL : logical);
                    int dataless = ((cmn_flags & SF_DATALESS) != 0) || (alloc == 0 && logical > 0);
                    if (dataless || alloc == 0) continue;

                    int is_match = (logical >= min_bytes) || (include_installers && logical >= 1ULL && bc_is_installer_cstr(name, name_len));
                    if (!is_match) continue;

                    char *child = bc_join_cpath(cur.path, name, name_len);
                    if (!child) continue;
                    char numbuf[128];
                    uint64_t mtime_secs = mtime.tv_sec > 0 ? (uint64_t)mtime.tv_sec : 0ULL;
                    snprintf(
                        numbuf,
                        sizeof(numbuf),
                        "%llu\t%llu\t%llu\t%llu\t",
                        (unsigned long long)alloc,
                        (unsigned long long)logical,
                        (unsigned long long)mtime_secs,
                        (unsigned long long)file_id
                    );
                    size_t child_len = strlen(child);
                    size_t needed = strlen(numbuf) + name_len + 1 + child_len + 1;
                    if (pos + needed > out_cap) {
                        free(child);
                        out_full = 1;
                        break;
                    }
                    bc_append_raw(out_buf, out_cap, &pos, numbuf);
                    bc_append_sanitized(out_buf, out_cap, &pos, name);
                    bc_append_byte(out_buf, out_cap, &pos, '\t');
                    bc_append_sanitized(out_buf, out_cap, &pos, child);
                    bc_append_byte(out_buf, out_cap, &pos, '\n');
                    free(child);
                }
            }
        }

        if (use_fallback && !out_full) {
            DIR *d = fdopendir(dirfd);
            if (d) {
                struct dirent *ent = NULL;
                while ((ent = readdir(d)) != NULL) {
                    if (bc_is_gen_cancelled(expected_gen) || visited >= max_entries || out_full) break;
                    if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
                    visited++;
                    struct stat st;
                    if (fstatat(dirfd, ent->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
                        if (errno == EACCES || errno == EPERM) denied++;
                        continue;
                    }
                    size_t nlen = strlen(ent->d_name);
                    if (S_ISDIR(st.st_mode)) {
                        if (cur.depth < max_depth) {
                            char *child = bc_join_cpath(cur.path, ent->d_name, nlen);
                            if (!child) continue;
                            int is_tcc = 0;
                            if (bc_should_skip_child_dir(child, ent->d_name, nlen, home_buf, home_len, flags, &is_tcc)) {
                                if (is_tcc) denied++;
                                free(child);
                                continue;
                            }
                            if (bc_stack_push(&stack, child, cur.depth + 1u) != 0) break;
                        }
                    } else if (S_ISREG(st.st_mode)) {
                        uint64_t logical = st.st_size > 0 ? (uint64_t)st.st_size : 0ULL;
                        uint64_t alloc = (uint64_t)st.st_blocks * 512ULL;
                        int dataless = ((st.st_flags & SF_DATALESS) != 0) || (alloc == 0 && logical > 0);
                        if (dataless || alloc == 0) continue;
                        int is_match = (logical >= min_bytes) || (include_installers && logical >= 1ULL && bc_is_installer_cstr(ent->d_name, nlen));
                        if (!is_match) continue;
                        char *child = bc_join_cpath(cur.path, ent->d_name, nlen);
                        if (!child) continue;
                        char numbuf[128];
                        uint64_t mtime_secs = st.st_mtimespec.tv_sec > 0 ? (uint64_t)st.st_mtimespec.tv_sec : 0ULL;
                        snprintf(
                            numbuf,
                            sizeof(numbuf),
                            "%llu\t%llu\t%llu\t%llu\t",
                            (unsigned long long)alloc,
                            (unsigned long long)logical,
                            (unsigned long long)mtime_secs,
                            (unsigned long long)st.st_ino
                        );
                        size_t child_len = strlen(child);
                        size_t needed = strlen(numbuf) + nlen + 1 + child_len + 1;
                        if (pos + needed > out_cap) {
                            free(child);
                            out_full = 1;
                            break;
                        }
                        bc_append_raw(out_buf, out_cap, &pos, numbuf);
                        bc_append_sanitized(out_buf, out_cap, &pos, ent->d_name);
                        bc_append_byte(out_buf, out_cap, &pos, '\t');
                        bc_append_sanitized(out_buf, out_cap, &pos, child);
                        bc_append_byte(out_buf, out_cap, &pos, '\n');
                        free(child);
                    }
                }
                closedir(d);
                dirfd = -1;
            }
        }

        if (dirfd >= 0) close(dirfd);
        free(cur.path);
        if (out_full) break;
    }

    if (out_skipped_denied) *out_skipped_denied = denied;
    bc_stack_free(&stack);
    free(bulk_buf);
    return (int32_t)pos;
}
