// Native macOS bridge for Blood Clean.
// Uses Blood's native slice ABI: `[u8]` -> `(const uint8_t *ptr, size_t len)`,
// `mut [u8]` -> `(uint8_t *ptr, size_t cap)`, and `mut T` -> `T *`.

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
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
    double cpu_user_pct;
    double cpu_sys_pct;
    double cpu_idle_pct;
    uint32_t cpu_cores;
    uint32_t thermal_state;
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

int32_t bc_open_full_disk_access_settings(void) {
    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"];
        if (!url) return -1;
        BOOL ok = [[NSWorkspace sharedWorkspace] openURL:url];
        return ok ? 0 : -1;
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

    @autoreleasepool {
        uint64_t mem_total = 0;
        size_t sz = sizeof(mem_total);
        if (sysctlbyname("hw.memsize", &mem_total, &sz, NULL, 0) == 0) {
            out->mem_total = mem_total;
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
        || bc_ends_with_ci(name, len, ".app")
        || bc_ends_with_ci(name, len, ".framework")
        || bc_ends_with_ci(name, len, ".xcodeproj")
        || bc_ends_with_ci(name, len, ".xcarchive")
        || bc_ends_with_ci(name, len, ".vmwarevm")
        || bc_ends_with_ci(name, len, ".utm");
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
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS;
    al.dirattr = ATTR_DIR_MOUNTSTATUS;
    al.fileattr = ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH;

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
                    if (!dataless) {
                        out->allocated_bytes += alloc;
                    }
                    out->logical_bytes += logical;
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
                        if (!dataless) out->allocated_bytes += alloc;
                        out->logical_bytes += logical;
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
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FLAGS;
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
        for (;;) {
            if (bc_is_gen_cancelled(expected_gen) || visited >= max_entries || out_full) {
                break;
            }
            int retcount = getattrlistbulk(dirfd, &al, bulk_buf, 65536, 0);
            if (retcount < 0) {
                if (errno == EACCES || errno == EPERM) denied++;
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
                    char numbuf[96];
                    uint64_t mtime_secs = mtime.tv_sec > 0 ? (uint64_t)mtime.tv_sec : 0ULL;
                    snprintf(
                        numbuf,
                        sizeof(numbuf),
                        "%llu\t%llu\t%llu\t",
                        (unsigned long long)alloc,
                        (unsigned long long)logical,
                        (unsigned long long)mtime_secs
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

        close(dirfd);
        free(cur.path);
        if (out_full) break;
    }

    if (out_skipped_denied) *out_skipped_denied = denied;
    bc_stack_free(&stack);
    free(bulk_buf);
    return (int32_t)pos;
}
