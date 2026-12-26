#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <unistd.h>

#include <erl_nif.h>

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#endif

/* ---------------- Term Helpers ---------------- */

static ERL_NIF_TERM make_bin_len(ErlNifEnv *env, const char *s, size_t len) {
    ERL_NIF_TERM term;
    unsigned char *dst = enif_make_new_binary(env, len, &term);
    if (dst && len > 0) {
        memcpy(dst, s, len);
    }
    return term;
}

static ERL_NIF_TERM make_bin(ErlNifEnv *env, const char *s) {
    return make_bin_len(env, s, strlen(s));
}

static void map_put(ErlNifEnv *env, ERL_NIF_TERM *map, const char *key, ERL_NIF_TERM val) {
    ERL_NIF_TERM k = enif_make_atom(env, key);
    ERL_NIF_TERM next;
    if (enif_make_map_put(env, *map, k, val, &next)) {
        *map = next;
    }
}

static void map_put_bin_key(ErlNifEnv *env, ERL_NIF_TERM *map, const char *key, ERL_NIF_TERM val) {
    ERL_NIF_TERM k = make_bin(env, key);
    ERL_NIF_TERM next;
    if (enif_make_map_put(env, *map, k, val, &next)) {
        *map = next;
    }
}

static ERL_NIF_TERM make_host_arch(ErlNifEnv *env) {
#if defined(__aarch64__) || defined(_M_ARM64)
    return enif_make_atom(env, "aarch64");
#elif defined(__x86_64__) || defined(_M_X64)
    return enif_make_atom(env, "x86_64");
#elif defined(__riscv) && (__riscv_xlen == 64)
    return enif_make_atom(env, "riscv64");
#elif defined(__riscv) && (__riscv_xlen == 32)
    return enif_make_atom(env, "riscv32");
#elif defined(__arm__)
    return enif_make_atom(env, "arm");
#elif defined(__i386__)
    return enif_make_atom(env, "x86");
#else
    return enif_make_atom(env, "unknown");
#endif
}

static ERL_NIF_TERM make_host_os(ErlNifEnv *env) {
#if defined(__APPLE__)
    return enif_make_atom(env, "macos");
#elif defined(__linux__)
    return enif_make_atom(env, "linux");
#elif defined(__FreeBSD__)
    return enif_make_atom(env, "freebsd");
#else
    return enif_make_atom(env, "unknown");
#endif
}

static void add_kernel_release(ErlNifEnv *env, ERL_NIF_TERM *root) {
    struct utsname uts;
    if (uname(&uts) == 0 && uts.release[0] != '\0') {
        map_put(env, root, "kernel_release", make_bin(env, uts.release));
    }
}

/* ---------------- Strict Known NPU Hardware Allowlists ---------------- */

static int is_known_npu_usb(uint16_t vid, uint16_t pid) {
    /* Google Coral USB Accelerator (Global Unichip bootloader + Google runtime) */
    if (vid == 0x1a6eu && pid == 0x089au) return 1;
    if (vid == 0x18d1u && pid == 0x9302u) return 1;
    /* Intel Movidius Myriad 2 / Myriad X (NCS1/NCS2 bootloader + runtime) */
    if (vid == 0x03e7u && (pid == 0x2150u || pid == 0x2485u || pid == 0xf63bu)) return 1;
    /* Rockchip RK1808 AI Compute Stick */
    if (vid == 0x2207u && pid == 0x1808u) return 1;
    return 0;
}

static int is_known_npu_pci(uint16_t vid, uint16_t did, uint16_t sdid) {
    /* Hailo-8 / Hailo-8L / Hailo-10H / Hailo-15L / Mars */
    if (vid == 0x1e60u && (did == 0x2864u || did == 0x45c4u || did == 0x43a2u || did == 0x26a2u)) return 1;
    /* Google Coral PCIe / M.2 Edge TPU */
    if (vid == 0x1ac1u && did == 0x089au) return 1;
    /* Google Cloud TPU v2/v3 (0x0027 + subsys 0x004e/0x004f), v4, v5p, v5e, v6e, 7x */
    if (vid == 0x1ae0u) {
        if (did == 0x0027u && (sdid == 0x004eu || sdid == 0x004fu)) return 1;
        if (did == 0x005eu || did == 0x0062u || did == 0x0063u ||
            did == 0x006fu || did == 0x0076u) return 1;
    }
    /* Intel integrated NPU (MTL/LNL/ARL/PTL/WCL/NVL) */
    if (vid == 0x8086u && (did == 0x7d1du || did == 0x643eu || did == 0xad1du ||
                           did == 0xb03eu || did == 0xfd3eu || did == 0xd71du)) return 1;
    /* AMD Ryzen AI XDNA / XDNA 2 / AIE4 NPU */
    if (vid == 0x1022u && (did == 0x1502u || did == 0x17f0u || did == 0x17f2u ||
                           did == 0x17f3u || did == 0x1b0bu || did == 0x1b0cu)) return 1;
    /* Qualcomm Cloud AI 80 / 100 / 200 */
    if (vid == 0x17cbu && (did == 0xa080u || did == 0xa100u || did == 0xa110u || did == 0xa111u)) return 1;
    /* MemryX MX3 M.2 / PCIe */
    if (vid == 0x1fe9u && (did == 0x0100u || did == 0x0101u)) return 1;
    /* Axelera Metis / Europa */
    if (vid == 0x1f9du && (did == 0x1100u || did == 0x11aau || did == 0x0001u)) return 1;
    /* Habana Goya / Gaudi / Gaudi 2 / Gaudi 3 */
    if (vid == 0x1da3u && (did == 0x0001u || did == 0x1000u || did == 0x1010u || did == 0x1020u ||
                           did == 0x1060u || did == 0x1061u || did == 0x1062u || did == 0x1063u)) return 1;
    /* Tenstorrent Grayskull / Wormhole / Blackhole */
    if (vid == 0x1e52u && (did == 0xfacau || did == 0x401eu || did == 0xb140u)) return 1;
    /* Rockchip RK1808 PCIe NPU accelerator card (never 1d87:3588 which is the RK3588 PCIe root port) */
    if (vid == 0x1d87u && did == 0x1808u) return 1;
    return 0;
}

/* ---------------- macOS Probe (IOKit Registry) ---------------- */

#if defined(__APPLE__)

static int cf_to_u64(CFTypeRef ref, uint64_t *out) {
    if (!ref) return 0;
    CFTypeID tid = CFGetTypeID(ref);
    if (tid == CFNumberGetTypeID()) {
        int64_t val = 0;
        if (!CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, &val)) {
            return 0;
        }
        if (val >= 0) {
            *out = (uint64_t)val;
            return 1;
        }
        CFNumberType ntype = CFNumberGetType((CFNumberRef)ref);
        if (ntype == kCFNumberSInt32Type || ntype == kCFNumberIntType) {
            *out = (uint64_t)(uint32_t)(int32_t)val;
            return 1;
        }
        if (ntype == kCFNumberSInt16Type || ntype == kCFNumberShortType) {
            *out = (uint64_t)(uint16_t)(int16_t)val;
            return 1;
        }
        if (ntype == kCFNumberSInt8Type || ntype == kCFNumberCharType) {
            *out = (uint64_t)(uint8_t)(int8_t)val;
            return 1;
        }
        return 0;
    }
    if (tid == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)ref);
        const UInt8 *p = CFDataGetBytePtr((CFDataRef)ref);
        if (!p) return 0;
        if (len == 1) {
            *out = (uint64_t)p[0];
            return 1;
        }
        if (len == 2) {
            *out = (uint64_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
            return 1;
        }
        if (len == 3) {
            uint32_t v = (uint32_t)p[0]
                | ((uint32_t)p[1] << 8)
                | ((uint32_t)p[2] << 16);
            *out = (uint64_t)v;
            return 1;
        }
        if (len == 4) {
            uint32_t v = (uint32_t)p[0]
                | ((uint32_t)p[1] << 8)
                | ((uint32_t)p[2] << 16)
                | ((uint32_t)p[3] << 24);
            *out = (uint64_t)v;
            return 1;
        }
        if (len == 8) {
            uint64_t v = 0;
            for (int i = 0; i < 8; i++) v |= ((uint64_t)p[i] << (i * 8));
            *out = v;
            return 1;
        }
    }
    return 0;
}

static int cf_to_bool(CFTypeRef ref, int *out) {
    if (!ref) return 0;
    if (CFGetTypeID(ref) == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)ref) ? 1 : 0;
        return 1;
    }
    return 0;
}

static int cf_to_str(CFTypeRef ref, char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
    if (!ref) return 0;
    CFTypeID tid = CFGetTypeID(ref);
    if (tid == CFStringGetTypeID()) {
        if (CFStringGetCString((CFStringRef)ref, buf, (CFIndex)cap, kCFStringEncodingUTF8)) {
            return strlen(buf) > 0;
        }
        buf[0] = '\0';
        return 0;
    }
    if (tid == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)ref);
        const UInt8 *p = CFDataGetBytePtr((CFDataRef)ref);
        if (!p || len <= 0) return 0;
        size_t n = (size_t)len;
        if (n >= cap) n = cap - 1;
        memcpy(buf, p, n);
        buf[n] = '\0';
        while (n > 0 && buf[n - 1] == '\0') n--;
        if (n == 0 || buf[0] == '\0') {
            buf[0] = '\0';
            return 0;
        }
        return 1;
    }
    return 0;
}

static int parse_pmgr_voltage_table_data(CFTypeRef ref, uint64_t *out_min_khz, uint64_t *out_max_khz) {
    if (!ref || CFGetTypeID(ref) != CFDataGetTypeID()) return 0;
    CFIndex len = CFDataGetLength((CFDataRef)ref);
    if (len < 8 || len > 4096 || (len % 8) != 0) return 0;
    const UInt8 *p = CFDataGetBytePtr((CFDataRef)ref);
    if (!p) return 0;

    size_t entries = (size_t)len / 8;
    int seen_any = 0;
    int unit_hz = -1;
    uint32_t prev_raw = 0;
    uint64_t min_khz = 0;
    uint64_t max_khz = 0;

    for (size_t i = 0; i < entries; i++) {
        const UInt8 *rec = p + i * 8;
        uint32_t raw_val = (uint32_t)rec[0]
            | ((uint32_t)rec[1] << 8)
            | ((uint32_t)rec[2] << 16)
            | ((uint32_t)rec[3] << 24);
        if (raw_val <= 1u) continue;
        int entry_unit = -1;
        if (raw_val >= 50000000u) {
            entry_unit = 1; /* Hz */
        } else if (raw_val >= 50000u && raw_val <= 20000000u) {
            entry_unit = 0; /* kHz */
        } else {
            return 0;
        }
        if (unit_hz < 0) unit_hz = entry_unit;
        else if (unit_hz != entry_unit) return 0;
        if (seen_any && raw_val < prev_raw) return 0;
        prev_raw = raw_val;
        uint64_t khz = unit_hz ? ((uint64_t)raw_val / 1000ULL) : (uint64_t)raw_val;
        if (!seen_any) {
            min_khz = khz;
            seen_any = 1;
        }
        max_khz = khz;
    }

    if (!seen_any || min_khz == 0 || max_khz < min_khz) return 0;
    *out_min_khz = min_khz;
    *out_max_khz = max_khz;
    return 1;
}

static int probe_macos_pmgr_ane_freq(
    uint64_t *out_min_khz,
    uint64_t *out_max_khz,
    char *out_source,
    size_t source_cap
) {
    CFMutableDictionaryRef matching = IOServiceNameMatching("pmgr");
    if (!matching) return 0;
    io_object_t pmgr = IOServiceGetMatchingService(MACH_PORT_NULL, matching);
    if (!pmgr) return 0;

    int found = 0;
    CFTypeRef pd_ref = IORegistryEntryCreateCFProperty(pmgr, CFSTR("perf-domains"), kCFAllocatorDefault, 0);
    if (pd_ref && CFGetTypeID(pd_ref) == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)pd_ref);
        const UInt8 *p = CFDataGetBytePtr((CFDataRef)pd_ref);
        if (p && len >= 28 && len <= 4096 && (len % 28) == 0) {
            size_t cnt = (size_t)len / 28;
            for (size_t i = 0; i < cnt; i++) {
                const UInt8 *rec = p + i * 28;
                unsigned int vs_idx = (unsigned int)rec[0];
                char dname[17];
                memcpy(dname, rec + 12, 16);
                dname[16] = '\0';
                if (strncmp(dname, "ANE", 3) != 0) continue;

                const char *suffixes[2] = {"", "-sram"};
                for (int s = 0; s < 2 && !found; s++) {
                    char key_buf[48];
                    snprintf(key_buf, sizeof(key_buf), "voltage-states%u%s", vs_idx, suffixes[s]);
                    CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, key_buf, kCFStringEncodingASCII);
                    if (!key) continue;
                    CFTypeRef vref = IORegistryEntryCreateCFProperty(pmgr, key, kCFAllocatorDefault, 0);
                    CFRelease(key);
                    if (!vref) continue;
                    if (parse_pmgr_voltage_table_data(vref, out_min_khz, out_max_khz)) {
                        snprintf(out_source, source_cap, "%s", key_buf);
                        found = 1;
                    }
                    CFRelease(vref);
                }
                if (found) break;
            }
        }
    }
    if (pd_ref) CFRelease(pd_ref);
    IOObjectRelease(pmgr);
    return found;
}

static int copy_iokit_service_path(
    io_registry_entry_t entry,
    ErlNifEnv *env,
    ERL_NIF_TERM *out_term,
    char *last_seg_out,
    size_t last_seg_cap
) {
    CFStringRef path_ref = IORegistryEntryCopyPath(entry, kIOServicePlane);
    if (!path_ref) return 0;

    CFIndex max_size = CFStringGetMaximumSizeForEncoding(
        CFStringGetLength(path_ref), kCFStringEncodingUTF8
    ) + 1;
    if (max_size <= 1) {
        CFRelease(path_ref);
        return 0;
    }
    char *buf = (char *)enif_alloc((size_t)max_size);
    if (!buf) {
        CFRelease(path_ref);
        return 0;
    }
    int ok = 0;
    if (CFStringGetCString(path_ref, buf, max_size, kCFStringEncodingUTF8) && buf[0] != '\0') {
        *out_term = make_bin(env, buf);
        if (last_seg_out && last_seg_cap > 0) {
            const char *slash = strrchr(buf, '/');
            if (slash && slash[1] != '\0') {
                snprintf(last_seg_out, last_seg_cap, "%s", slash + 1);
            } else {
                last_seg_out[0] = '\0';
            }
        }
        ok = 1;
    }
    enif_free(buf);
    CFRelease(path_ref);
    return ok;
}

static void probe_macos_ane(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    CFMutableDictionaryRef matching = IOServiceMatching("H11ANEIn");
    if (!matching) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_ane_probe_failed"), *warnings_list);
        *complete = 0;
        return;
    }

    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, matching, &iter) != KERN_SUCCESS) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_ane_probe_failed"), *warnings_list);
        *complete = 0;
        return;
    }
    if (iter == 0) {
        return;
    }

    uint64_t ane_min_khz = 0, ane_max_khz = 0;
    char freq_src[48] = "";
    int queried_pmgr = 0;
    int have_ane_freq = 0;

    io_object_t svc;
    while ((svc = IOIteratorNext(iter)) != 0) {
        if (!queried_pmgr) {
            have_ane_freq = probe_macos_pmgr_ane_freq(&ane_min_khz, &ane_max_khz, freq_src, sizeof(freq_src));
            queried_pmgr = 1;
        }
        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);

        ERL_NIF_TERM path_term;
        if (copy_iokit_service_path(svc, env, &path_term, NULL, 0)) {
            map_put(env, &dev, "id", path_term);
        } else {
            *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_path_unavailable"), *warnings_list);
            *complete = 0;
        }

        /* Prefer parent device name (e.g. "ane0") over service class name ("H11ANE"). */
        char name_buf[128] = "";
        io_registry_entry_t parent = 0;
        if (IORegistryEntryGetParentEntry(svc, kIOServicePlane, &parent) == KERN_SUCCESS && parent != 0) {
            CFTypeRef pname_ref = IORegistryEntryCreateCFProperty(parent, CFSTR("name"), kCFAllocatorDefault, 0);
            if (pname_ref) {
                cf_to_str(pname_ref, name_buf, sizeof(name_buf));
                CFRelease(pname_ref);
            }
            CFTypeRef compat_ref = IORegistryEntryCreateCFProperty(parent, CFSTR("compatible"), kCFAllocatorDefault, 0);
            char compat_buf[128] = "";
            if (compat_ref && cf_to_str(compat_ref, compat_buf, sizeof(compat_buf))) {
                map_put_bin_key(env, &details, "dt.compatible", make_bin(env, compat_buf));
            }
            if (compat_ref) CFRelease(compat_ref);
            IOObjectRelease(parent);
        }
        if (name_buf[0] == '\0') {
            io_name_t io_name = "";
            if (IORegistryEntryGetName(svc, io_name) == KERN_SUCCESS && io_name[0] != '\0') {
                snprintf(name_buf, sizeof(name_buf), "%s", io_name);
            } else {
                snprintf(name_buf, sizeof(name_buf), "ane");
            }
        }
        map_put(env, &dev, "name", make_bin(env, name_buf));
        map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put_bin_key(env, &details, "iokit.class", make_bin(env, "H11ANEIn"));

        char sbuf[256] = "";
        CFTypeRef drv_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("CFBundleIdentifier"), kCFAllocatorDefault, 0);
        if (drv_ref && cf_to_str(drv_ref, sbuf, sizeof(sbuf))) {
            map_put(env, &dev, "driver", make_bin(env, sbuf));
        }
        if (drv_ref) CFRelease(drv_ref);

        CFTypeRef match_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("IONameMatched"), kCFAllocatorDefault, 0);
        if (match_ref && cf_to_str(match_ref, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "iokit.name_matched", make_bin(env, sbuf));
        }
        if (match_ref) CFRelease(match_ref);

        int fw_loaded = 0;
        CFTypeRef fw_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("FirmwareLoaded"), kCFAllocatorDefault, 0);
        if (fw_ref && cf_to_bool(fw_ref, &fw_loaded)) {
            map_put(env, &dev, "state", enif_make_atom(env, fw_loaded ? "ready" : "needs_firmware"));
        } else {
            map_put(env, &dev, "state", enif_make_atom(env, "unknown"));
        }
        if (fw_ref) CFRelease(fw_ref);

        CFTypeRef props_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("DeviceProperties"), kCFAllocatorDefault, 0);
        if (props_ref && CFGetTypeID(props_ref) == CFDictionaryGetTypeID()) {
            CFDictionaryRef dict = (CFDictionaryRef)props_ref;
            uint64_t uv = 0;
            CFTypeRef v;

            v = CFDictionaryGetValue(dict, CFSTR("ANEDevicePropertyNumANECores"));
            if (v && cf_to_u64(v, &uv) && uv > 0) {
                map_put(env, &dev, "cores", enif_make_uint64(env, uv));
            }
            v = CFDictionaryGetValue(dict, CFSTR("ANEDevicePropertyTypeANEArchitectureTypeStr"));
            if (v && cf_to_str(v, sbuf, sizeof(sbuf))) {
                map_put(env, &dev, "architecture", make_bin(env, sbuf));
            }
            v = CFDictionaryGetValue(dict, CFSTR("ANEDevicePropertyANEVersion"));
            if (v && cf_to_u64(v, &uv)) {
                map_put_bin_key(env, &details, "iokit.ane_version", enif_make_uint64(env, uv));
            }
            v = CFDictionaryGetValue(dict, CFSTR("ANEDevicePropertyANEMinorVersion"));
            if (v && cf_to_u64(v, &uv)) {
                map_put_bin_key(env, &details, "iokit.ane_minor_version", enif_make_uint64(env, uv));
            }
            v = CFDictionaryGetValue(dict, CFSTR("ANEDevicePropertyANEHWBoardType"));
            if (v && cf_to_u64(v, &uv)) {
                map_put_bin_key(env, &details, "iokit.hw_board_type", enif_make_uint64(env, uv));
            }
            v = CFDictionaryGetValue(dict, CFSTR("ANEDevicePropertyANEHWBoardSubType"));
            if (v && cf_to_u64(v, &uv)) {
                map_put_bin_key(env, &details, "iokit.hw_board_subtype", enif_make_uint64(env, uv));
            }
            v = CFDictionaryGetValue(dict, CFSTR("ANEDevicePropertyBondedModeSupported"));
            if (v && cf_to_u64(v, &uv)) {
                map_put_bin_key(env, &details, "iokit.bonded_mode_supported",
                                enif_make_atom(env, uv != 0 ? "true" : "false"));
            }
        }
        if (props_ref) CFRelease(props_ref);

        if (have_ane_freq) {
            map_put(env, &dev, "min_freq_khz", enif_make_uint64(env, ane_min_khz));
            map_put(env, &dev, "max_freq_khz", enif_make_uint64(env, ane_max_khz));
            map_put_bin_key(env, &details, "pmgr.freq_source", make_bin(env, freq_src));
        }

        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
        IOObjectRelease(svc);
    }
    if (!IOIteratorIsValid(iter)) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_registry_changed"), *warnings_list);
        *complete = 0;
    }

    IOObjectRelease(iter);
}

static void probe_macos_usb(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
    if (!matching) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_usb_probe_failed"), *warnings_list);
        *complete = 0;
        return;
    }

    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, matching, &iter) != KERN_SUCCESS) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_usb_probe_failed"), *warnings_list);
        *complete = 0;
        return;
    }
    if (iter == 0) {
        return;
    }

    io_object_t svc;
    while ((svc = IOIteratorNext(iter)) != 0) {
        uint64_t vid = 0, pid = 0;
        CFTypeRef vref = IORegistryEntryCreateCFProperty(svc, CFSTR("idVendor"), kCFAllocatorDefault, 0);
        CFTypeRef pref = IORegistryEntryCreateCFProperty(svc, CFSTR("idProduct"), kCFAllocatorDefault, 0);
        int has_ids = (vref && cf_to_u64(vref, &vid) && pref && cf_to_u64(pref, &pid));
        if (vref) CFRelease(vref);
        if (pref) CFRelease(pref);

        if (!has_ids || !is_known_npu_usb((uint16_t)vid, (uint16_t)pid)) {
            IOObjectRelease(svc);
            continue;
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM usb = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);

        /* Use exact IOKit registry entry segment (e.g. "IOUSBHostDevice@10340000"). */
        ERL_NIF_TERM path_term;
        char name_buf[160] = "";
        if (copy_iokit_service_path(svc, env, &path_term, name_buf, sizeof(name_buf))) {
            map_put(env, &dev, "id", path_term);
        } else {
            *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_path_unavailable"), *warnings_list);
            *complete = 0;
        }
        if (name_buf[0] == '\0') {
            io_name_t io_name = "";
            if (IORegistryEntryGetName(svc, io_name) == KERN_SUCCESS && io_name[0] != '\0') {
                snprintf(name_buf, sizeof(name_buf), "%s", io_name);
            } else {
                snprintf(name_buf, sizeof(name_buf), "IOUSBHostDevice");
            }
        }
        map_put(env, &dev, "name", make_bin(env, name_buf));
        map_put(env, &dev, "bus", enif_make_atom(env, "usb"));
        map_put(env, &dev, "phase", enif_make_uint(env, 2));
        map_put_bin_key(env, &details, "iokit.class", make_bin(env, "IOUSBHostDevice"));

        map_put(env, &usb, "vendor_id", enif_make_uint64(env, vid));
        map_put(env, &usb, "product_id", enif_make_uint64(env, pid));

        uint64_t uv = 0;
        CFTypeRef ref;

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("bcdDevice"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &uv)) map_put(env, &usb, "bcd_device", enif_make_uint64(env, uv));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("bcdUSB"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &uv)) map_put(env, &usb, "bcd_usb", enif_make_uint64(env, uv));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("USB Address"), kCFAllocatorDefault, 0);
        if (!ref) ref = IORegistryEntryCreateCFProperty(svc, CFSTR("kUSBAddress"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &uv)) map_put(env, &usb, "device_address", enif_make_uint64(env, uv));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("locationID"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &uv)) map_put(env, &usb, "location_id", enif_make_uint64(env, uv));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("UsbLinkSpeed"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &uv) && uv > 0) {
            map_put(env, &usb, "speed_bps", enif_make_uint64(env, uv));
        }
        if (ref) CFRelease(ref);

        char sbuf[256] = "";
        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("USB Vendor Name"), kCFAllocatorDefault, 0);
        if (!ref) ref = IORegistryEntryCreateCFProperty(svc, CFSTR("kUSBVendorString"), kCFAllocatorDefault, 0);
        if (ref && cf_to_str(ref, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "usb.vendor_string", make_bin(env, sbuf));
        }
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("USB Product Name"), kCFAllocatorDefault, 0);
        if (!ref) ref = IORegistryEntryCreateCFProperty(svc, CFSTR("kUSBProductString"), kCFAllocatorDefault, 0);
        if (ref && cf_to_str(ref, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "usb.product_string", make_bin(env, sbuf));
        }
        if (ref) CFRelease(ref);

        map_put(env, &dev, "usb", usb);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
        IOObjectRelease(svc);
    }
    if (!IOIteratorIsValid(iter)) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_registry_changed"), *warnings_list);
        *complete = 0;
    }

    IOObjectRelease(iter);
}

static void probe_macos_pci(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOPCIDevice");
    if (!matching) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_pci_probe_failed"), *warnings_list);
        *complete = 0;
        return;
    }

    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, matching, &iter) != KERN_SUCCESS) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_pci_probe_failed"), *warnings_list);
        *complete = 0;
        return;
    }
    if (iter == 0) {
        return;
    }

    io_object_t svc;
    while ((svc = IOIteratorNext(iter)) != 0) {
        uint64_t vid = 0, did = 0, sdid = 0;
        CFTypeRef vref = IORegistryEntryCreateCFProperty(svc, CFSTR("vendor-id"), kCFAllocatorDefault, 0);
        CFTypeRef dref = IORegistryEntryCreateCFProperty(svc, CFSTR("device-id"), kCFAllocatorDefault, 0);
        CFTypeRef sdref = IORegistryEntryCreateCFProperty(svc, CFSTR("subsystem-id"), kCFAllocatorDefault, 0);
        int has_ids = (vref && cf_to_u64(vref, &vid) && dref && cf_to_u64(dref, &did));
        if (sdref) {
            (void)cf_to_u64(sdref, &sdid);
            CFRelease(sdref);
        }
        if (vref) CFRelease(vref);
        if (dref) CFRelease(dref);

        if (!has_ids || !is_known_npu_pci((uint16_t)vid, (uint16_t)did, (uint16_t)sdid)) {
            IOObjectRelease(svc);
            continue;
        }
        uint64_t pclass = 0;
        CFTypeRef cref = IORegistryEntryCreateCFProperty(svc, CFSTR("class-code"), kCFAllocatorDefault, 0);
        int is_bridge = (cref && cf_to_u64(cref, &pclass) && ((pclass >> 16) & 0xffu) == 0x06u);
        if (cref) CFRelease(cref);
        if (is_bridge) {
            IOObjectRelease(svc);
            continue;
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM pci = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);

        ERL_NIF_TERM path_term;
        if (copy_iokit_service_path(svc, env, &path_term, NULL, 0)) {
            map_put(env, &dev, "id", path_term);
        } else {
            *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_path_unavailable"), *warnings_list);
            *complete = 0;
        }

        io_name_t io_name = "";
        if (IORegistryEntryGetName(svc, io_name) == KERN_SUCCESS && io_name[0] != '\0') {
            map_put(env, &dev, "name", make_bin(env, io_name));
        } else {
            map_put(env, &dev, "name", make_bin(env, "IOPCIDevice"));
        }
        map_put(env, &dev, "bus", enif_make_atom(env, "pci"));
        map_put(env, &dev, "phase", enif_make_uint(env, 2));
        map_put_bin_key(env, &details, "iokit.class", make_bin(env, "IOPCIDevice"));

        map_put(env, &pci, "vendor_id", enif_make_uint64(env, vid & 0xffffu));
        map_put(env, &pci, "device_id", enif_make_uint64(env, did & 0xffffu));

        uint64_t uv = 0;
        CFTypeRef ref;
        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("subsystem-vendor-id"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &uv)) map_put(env, &pci, "subsystem_vendor_id", enif_make_uint64(env, uv & 0xffffu));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("subsystem-id"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &uv)) map_put(env, &pci, "subsystem_device_id", enif_make_uint64(env, uv & 0xffffu));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("revision-id"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &uv)) map_put(env, &pci, "revision", enif_make_uint64(env, uv & 0xffu));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("class-code"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &uv)) map_put(env, &pci, "pci_class", enif_make_uint64(env, uv & 0xffffffu));
        if (ref) CFRelease(ref);

        map_put(env, &dev, "pci", pci);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
        IOObjectRelease(svc);
    }
    if (!IOIteratorIsValid(iter)) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_registry_changed"), *warnings_list);
        *complete = 0;
    }

    IOObjectRelease(iter);
}

static ERL_NIF_TERM probe_macos(ErlNifEnv *env) {
    ERL_NIF_TERM root = enif_make_new_map(env);
    map_put(env, &root, "os", make_host_os(env));
    map_put(env, &root, "arch", make_host_arch(env));
    add_kernel_release(env, &root);

    ERL_NIF_TERM devices = enif_make_list(env, 0);
    ERL_NIF_TERM warnings = enif_make_list(env, 0);
    int complete = 1;

    probe_macos_ane(env, &devices, &warnings, &complete);
    probe_macos_usb(env, &devices, &warnings, &complete);
    probe_macos_pci(env, &devices, &warnings, &complete);

    ERL_NIF_TERM ordered_devices = devices;
    if (!enif_make_reverse_list(env, devices, &ordered_devices)) {
        ordered_devices = devices;
    }
    ERL_NIF_TERM ordered_warnings = warnings;
    if (!enif_make_reverse_list(env, warnings, &ordered_warnings)) {
        ordered_warnings = warnings;
    }

    map_put(env, &root, "complete", enif_make_atom(env, complete ? "true" : "false"));
    map_put(env, &root, "warnings", ordered_warnings);
    map_put(env, &root, "raw_devices", ordered_devices);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), root);
}

#endif /* __APPLE__ */

/* ---------------- Linux Probe (Safe Read-Only Sysfs Allowlist) ---------------- */

#if defined(__linux__)

static int copy_str_bounded(char *out, size_t cap, const char *src) {
    if (!out || !src || cap == 0) return 0;
    size_t len = strlen(src);
    if (len == 0 || len >= cap) return 0;
    memcpy(out, src, len + 1);
    return 1;
}

static int join_path(char *out, size_t cap, const char *a, const char *b) {
    if (!out || !a || !b || cap == 0) return 0;
    size_t alen = strlen(a);
    size_t blen = strlen(b);
    if (alen + blen + 1 > cap) return 0;
    memcpy(out, a, alen);
    memcpy(out + alen, b, blen + 1);
    return 1;
}

static int join_path3(char *out, size_t cap, const char *a, const char *b, const char *c) {
    if (!out || !a || !b || !c || cap == 0) return 0;
    size_t alen = strlen(a);
    size_t blen = strlen(b);
    size_t clen = strlen(c);
    if (alen + blen + clen + 1 > cap) return 0;
    memcpy(out, a, alen);
    memcpy(out + alen, b, blen);
    memcpy(out + alen + blen, c, clen + 1);
    return 1;
}

static int is_ascii_trim_byte(unsigned char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\0';
}

static int read_file_str_ex(const char *path, char *buf, size_t cap, int reject_truncated) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
    if (!path) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    size_t n = fread(buf, 1, cap - 1, f);
    int io_err = ferror(f);
    int truncated = 0;
    if (!io_err && reject_truncated && n == cap - 1) {
        int extra = fgetc(f);
        if (ferror(f)) {
            io_err = 1;
        } else if (extra != EOF) {
            truncated = 1;
        }
    }
    fclose(f);
    if (io_err || truncated || n == 0) {
        buf[0] = '\0';
        return 0;
    }
    buf[n] = '\0';
    while (n > 0 && is_ascii_trim_byte((unsigned char)buf[n - 1])) {
        buf[--n] = '\0';
    }
    size_t start = 0;
    while (start < n && is_ascii_trim_byte((unsigned char)buf[start])) {
        start++;
    }
    if (start > 0) {
        n -= start;
        memmove(buf, buf + start, n + 1);
    }
    if (n == 0 || memchr(buf, '\0', n) != NULL) {
        buf[0] = '\0';
        return 0;
    }
    return 1;
}

static int read_file_str(const char *path, char *buf, size_t cap) {
    return read_file_str_ex(path, buf, cap, 0);
}

static int parse_u64_str(const char *s, int base, uint64_t *out) {
    if (!s || !out || s[0] == '\0') return 0;
    const char *p = s;
    if (base == 16) {
        if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) {
            p += 2;
        }
        if (p[0] == '\0') return 0;
        for (const char *q = p; *q != '\0'; q++) {
            if (!isxdigit((unsigned char)*q)) return 0;
        }
    } else if (base == 10) {
        for (const char *q = p; *q != '\0'; q++) {
            if (!isdigit((unsigned char)*q)) return 0;
        }
    } else {
        return 0;
    }
    char *end = NULL;
    errno = 0;
    unsigned long long v = strtoull(p, &end, base);
    if (errno != 0 || end == p || *end != '\0') return 0;
    *out = (uint64_t)v;
    return 1;
}

static int parse_i64_str(const char *s, int64_t *out) {
    if (!s || !out || s[0] == '\0') return 0;
    const char *p = (s[0] == '-') ? (s + 1) : s;
    if (p[0] == '\0') return 0;
    for (const char *q = p; *q != '\0'; q++) {
        if (!isdigit((unsigned char)*q)) return 0;
    }
    char *end = NULL;
    errno = 0;
    long long v = strtoll(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0') return 0;
    *out = (int64_t)v;
    return 1;
}

static int read_file_u64_base(const char *path, int base, uint64_t *out) {
    char buf[128] = "";
    if (!read_file_str_ex(path, buf, sizeof(buf), 1)) return 0;
    return parse_u64_str(buf, base, out);
}

static int read_file_i64(const char *path, int64_t *out) {
    char buf[128] = "";
    if (!read_file_str_ex(path, buf, sizeof(buf), 1)) return 0;
    return parse_i64_str(buf, out);
}

static int read_link_basename(const char *link_path, char *buf, size_t cap) {
    char tmp[PATH_MAX];
    ssize_t n = readlink(link_path, tmp, sizeof(tmp) - 1);
    if (n <= 0) return 0;
    tmp[n] = '\0';
    const char *base = strrchr(tmp, '/');
    base = base ? (base + 1) : tmp;
    return copy_str_bounded(buf, cap, base);
}

static int resolve_sysfs_realpath_buf(const char *path, char *out, size_t cap) {
    char resolved[PATH_MAX];
    if (!realpath(path, resolved)) return 0;
    if (strncmp(resolved, "/sys/", 5) != 0) return 0;
    return copy_str_bounded(out, cap, resolved);
}

static int is_sysfs_device_symlink(const char *path) {
    struct stat st;
    return (lstat(path, &st) == 0 && S_ISLNK(st.st_mode));
}

static void emit_dir_warning(
    const char *prefix,
    const char *label,
    ErlNifEnv *env,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    if (complete) *complete = 0;
    if (env && warnings_list && label && label[0] != '\0') {
        char wbuf[128];
        if (join_path(wbuf, sizeof(wbuf), prefix, label)) {
            *warnings_list = enif_make_list_cell(env, make_bin(env, wbuf), *warnings_list);
        }
    }
}

static DIR *open_sysfs_dir(
    const char *path,
    const char *label,
    ErlNifEnv *env,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DIR *d = opendir(path);
    if (!d && errno != ENOENT && errno != ENOTDIR) {
        emit_dir_warning("sysfs_dir_unreadable:", label, env, warnings_list, complete);
    }
    return d;
}

typedef struct {
    char **names;
    size_t count;
} DirEntryList;

static int cmp_cstr_ptr(const void *a, const void *b) {
    const char *sa = *(char *const *)a;
    const char *sb = *(char *const *)b;
    return strcmp(sa, sb);
}

static void free_dir_entry_list(DirEntryList *list) {
    if (!list) return;
    for (size_t i = 0; i < list->count; i++) {
        enif_free(list->names[i]);
    }
    if (list->names) enif_free(list->names);
    list->names = NULL;
    list->count = 0;
}

static int read_sorted_sysfs_dir(
    const char *path,
    const char *label,
    ErlNifEnv *env,
    ERL_NIF_TERM *warnings_list,
    int *complete,
    DirEntryList *out
) {
    if (!out) return 0;
    out->names = NULL;
    out->count = 0;
    DIR *d = open_sysfs_dir(path, label, env, warnings_list, complete);
    if (!d) return 0;

    size_t cap = 0;
    int alloc_err = 0;
    int read_err = 0;
    for (;;) {
        errno = 0;
        struct dirent *ent = readdir(d);
        if (!ent) {
            if (errno != 0) read_err = 1;
            break;
        }
        if (ent->d_name[0] == '.') continue;
        size_t len = strlen(ent->d_name);
        if (len == SIZE_MAX) {
            alloc_err = 1;
            break;
        }
        char *dup = (char *)enif_alloc(len + 1);
        if (!dup) {
            alloc_err = 1;
            break;
        }
        memcpy(dup, ent->d_name, len + 1);
        if (out->count == cap) {
            size_t new_cap;
            if (cap == 0) {
                new_cap = 16;
            } else if (cap > SIZE_MAX / 2) {
                enif_free(dup);
                alloc_err = 1;
                break;
            } else {
                new_cap = cap * 2;
            }
            if (new_cap > SIZE_MAX / sizeof(char *)) {
                enif_free(dup);
                alloc_err = 1;
                break;
            }
            char **next = (char **)enif_alloc(new_cap * sizeof(char *));
            if (!next) {
                enif_free(dup);
                alloc_err = 1;
                break;
            }
            if (out->names) {
                memcpy(next, out->names, out->count * sizeof(char *));
                enif_free(out->names);
            }
            out->names = next;
            cap = new_cap;
        }
        out->names[out->count++] = dup;
    }
    closedir(d);

    if (alloc_err || read_err) {
        free_dir_entry_list(out);
        emit_dir_warning(
            alloc_err ? "sysfs_alloc_error:" : "sysfs_dir_unreadable:",
            label,
            env,
            warnings_list,
            complete
        );
        return 0;
    }
    if (out->count > 1) {
        qsort(out->names, out->count, sizeof(char *), cmp_cstr_ptr);
    }
    return 1;
}

static void attach_numa_node(ErlNifEnv *env, const char *dev_dir, ERL_NIF_TERM *dev) {
    char path[PATH_MAX];
    int64_t iv = 0;
    if (join_path(path, sizeof(path), dev_dir, "/numa_node") && read_file_i64(path, &iv) && iv >= 0) {
        map_put(env, dev, "numa_node", enif_make_int64(env, iv));
    }
}

static int read_dt_compatible(const char *dev_dir, char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
    char path[PATH_MAX];
    if (!join_path(path, sizeof(path), dev_dir, "/of_node/compatible")) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    size_t n = fread(buf, 1, cap - 1, f);
    fclose(f);
    if (n == 0) return 0;
    buf[n] = '\0';
    return strlen(buf) > 0;
}

static int read_uevent_field(const char *dev_dir, const char *prefix, char *out, size_t cap) {
    char path[PATH_MAX];
    if (!join_path(path, sizeof(path), dev_dir, "/uevent")) return 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    size_t plen = strlen(prefix);
    char line[512];
    int found = 0;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, prefix, plen) == 0) {
            char *val = line + plen;
            size_t len = strlen(val);
            while (len > 0 && (val[len - 1] == '\n' || val[len - 1] == '\r')) val[--len] = '\0';
            if (len > 0 && copy_str_bounded(out, cap, val)) {
                found = 1;
                break;
            }
        }
    }
    fclose(f);
    return found;
}

static void read_driver_and_version(
    ErlNifEnv *env,
    const char *dev_dir,
    ERL_NIF_TERM *dev,
    char *driver_out,
    size_t driver_cap
) {
    if (driver_out && driver_cap > 0) driver_out[0] = '\0';
    char drv_link[PATH_MAX];
    char drv_name[128] = "";
    if (!join_path(drv_link, sizeof(drv_link), dev_dir, "/driver")) return;
    if (read_link_basename(drv_link, drv_name, sizeof(drv_name))) {
        map_put(env, dev, "driver", make_bin(env, drv_name));
        if (driver_out && driver_cap > 0) {
            copy_str_bounded(driver_out, driver_cap, drv_name);
        }
        char ver_path[PATH_MAX];
        char ver_buf[128] = "";
        if (join_path(ver_path, sizeof(ver_path), dev_dir, "/driver/module/version") &&
            read_file_str(ver_path, ver_buf, sizeof(ver_buf))) {
            map_put(env, dev, "driver_version", make_bin(env, ver_buf));
        }
    }
}

static int read_iommu_group_id(const char *dev_dir, uint64_t *out_gid) {
    char path[PATH_MAX];
    char base[64] = "";
    if (!join_path(path, sizeof(path), dev_dir, "/iommu_group")) return 0;
    if (!read_link_basename(path, base, sizeof(base))) return 0;
    return parse_u64_str(base, 10, out_gid);
}

static void read_iommu_group_into_list(ErlNifEnv *env, const char *dev_dir, ERL_NIF_TERM *groups_list) {
    uint64_t gid = 0;
    if (read_iommu_group_id(dev_dir, &gid)) {
        *groups_list = enif_make_list_cell(env, enif_make_uint64(env, gid), *groups_list);
    }
}

static int read_devfreq_info(ErlNifEnv *env, const char *dev_dir, ERL_NIF_TERM *dev) {
    char df_root[PATH_MAX];
    if (!join_path(df_root, sizeof(df_root), dev_dir, "/devfreq")) return 0;
    DIR *d = opendir(df_root);
    if (!d) return 0;

    char best_name[256] = "";
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        if (best_name[0] == '\0' || strcmp(ent->d_name, best_name) < 0) {
            copy_str_bounded(best_name, sizeof(best_name), ent->d_name);
        }
    }
    closedir(d);
    if (best_name[0] == '\0') return 0;

    char df_dir[PATH_MAX];
    if (!join_path3(df_dir, sizeof(df_dir), df_root, "/", best_name)) return 0;

    int found = 0;
    uint64_t min_hz = 0, max_hz = 0;
    char avail_path[PATH_MAX];
    if (join_path(avail_path, sizeof(avail_path), df_dir, "/available_frequencies")) {
        FILE *f = fopen(avail_path, "r");
        if (f) {
            char avail_buf[8192];
            size_t n = fread(avail_buf, 1, sizeof(avail_buf) - 1, f);
            int io_err = ferror(f);
            int truncated = (!io_err && n == sizeof(avail_buf) - 1 && fgetc(f) != EOF);
            fclose(f);
            if (!io_err) {
                if (truncated) {
                    /* Discard any trailing partial token if the file exceeded the buffer. */
                    while (n > 0 && !isspace((unsigned char)avail_buf[n - 1])) n--;
                }
                avail_buf[n] = '\0';
                const char *p = avail_buf;
                while (*p) {
                    while (*p && isspace((unsigned char)*p)) p++;
                    if (!*p) break;
                    if (isdigit((unsigned char)*p)) {
                        char *end = NULL;
                        errno = 0;
                        unsigned long long hz = strtoull(p, &end, 10);
                        if (errno == 0 && end != p && (*end == '\0' || isspace((unsigned char)*end)) &&
                            hz >= 1000000ULL && hz <= 100000000000ULL) {
                            if (min_hz == 0 || (uint64_t)hz < min_hz) min_hz = (uint64_t)hz;
                            if ((uint64_t)hz > max_hz) max_hz = (uint64_t)hz;
                            p = end;
                            continue;
                        }
                    }
                    while (*p && !isspace((unsigned char)*p)) p++;
                }
            }
        }
    }
    if (min_hz > 0) {
        map_put(env, dev, "min_freq_khz", enif_make_uint64(env, min_hz / 1000ULL));
        found = 1;
    }
    if (max_hz > 0) {
        map_put(env, dev, "max_freq_khz", enif_make_uint64(env, max_hz / 1000ULL));
        found = 1;
    }

    char cur_path[PATH_MAX];
    uint64_t cur_hz = 0;
    if (join_path(cur_path, sizeof(cur_path), df_dir, "/cur_freq") &&
        read_file_u64_base(cur_path, 10, &cur_hz) && cur_hz >= 1000000ULL) {
        map_put(env, dev, "cur_freq_khz", enif_make_uint64(env, cur_hz / 1000ULL));
        found = 1;
    }
    return found;
}

static void read_ivpu_freq_info(ErlNifEnv *env, const char *dev_dir, ERL_NIF_TERM *dev) {
    /* Upstream intel_vpu exposes zero-wake cached hw_min_freq/hw_max_freq and
       pm_runtime_get_if_active current_freq (returns 0 when idle) in MHz under freq/. */
    char path[PATH_MAX];
    uint64_t mhz = 0;
    if (join_path(path, sizeof(path), dev_dir, "/freq/hw_min_freq") &&
        read_file_u64_base(path, 10, &mhz) && mhz >= 1ULL && mhz <= 20000ULL) {
        map_put(env, dev, "min_freq_khz", enif_make_uint64(env, mhz * 1000ULL));
    }
    if ((join_path(path, sizeof(path), dev_dir, "/freq/hw_max_freq") &&
         read_file_u64_base(path, 10, &mhz) && mhz >= 1ULL && mhz <= 20000ULL) ||
        (join_path(path, sizeof(path), dev_dir, "/npu_max_frequency_mhz") &&
         read_file_u64_base(path, 10, &mhz) && mhz >= 1ULL && mhz <= 20000ULL)) {
        map_put(env, dev, "max_freq_khz", enif_make_uint64(env, mhz * 1000ULL));
    }
    if ((join_path(path, sizeof(path), dev_dir, "/freq/current_freq") &&
         read_file_u64_base(path, 10, &mhz) && mhz >= 1ULL && mhz <= 20000ULL) ||
        (join_path(path, sizeof(path), dev_dir, "/npu_current_frequency_mhz") &&
         read_file_u64_base(path, 10, &mhz) && mhz >= 1ULL && mhz <= 20000ULL)) {
        map_put(env, dev, "cur_freq_khz", enif_make_uint64(env, mhz * 1000ULL));
    }
}

static void attach_device_node_access(
    ErlNifEnv *env,
    const char *dev_path,
    ERL_NIF_TERM *dev,
    ERL_NIF_TERM *warnings_list
) {
    struct stat st;
    if (lstat(dev_path, &st) == 0) {
        map_put(env, dev, "device_path", make_bin(env, dev_path));
        int ok = (access(dev_path, R_OK | W_OK) == 0);
        map_put(env, dev, "accessible", enif_make_atom(env, ok ? "true" : "false"));
    } else {
        char wbuf[512];
        if (join_path(wbuf, sizeof(wbuf), "missing_device_node:", dev_path)) {
            *warnings_list = enif_make_list_cell(env, make_bin(env, wbuf), *warnings_list);
        }
    }
}

static int is_pci_device_dir(const char *dev_dir) {
    char link_path[PATH_MAX];
    char sub[64] = "";
    if (!join_path(link_path, sizeof(link_path), dev_dir, "/subsystem")) return 0;
    return (read_link_basename(link_path, sub, sizeof(sub)) && strcmp(sub, "pci") == 0);
}

static void attach_pci_info(ErlNifEnv *env, const char *pci_dir, ERL_NIF_TERM *dev) {
    ERL_NIF_TERM pci = enif_make_new_map(env);
    char path[PATH_MAX];
    char sbuf[128] = "";
    uint64_t uv = 0;

    if (read_uevent_field(pci_dir, "PCI_SLOT_NAME=", sbuf, sizeof(sbuf))) {
        map_put(env, &pci, "slot", make_bin(env, sbuf));
    } else {
        const char *base = strrchr(pci_dir, '/');
        if (base && base[1] != '\0') map_put(env, &pci, "slot", make_bin(env, base + 1));
    }

    if (join_path(path, sizeof(path), pci_dir, "/vendor") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "vendor_id", enif_make_uint64(env, uv & 0xffffu));

    if (join_path(path, sizeof(path), pci_dir, "/device") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "device_id", enif_make_uint64(env, uv & 0xffffu));

    if (join_path(path, sizeof(path), pci_dir, "/subsystem_vendor") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "subsystem_vendor_id", enif_make_uint64(env, uv & 0xffffu));

    if (join_path(path, sizeof(path), pci_dir, "/subsystem_device") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "subsystem_device_id", enif_make_uint64(env, uv & 0xffffu));

    if (join_path(path, sizeof(path), pci_dir, "/revision") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "revision", enif_make_uint64(env, uv & 0xffu));

    if (join_path(path, sizeof(path), pci_dir, "/class") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "pci_class", enif_make_uint64(env, uv & 0xffffffu));

    if (join_path(path, sizeof(path), pci_dir, "/current_link_speed") && read_file_str(path, sbuf, sizeof(sbuf)))
        map_put(env, &pci, "current_link_speed_raw", make_bin(env, sbuf));

    if (join_path(path, sizeof(path), pci_dir, "/current_link_width") &&
        read_file_u64_base(path, 10, &uv) && uv >= 1 && uv <= 32)
        map_put(env, &pci, "current_link_width", enif_make_uint64(env, uv));

    if (join_path(path, sizeof(path), pci_dir, "/max_link_speed") && read_file_str(path, sbuf, sizeof(sbuf)))
        map_put(env, &pci, "max_link_speed_raw", make_bin(env, sbuf));

    if (join_path(path, sizeof(path), pci_dir, "/max_link_width") &&
        read_file_u64_base(path, 10, &uv) && uv >= 1 && uv <= 32)
        map_put(env, &pci, "max_link_width", enif_make_uint64(env, uv));

    map_put(env, dev, "pci", pci);
}

static void attach_dev_major_minor(ErlNifEnv *env, const char *class_dev_dir, ERL_NIF_TERM *details) {
    char path[PATH_MAX];
    char buf[128] = "";
    if (join_path(path, sizeof(path), class_dev_dir, "/dev") && read_file_str_ex(path, buf, sizeof(buf), 1)) {
        char *colon = strchr(buf, ':');
        if (colon && strchr(colon + 1, ':') == NULL) {
            *colon = '\0';
            uint64_t maj = 0, min = 0;
            if (parse_u64_str(buf, 10, &maj) && parse_u64_str(colon + 1, 10, &min) &&
                maj <= UINT_MAX && min <= UINT_MAX) {
                map_put_bin_key(env, details, "linux.dev_major", enif_make_uint(env, (unsigned int)maj));
                map_put_bin_key(env, details, "linux.dev_minor", enif_make_uint(env, (unsigned int)min));
            }
        }
    }
}

static void enrich_rocket_rknn_cores(
    ErlNifEnv *env,
    ERL_NIF_TERM *dev,
    ERL_NIF_TERM *details,
    int has_dt_compat,
    ERL_NIF_TERM *groups_list,
    ERL_NIF_TERM *claimed_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    const char *drv_dir = "/sys/bus/platform/drivers/rocket";
    DirEntryList entries;
    if (!read_sorted_sysfs_dir(drv_dir, "rocket", env, warnings_list, complete, &entries)) return;

    ERL_NIF_TERM core_nodes = enif_make_list(env, 0);
    unsigned int core_cnt = 0;
    char first_compat[128] = "";

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        if (strcmp(dname, "module") == 0) continue;
        char entry_path[PATH_MAX];
        char resolved[PATH_MAX];
        if (!join_path3(entry_path, sizeof(entry_path), drv_dir, "/", dname)) continue;
        if (!is_sysfs_device_symlink(entry_path)) continue;
        if (!resolve_sysfs_realpath_buf(entry_path, resolved, sizeof(resolved))) continue;

        core_cnt++;
        core_nodes = enif_make_list_cell(env, make_bin(env, dname), core_nodes);
        *claimed_list = enif_make_list_cell(env, make_bin(env, resolved), *claimed_list);
        read_iommu_group_into_list(env, resolved, groups_list);
        if (!has_dt_compat && first_compat[0] == '\0') {
            read_dt_compatible(resolved, first_compat, sizeof(first_compat));
        }
    }
    free_dir_entry_list(&entries);

    if (core_cnt > 0) {
        map_put(env, dev, "driver", make_bin(env, "rocket"));
        char ver_path[PATH_MAX];
        char ver_buf[128] = "";
        if (join_path(ver_path, sizeof(ver_path), drv_dir, "/module/version") &&
            read_file_str(ver_path, ver_buf, sizeof(ver_buf))) {
            map_put(env, dev, "driver_version", make_bin(env, ver_buf));
        }
        map_put(env, dev, "cores", enif_make_uint(env, core_cnt));
        map_put_bin_key(env, details, "linux.core_nodes", core_nodes);
        if (!has_dt_compat && first_compat[0] != '\0') {
            map_put_bin_key(env, details, "dt.compatible", make_bin(env, first_compat));
        }
    }
}

static void probe_linux_accel(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DirEntryList entries;
    if (!read_sorted_sysfs_dir("/sys/class/accel", "accel", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        /* Skip habanalabs control nodes (accel_controlD*) which have no parent device. */
        if (strncmp(dname, "accel_controlD", 14) == 0) continue;
        char cdir[PATH_MAX];
        char dev_link[PATH_MAX];
        char phys_dir[PATH_MAX];
        if (!join_path(cdir, sizeof(cdir), "/sys/class/accel/", dname)) continue;
        if (!join_path(dev_link, sizeof(dev_link), cdir, "/device")) continue;

        if (!resolve_sysfs_realpath_buf(dev_link, phys_dir, sizeof(phys_dir))) {
            if (!resolve_sysfs_realpath_buf(cdir, phys_dir, sizeof(phys_dir))) {
                *warnings_list = enif_make_list_cell(env, make_bin(env, "vanished_sysfs_device:accel"), *warnings_list);
                continue;
            }
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM groups = enif_make_list(env, 0);
        ERL_NIF_TERM claimed = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, dname));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "accel"));
        attach_dev_major_minor(env, cdir, &details);

        char dev_node[320];
        char alt_node[320];
        struct stat st;
        if (join_path(dev_node, sizeof(dev_node), "/dev/accel/", dname)) {
            if (lstat(dev_node, &st) == 0) {
                attach_device_node_access(env, dev_node, &dev, warnings_list);
            } else if (join_path(alt_node, sizeof(alt_node), "/dev/", dname) &&
                       lstat(alt_node, &st) == 0) {
                attach_device_node_access(env, alt_node, &dev, warnings_list);
            } else {
                attach_device_node_access(env, dev_node, &dev, warnings_list);
            }
        }

        if (is_pci_device_dir(phys_dir)) {
            map_put(env, &dev, "bus", enif_make_atom(env, "pci"));
            attach_pci_info(env, phys_dir, &dev);
        } else {
            map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        }
        attach_numa_node(env, phys_dir, &dev);

        char drv_name[128] = "";
        read_driver_and_version(env, phys_dir, &dev, drv_name, sizeof(drv_name));
        read_iommu_group_into_list(env, phys_dir, &groups);
        if (!read_devfreq_info(env, phys_dir, &dev)) {
            read_ivpu_freq_info(env, phys_dir, &dev);
        }

        char sbuf[256] = "";
        int has_dt_compat = 0;
        if (read_dt_compatible(phys_dir, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "dt.compatible", make_bin(env, sbuf));
            has_dt_compat = 1;
        }
        char mpath[PATH_MAX];
        if (join_path(mpath, sizeof(mpath), phys_dir, "/modalias") &&
            read_file_str(mpath, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "linux.modalias", make_bin(env, sbuf));
            if (drv_name[0] == '\0' && strcmp(sbuf, "platform:rknn") == 0) {
                enrich_rocket_rknn_cores(env, &dev, &details, has_dt_compat, &groups, &claimed, warnings_list, complete);
            }
        }

        map_put(env, &dev, "iommu_groups", groups);
        map_put(env, &dev, "claimed_paths", claimed);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    free_dir_entry_list(&entries);
}

static void probe_linux_hailo(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DirEntryList entries;
    if (!read_sorted_sysfs_dir("/sys/class/hailo_chardev", "hailo_chardev", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        char cdir[PATH_MAX];
        char dev_link[PATH_MAX];
        char phys_dir[PATH_MAX];
        if (!join_path(cdir, sizeof(cdir), "/sys/class/hailo_chardev/", dname)) continue;
        if (!join_path(dev_link, sizeof(dev_link), cdir, "/device")) continue;

        if (!resolve_sysfs_realpath_buf(dev_link, phys_dir, sizeof(phys_dir))) {
            if (!resolve_sysfs_realpath_buf(cdir, phys_dir, sizeof(phys_dir))) {
                *warnings_list = enif_make_list_cell(env, make_bin(env, "vanished_sysfs_device:hailo_chardev"), *warnings_list);
                continue;
            }
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM groups = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, dname));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "hailo_chardev"));
        attach_dev_major_minor(env, cdir, &details);

        char dev_node[320];
        if (join_path(dev_node, sizeof(dev_node), "/dev/", dname)) {
            attach_device_node_access(env, dev_node, &dev, warnings_list);
        }

        if (is_pci_device_dir(phys_dir)) {
            map_put(env, &dev, "bus", enif_make_atom(env, "pci"));
            attach_pci_info(env, phys_dir, &dev);
        } else {
            map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        }
        attach_numa_node(env, phys_dir, &dev);

        read_driver_and_version(env, phys_dir, &dev, NULL, 0);
        read_iommu_group_into_list(env, phys_dir, &groups);

        char fpath[PATH_MAX];
        char sbuf[128] = "";
        if (join_path(fpath, sizeof(fpath), cdir, "/accelerator_type") && read_file_str(fpath, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "hailo.accelerator_type", make_bin(env, sbuf));
        }
        if (join_path(fpath, sizeof(fpath), cdir, "/board_location") && read_file_str(fpath, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "hailo.board_location", make_bin(env, sbuf));
        }
        if (join_path(fpath, sizeof(fpath), cdir, "/device_id") && read_file_str(fpath, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "hailo.device_id", make_bin(env, sbuf));
        }

        map_put(env, &dev, "iommu_groups", groups);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    free_dir_entry_list(&entries);
}

static void probe_linux_chardev_class(
    ErlNifEnv *env,
    const char *class_name,
    const char *skip_prefix,
    int bang_to_slash,
    int read_hailo_device_id,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    char class_root[256];
    if (!join_path(class_root, sizeof(class_root), "/sys/class/", class_name)) return;
    DirEntryList entries;
    if (!read_sorted_sysfs_dir(class_root, class_name, env, warnings_list, complete, &entries)) return;

    size_t skip_len = skip_prefix ? strlen(skip_prefix) : 0;
    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        if (skip_len > 0 && strncmp(dname, skip_prefix, skip_len) == 0) continue;
        char cdir[PATH_MAX];
        char dev_link[PATH_MAX];
        char phys_dir[PATH_MAX];
        if (!join_path3(cdir, sizeof(cdir), class_root, "/", dname)) continue;
        if (!join_path(dev_link, sizeof(dev_link), cdir, "/device")) continue;

        if (!resolve_sysfs_realpath_buf(dev_link, phys_dir, sizeof(phys_dir))) {
            if (!resolve_sysfs_realpath_buf(cdir, phys_dir, sizeof(phys_dir))) continue;
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM groups = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, dname));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, class_name));
        attach_dev_major_minor(env, cdir, &details);

        char dev_rel[256] = "";
        if (copy_str_bounded(dev_rel, sizeof(dev_rel), dname)) {
            if (bang_to_slash) {
                for (char *q = dev_rel; *q; q++) {
                    if (*q == '!') *q = '/';
                }
            }
            char dev_node[320];
            if (join_path(dev_node, sizeof(dev_node), "/dev/", dev_rel)) {
                attach_device_node_access(env, dev_node, &dev, warnings_list);
            }
        }

        if (is_pci_device_dir(phys_dir)) {
            map_put(env, &dev, "bus", enif_make_atom(env, "pci"));
            attach_pci_info(env, phys_dir, &dev);
        } else {
            map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        }
        attach_numa_node(env, phys_dir, &dev);

        read_driver_and_version(env, phys_dir, &dev, NULL, 0);
        read_iommu_group_into_list(env, phys_dir, &groups);

        if (read_hailo_device_id) {
            char fpath[PATH_MAX];
            char sbuf[128] = "";
            if (join_path(fpath, sizeof(fpath), cdir, "/device_id") && read_file_str(fpath, sbuf, sizeof(sbuf))) {
                map_put_bin_key(env, &details, "hailo.device_id", make_bin(env, sbuf));
            }
        }

        map_put(env, &dev, "iommu_groups", groups);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    free_dir_entry_list(&entries);
}

static int find_drm_render_node_for_phys(const char *phys_dir, char *out_name, size_t cap) {
    DIR *d = opendir("/sys/class/drm");
    if (!d) return 0;
    char best[128] = "";
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "renderD", 7) != 0) continue;
        char dlink[PATH_MAX];
        char resolved[PATH_MAX];
        if (!join_path3(dlink, sizeof(dlink), "/sys/class/drm/", ent->d_name, "/device")) continue;
        if (resolve_sysfs_realpath_buf(dlink, resolved, sizeof(resolved)) && strcmp(resolved, phys_dir) == 0) {
            if (best[0] == '\0' || strcmp(ent->d_name, best) < 0) {
                copy_str_bounded(best, sizeof(best), ent->d_name);
            }
        }
    }
    closedir(d);
    if (best[0] == '\0') return 0;
    return copy_str_bounded(out_name, cap, best);
}

static void probe_linux_rknpu_bsp(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    const char *drv_dir = "/sys/bus/platform/drivers/RKNPU";
    DirEntryList entries;
    if (!read_sorted_sysfs_dir(drv_dir, "RKNPU", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        if (strcmp(dname, "module") == 0) continue;
        char entry_path[PATH_MAX];
        char phys_dir[PATH_MAX];
        if (!join_path3(entry_path, sizeof(entry_path), drv_dir, "/", dname)) continue;
        if (!is_sysfs_device_symlink(entry_path)) continue;
        if (!resolve_sysfs_realpath_buf(entry_path, phys_dir, sizeof(phys_dir))) continue;

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM groups = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));

        char render_name[128] = "";
        struct stat st;
        if (find_drm_render_node_for_phys(phys_dir, render_name, sizeof(render_name))) {
            char dev_node[256];
            char cdir[PATH_MAX];
            map_put(env, &dev, "name", make_bin(env, render_name));
            map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "drm"));
            if (join_path(dev_node, sizeof(dev_node), "/dev/dri/", render_name)) {
                attach_device_node_access(env, dev_node, &dev, warnings_list);
            }
            if (join_path(cdir, sizeof(cdir), "/sys/class/drm/", render_name)) {
                attach_dev_major_minor(env, cdir, &details);
            }
        } else if (lstat("/dev/rknpu", &st) == 0) {
            map_put(env, &dev, "name", make_bin(env, "rknpu"));
            map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "misc"));
            attach_device_node_access(env, "/dev/rknpu", &dev, warnings_list);
            attach_dev_major_minor(env, "/sys/class/misc/rknpu", &details);
        } else {
            map_put(env, &dev, "name", make_bin(env, dname));
            map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "platform"));
            attach_device_node_access(env, "/dev/rknpu", &dev, warnings_list);
        }

        attach_numa_node(env, phys_dir, &dev);
        read_driver_and_version(env, phys_dir, &dev, NULL, 0);
        read_iommu_group_into_list(env, phys_dir, &groups);
        read_devfreq_info(env, phys_dir, &dev);

        char sbuf[256] = "";
        char fpath[PATH_MAX];
        if (join_path(fpath, sizeof(fpath), phys_dir, "/modalias") && read_file_str(fpath, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "linux.modalias", make_bin(env, sbuf));
        }
        if (read_dt_compatible(phys_dir, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "dt.compatible", make_bin(env, sbuf));
        }

        map_put(env, &dev, "iommu_groups", groups);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    free_dir_entry_list(&entries);
}

static void probe_linux_armchina_aipu(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DirEntryList entries;
    if (!read_sorted_sysfs_dir("/sys/bus/platform/drivers/armchina", "armchina", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        if (strcmp(dname, "module") == 0) continue;
        char entry_path[PATH_MAX];
        char phys_dir[PATH_MAX];
        if (!join_path(entry_path, sizeof(entry_path), "/sys/bus/platform/drivers/armchina/", dname)) continue;
        if (!is_sysfs_device_symlink(entry_path)) continue;
        if (!resolve_sysfs_realpath_buf(entry_path, phys_dir, sizeof(phys_dir))) continue;

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM groups = enif_make_list(env, 0);
        ERL_NIF_TERM claimed = enif_make_list(env, 0);
        ERL_NIF_TERM core_nodes = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, "aipu"));
        map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "misc"));

        attach_device_node_access(env, "/dev/aipu", &dev, warnings_list);
        attach_dev_major_minor(env, "/sys/class/misc/aipu", &details);
        attach_numa_node(env, phys_dir, &dev);
        read_driver_and_version(env, phys_dir, &dev, NULL, 0);
        read_iommu_group_into_list(env, phys_dir, &groups);
        read_devfreq_info(env, phys_dir, &dev);

        char sbuf[256] = "";
        char fpath[PATH_MAX];
        if (join_path(fpath, sizeof(fpath), phys_dir, "/firmware_node/hid") && read_file_str(fpath, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "acpi.hid", make_bin(env, sbuf));
        }
        if (join_path(fpath, sizeof(fpath), phys_dir, "/modalias") && read_file_str(fpath, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "linux.modalias", make_bin(env, sbuf));
        }
        if (read_dt_compatible(phys_dir, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "dt.compatible", make_bin(env, sbuf));
        }

        DirEntryList core_entries;
        unsigned int core_cnt = 0;
        if (read_sorted_sysfs_dir(phys_dir, "armchina_cores", env, warnings_list, complete, &core_entries)) {
            for (size_t j = core_entries.count; j > 0; j--) {
                const char *cname = core_entries.names[j - 1];
                if (strncmp(cname, "CIXH4010:", 9) == 0) {
                    char cpath[PATH_MAX];
                    char cres[PATH_MAX];
                    core_cnt++;
                    core_nodes = enif_make_list_cell(env, make_bin(env, cname), core_nodes);
                    if (join_path3(cpath, sizeof(cpath), phys_dir, "/", cname) &&
                        resolve_sysfs_realpath_buf(cpath, cres, sizeof(cres))) {
                        claimed = enif_make_list_cell(env, make_bin(env, cres), claimed);
                    }
                }
            }
            free_dir_entry_list(&core_entries);
        }
        if (core_cnt > 0) {
            map_put(env, &dev, "cores", enif_make_uint(env, core_cnt));
            map_put_bin_key(env, &details, "linux.core_nodes", core_nodes);
        }

        map_put(env, &dev, "iommu_groups", groups);
        map_put(env, &dev, "claimed_paths", claimed);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    free_dir_entry_list(&entries);
}

static int is_qcom_cdsp_name(const char *name) {
    /* Strict match ^cdsp[0-9]*$ -- excludes adsp, sdsp, slpi, mpss, cix-dsp-rproc. */
    if (strncmp(name, "cdsp", 4) != 0) return 0;
    for (const char *p = name + 4; *p != '\0'; p++) {
        if (!isdigit((unsigned char)*p)) return 0;
    }
    return 1;
}

static int is_nvidia_nvdla_compatible_str(const char *s) {
    if (!s) return 0;
    if (strncmp(s, "nvidia,", 7) != 0) return 0;
    const char *rest = s + 7;
    if (strcmp(rest, "nvdla") == 0) return 1;
    size_t rlen = strlen(rest);
    return (rlen > 6 && strcmp(rest + (rlen - 6), "-nvdla") == 0);
}

static int is_nvidia_nvdla_driver(const char *drv) {
    if (!drv || drv[0] == '\0') return 0;
    return (strcmp(drv, "nvdla") == 0 ||
            strcmp(drv, "nvhost-nvdla") == 0 ||
            strcmp(drv, "nvhost_nvdla") == 0);
}

static int is_google_edgetpu_compatible_str(const char *s) {
    if (!s) return 0;
    if (strcmp(s, "google,darwinn") == 0 ||
        strcmp(s, "google,edgetpu") == 0 ||
        strcmp(s, "google,abrolhos") == 0 ||
        strcmp(s, "google,janeiro") == 0 ||
        strcmp(s, "google,rio") == 0 ||
        strcmp(s, "google,zucca") == 0) {
        return 1;
    }
    return (strncmp(s, "google,edgetpu-", 15) == 0 && s[15] != '\0');
}

static int is_google_edgetpu_driver(const char *drv) {
    if (!drv || drv[0] == '\0') return 0;
    return (strcmp(drv, "edgetpu_platform") == 0 ||
            strcmp(drv, "edgetpu-platform") == 0 ||
            strcmp(drv, "edgetpu") == 0);
}

static int is_google_edgetpu_node_name(const char *s) {
    if (!s || s[0] == '\0') return 0;
    return (strcmp(s, "abrolhos") == 0 ||
            strcmp(s, "janeiro") == 0 ||
            strcmp(s, "rio") == 0 ||
            strcmp(s, "zucca") == 0);
}

static int is_safe_dev_token(const char *s) {
    if (!s || s[0] == '\0') return 0;
    if (strcmp(s, ".") == 0 || strcmp(s, "..") == 0) return 0;
    size_t len = 0;
    for (const char *p = s; *p != '\0'; p++) {
        unsigned char c = (unsigned char)*p;
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-')) {
            return 0;
        }
        len++;
        if (len > 128) return 0;
    }
    return 1;
}

static int extract_nvdla_name_from_entry(const char *entry, char *out, size_t cap) {
    if (!entry || !out || cap == 0) return 0;
    out[0] = '\0';
    char trimmed[256] = "";
    const char *at = strchr(entry, '@');
    size_t tlen = at ? (size_t)(at - entry) : strlen(entry);
    if (tlen == 0 || tlen >= sizeof(trimmed)) return 0;
    memcpy(trimmed, entry, tlen);
    trimmed[tlen] = '\0';

    const char *sep = NULL;
    for (const char *p = trimmed; *p != '\0'; p++) {
        if (*p == '.' || *p == ':') sep = p;
    }
    if (sep && sep[1] != '\0' && is_safe_dev_token(sep + 1)) {
        return copy_str_bounded(out, cap, sep + 1);
    }
    if (is_safe_dev_token(trimmed)) {
        return copy_str_bounded(out, cap, trimmed);
    }
    return 0;
}

static void resolve_nvdla_name(const char *phys_dir, const char *entry, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = '\0';
    char sbuf[256] = "";
    if (read_uevent_field(phys_dir, "OF_NAME=", sbuf, sizeof(sbuf)) &&
        is_safe_dev_token(sbuf) && copy_str_bounded(out, cap, sbuf)) {
        return;
    }
    char npath[PATH_MAX];
    if (join_path(npath, sizeof(npath), phys_dir, "/of_node/name") &&
        read_file_str(npath, sbuf, sizeof(sbuf)) &&
        is_safe_dev_token(sbuf) && copy_str_bounded(out, cap, sbuf)) {
        return;
    }
    if (extract_nvdla_name_from_entry(entry, out, cap)) {
        return;
    }
    copy_str_bounded(out, cap, entry);
}

static int has_accel_subdir(const char *phys_dir) {
    char path[PATH_MAX];
    struct stat st;
    return (join_path(path, sizeof(path), phys_dir, "/accel") &&
            stat(path, &st) == 0 && S_ISDIR(st.st_mode));
}

static int find_nvhost_entry_in_dir(
    const char *sub_dir,
    char *dev_base_out,
    size_t dev_base_cap,
    char *class_dir_out,
    size_t class_dir_cap
) {
    DIR *d = opendir(sub_dir);
    if (!d) return 0;
    char best[160] = "";
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        if (strncmp(ent->d_name, "nvhost-", 7) != 0) continue;
        if (strncmp(ent->d_name, "nvhost-ctrl-", 12) == 0) continue;
        if (!is_safe_dev_token(ent->d_name)) continue;
        if (best[0] == '\0' || strcmp(ent->d_name, best) < 0) {
            copy_str_bounded(best, sizeof(best), ent->d_name);
        }
    }
    closedir(d);
    if (best[0] == '\0') return 0;
    if (!copy_str_bounded(dev_base_out, dev_base_cap, best)) return 0;
    if (!join_path3(class_dir_out, class_dir_cap, sub_dir, "/", best)) {
        dev_base_out[0] = '\0';
        return 0;
    }
    return 1;
}

static int find_host1x_nvdla_class_dir(
    const char *phys_dir,
    char *dev_base_out,
    size_t dev_base_cap,
    char *class_dir_out,
    size_t class_dir_cap
) {
    char parent_base[256] = "";
    const char *last_slash = strrchr(phys_dir, '/');
    if (last_slash && last_slash > phys_dir) {
        const char *prev_slash = last_slash - 1;
        while (prev_slash > phys_dir && *prev_slash != '/') prev_slash--;
        const char *pstart = (*prev_slash == '/') ? (prev_slash + 1) : prev_slash;
        size_t plen = (size_t)(last_slash - pstart);
        if (plen > 0 && plen < sizeof(parent_base)) {
            memcpy(parent_base, pstart, plen);
            parent_base[plen] = '\0';
        }
    }

    char sub_dir[PATH_MAX];
    if (parent_base[0] != '\0' && strstr(parent_base, "host1x") != NULL) {
        if (join_path3(sub_dir, sizeof(sub_dir), phys_dir, "/", parent_base) &&
            find_nvhost_entry_in_dir(sub_dir, dev_base_out, dev_base_cap, class_dir_out, class_dir_cap)) {
            return 1;
        }
        if (strcmp(parent_base, "host1x") == 0) {
            return 0;
        }
    }
    if (join_path(sub_dir, sizeof(sub_dir), phys_dir, "/host1x") &&
        find_nvhost_entry_in_dir(sub_dir, dev_base_out, dev_base_cap, class_dir_out, class_dir_cap)) {
        return 1;
    }
    return 0;
}

static int resolve_nvdla_dev_info(
    const char *phys_dir,
    const char *inst_name,
    char *dev_node_out,
    size_t dev_node_cap,
    char *class_dir_out,
    size_t class_dir_cap
) {
    if (!dev_node_out || dev_node_cap == 0 || !class_dir_out || class_dir_cap == 0) return 0;
    dev_node_out[0] = '\0';
    class_dir_out[0] = '\0';

    char dev_base[160] = "";
    struct stat st;
    if (find_host1x_nvdla_class_dir(phys_dir, dev_base, sizeof(dev_base), class_dir_out, class_dir_cap)) {
        char primary[320] = "";
        char alt[320] = "";
        if (!join_path(primary, sizeof(primary), "/dev/", dev_base)) {
            class_dir_out[0] = '\0';
            return 0;
        }
        if (lstat(primary, &st) == 0) {
            return copy_str_bounded(dev_node_out, dev_node_cap, primary);
        }
        if (is_safe_dev_token(inst_name) &&
            join_path(alt, sizeof(alt), "/dev/", inst_name) &&
            strcmp(alt, primary) != 0 && lstat(alt, &st) == 0) {
            return copy_str_bounded(dev_node_out, dev_node_cap, alt);
        }
        return copy_str_bounded(dev_node_out, dev_node_cap, primary);
    }

    if (!is_safe_dev_token(inst_name)) return 0;
    char primary[320] = "";
    char alt[320] = "";
    if (strncmp(inst_name, "nvhost-", 7) == 0) {
        if (!join_path(primary, sizeof(primary), "/dev/", inst_name)) return 0;
    } else {
        if (!join_path(primary, sizeof(primary), "/dev/nvhost-", inst_name)) return 0;
    }
    if (!join_path(alt, sizeof(alt), "/dev/", inst_name)) return 0;

    const char *chosen = primary;
    if (lstat(primary, &st) != 0 && strcmp(alt, primary) != 0 && lstat(alt, &st) == 0) {
        chosen = alt;
    }
    if (!copy_str_bounded(dev_node_out, dev_node_cap, chosen)) return 0;
    const char *cbase = strrchr(chosen, '/');
    if (cbase && cbase[1] != '\0') {
        (void)join_path(class_dir_out, class_dir_cap, "/sys/class/misc/", cbase + 1);
    }
    return 1;
}

static int read_uevent_matching_nvdla_compatible(const char *dev_dir, char *out, size_t cap) {
    if (!out || cap == 0) return 0;
    out[0] = '\0';
    char path[PATH_MAX];
    if (!join_path(path, sizeof(path), dev_dir, "/uevent")) return 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char line[512];
    int found = 0;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "OF_COMPATIBLE_", 14) != 0) continue;
        const char *p = line + 14;
        if (!isdigit((unsigned char)*p)) continue;
        while (isdigit((unsigned char)*p)) p++;
        if (*p != '=') continue;
        char *val = (char *)(p + 1);
        size_t len = strlen(val);
        while (len > 0 && (val[len - 1] == '\n' || val[len - 1] == '\r')) val[--len] = '\0';
        if (len > 0 && is_nvidia_nvdla_compatible_str(val) && copy_str_bounded(out, cap, val)) {
            found = 1;
            break;
        }
    }
    fclose(f);
    return found;
}

static int read_matching_nvdla_compatible(const char *dev_dir, char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
    char path[PATH_MAX];
    if (join_path(path, sizeof(path), dev_dir, "/of_node/compatible")) {
        FILE *f = fopen(path, "rb");
        if (f) {
            char raw[1024];
            size_t n = fread(raw, 1, sizeof(raw) - 1, f);
            int io_err = ferror(f);
            fclose(f);
            if (!io_err && n > 0) {
                raw[n] = '\0';
                size_t pos = 0;
                while (pos < n) {
                    const char *entry = raw + pos;
                    size_t elen = strlen(entry);
                    if (elen > 0 && is_nvidia_nvdla_compatible_str(entry)) {
                        return copy_str_bounded(buf, cap, entry);
                    }
                    pos += elen + 1;
                }
            }
            return 0;
        }
    }
    return read_uevent_matching_nvdla_compatible(dev_dir, buf, cap);
}

static void append_tegra_nvdla_device(
    ErlNifEnv *env,
    const char *phys_dir,
    const char *inst_name,
    unsigned int phase,
    const char *state_atom,
    const char *dev_node,
    int warn_missing_dev_node,
    const char *class_dir,
    const char *matched_compat,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list
) {
    ERL_NIF_TERM dev = enif_make_new_map(env);
    ERL_NIF_TERM details = enif_make_new_map(env);
    ERL_NIF_TERM groups = enif_make_list(env, 0);

    map_put(env, &dev, "id", make_bin(env, phys_dir));
    map_put(env, &dev, "name", make_bin(env, inst_name));
    map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
    map_put(env, &dev, "phase", enif_make_uint(env, phase));
    map_put(env, &dev, "state", enif_make_atom(env, state_atom));
    map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "platform"));

    if (class_dir && class_dir[0] != '\0') {
        attach_dev_major_minor(env, class_dir, &details);
    }
    if (dev_node && dev_node[0] != '\0') {
        if (warn_missing_dev_node) {
            attach_device_node_access(env, dev_node, &dev, warnings_list);
        } else {
            struct stat st;
            if (lstat(dev_node, &st) == 0) {
                map_put(env, &dev, "device_path", make_bin(env, dev_node));
                int ok = (access(dev_node, R_OK | W_OK) == 0);
                map_put(env, &dev, "accessible", enif_make_atom(env, ok ? "true" : "false"));
            }
        }
    }

    attach_numa_node(env, phys_dir, &dev);
    read_driver_and_version(env, phys_dir, &dev, NULL, 0);
    read_iommu_group_into_list(env, phys_dir, &groups);
    read_devfreq_info(env, phys_dir, &dev);

    char sbuf[256] = "";
    char fpath[PATH_MAX];
    if (join_path(fpath, sizeof(fpath), phys_dir, "/modalias") && read_file_str(fpath, sbuf, sizeof(sbuf))) {
        map_put_bin_key(env, &details, "linux.modalias", make_bin(env, sbuf));
    }
    if (matched_compat && matched_compat[0] != '\0') {
        map_put_bin_key(env, &details, "dt.compatible", make_bin(env, matched_compat));
    } else if (read_matching_nvdla_compatible(phys_dir, sbuf, sizeof(sbuf)) ||
               read_dt_compatible(phys_dir, sbuf, sizeof(sbuf)) ||
               read_uevent_field(phys_dir, "OF_COMPATIBLE_0=", sbuf, sizeof(sbuf))) {
        map_put_bin_key(env, &details, "dt.compatible", make_bin(env, sbuf));
    }
    if (join_path(fpath, sizeof(fpath), phys_dir, "/power/runtime_status") &&
        read_file_str(fpath, sbuf, sizeof(sbuf))) {
        map_put_bin_key(env, &details, "linux.power_runtime_status", make_bin(env, sbuf));
    }

    map_put(env, &dev, "iommu_groups", groups);
    map_put(env, &dev, "details", details);
    *devices_list = enif_make_list_cell(env, dev, *devices_list);
}

static void probe_linux_tegra_nvdla(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    const char *drv_dir = "/sys/bus/platform/drivers/nvdla";
    DirEntryList entries;
    if (!read_sorted_sysfs_dir(drv_dir, "nvdla", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        if (strcmp(dname, "module") == 0) continue;
        char entry_path[PATH_MAX];
        char phys_dir[PATH_MAX];
        if (!join_path3(entry_path, sizeof(entry_path), drv_dir, "/", dname)) continue;
        if (!is_sysfs_device_symlink(entry_path)) continue;
        if (!resolve_sysfs_realpath_buf(entry_path, phys_dir, sizeof(phys_dir))) continue;
        if (has_accel_subdir(phys_dir)) continue;

        char inst_name[256] = "";
        char dev_node[320] = "";
        char class_dir[PATH_MAX] = "";
        resolve_nvdla_name(phys_dir, dname, inst_name, sizeof(inst_name));
        (void)resolve_nvdla_dev_info(phys_dir, inst_name, dev_node, sizeof(dev_node), class_dir, sizeof(class_dir));

        append_tegra_nvdla_device(
            env, phys_dir, inst_name, 1, "ready",
            dev_node[0] ? dev_node : NULL, 1,
            class_dir[0] ? class_dir : NULL, NULL,
            devices_list, warnings_list
        );
    }
    free_dir_entry_list(&entries);
}

static void probe_linux_platform_nvdla(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    const char *plat_dir = "/sys/bus/platform/devices";
    DirEntryList entries;
    if (!read_sorted_sysfs_dir(plat_dir, "platform", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        char pdir[PATH_MAX];
        if (!join_path3(pdir, sizeof(pdir), plat_dir, "/", dname)) continue;

        char matched_compat[256] = "";
        int is_match = read_matching_nvdla_compatible(pdir, matched_compat, sizeof(matched_compat));
        if (!is_match) {
            char drv_link[PATH_MAX];
            char drv_base[128] = "";
            if (join_path(drv_link, sizeof(drv_link), pdir, "/driver") &&
                read_link_basename(drv_link, drv_base, sizeof(drv_base)) &&
                is_nvidia_nvdla_driver(drv_base)) {
                is_match = 1;
            }
        }
        if (!is_match) continue;

        char phys_dir[PATH_MAX];
        if (!resolve_sysfs_realpath_buf(pdir, phys_dir, sizeof(phys_dir))) continue;

        char inst_name[256] = "";
        resolve_nvdla_name(phys_dir, dname, inst_name, sizeof(inst_name));

        char drv_link[PATH_MAX];
        char drv_base[128] = "";
        int has_driver = (join_path(drv_link, sizeof(drv_link), phys_dir, "/driver") &&
                          read_link_basename(drv_link, drv_base, sizeof(drv_base)));

        const char *state_atom = "unknown";
        char dev_node[320] = "";
        char class_dir[PATH_MAX] = "";
        int attach_dev = 0;
        if (has_driver && !has_accel_subdir(phys_dir)) {
            struct stat st;
            if (resolve_nvdla_dev_info(phys_dir, inst_name, dev_node, sizeof(dev_node), class_dir, sizeof(class_dir)) &&
                lstat(dev_node, &st) == 0) {
                state_atom = "ready";
                attach_dev = 1;
            }
        }

        append_tegra_nvdla_device(
            env, phys_dir, inst_name, 2, state_atom,
            attach_dev ? dev_node : NULL, 0,
            (attach_dev && class_dir[0]) ? class_dir : NULL,
            matched_compat[0] ? matched_compat : NULL,
            devices_list, warnings_list
        );
    }
    free_dir_entry_list(&entries);
}

static int resolve_edgetpu_class_symlink_phys(const char *class_dir, char *out, size_t cap) {
    char target[PATH_MAX];
    ssize_t n = readlink(class_dir, target, sizeof(target) - 1);
    if (n <= 0) return 0;
    target[n] = '\0';

    char combined[PATH_MAX * 2];
    if (target[0] == '/') {
        if (!copy_str_bounded(combined, sizeof(combined), target)) return 0;
    } else {
        const char *slash = strrchr(class_dir, '/');
        size_t base_len = (slash && slash > class_dir) ? (size_t)(slash - class_dir) : 0;
        if (base_len == 0 || base_len + 1 + (size_t)n + 1 > sizeof(combined)) return 0;
        memcpy(combined, class_dir, base_len);
        combined[base_len] = '/';
        memcpy(combined + base_len + 1, target, (size_t)n + 1);
    }

    const char *segs[128];
    size_t seg_lens[128];
    size_t seg_count = 0;
    const char *p = combined;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *start = p;
        while (*p && *p != '/') p++;
        size_t len = (size_t)(p - start);
        if (len == 1 && start[0] == '.') {
            continue;
        } else if (len == 2 && start[0] == '.' && start[1] == '.') {
            if (seg_count > 0) seg_count--;
        } else {
            if (seg_count >= 128) return 0;
            segs[seg_count] = start;
            seg_lens[seg_count] = len;
            seg_count++;
        }
    }

    if (seg_count < 3) return 0;
    if (seg_lens[seg_count - 2] != 7 || memcmp(segs[seg_count - 2], "edgetpu", 7) != 0) {
        return 0;
    }

    char candidate[PATH_MAX];
    size_t pos = 0;
    for (size_t i = 0; i < seg_count - 2; i++) {
        if (pos + 1 + seg_lens[i] >= sizeof(candidate)) return 0;
        candidate[pos++] = '/';
        memcpy(candidate + pos, segs[i], seg_lens[i]);
        pos += seg_lens[i];
    }
    candidate[pos] = '\0';
    return resolve_sysfs_realpath_buf(candidate, out, cap);
}

static int resolve_edgetpu_class_phys_dir(const char *class_dir, char *out, size_t cap) {
    char dev_link[PATH_MAX];
    if (join_path(dev_link, sizeof(dev_link), class_dir, "/device") &&
        resolve_sysfs_realpath_buf(dev_link, out, cap)) {
        return 1;
    }
    if (resolve_edgetpu_class_symlink_phys(class_dir, out, cap)) {
        return 1;
    }
    return resolve_sysfs_realpath_buf(class_dir, out, cap);
}

static int str_list_contains(const char *const *list, size_t count, const char *needle) {
    if (!needle) return 0;
    for (size_t i = 0; i < count; i++) {
        if (list[i] && strcmp(list[i], needle) == 0) return 1;
    }
    return 0;
}

static const char *pick_primary_edgetpu_class_entry(const char *const *entries, size_t count) {
    for (size_t i = 0; i < count; i++) {
        if (entries[i] && strcmp(entries[i], "edgetpu-soc") != 0) {
            return entries[i];
        }
    }
    return (count > 0) ? entries[0] : NULL;
}

static void resolve_edgetpu_class_name(
    const char *phys_dir,
    int is_pci,
    const char *const *class_entries,
    size_t class_count,
    char *out,
    size_t cap
) {
    if (!out || cap == 0) return;
    out[0] = '\0';
    if (!is_pci) {
        char sbuf[256] = "";
        if (read_uevent_field(phys_dir, "OF_NAME=", sbuf, sizeof(sbuf)) &&
            is_safe_dev_token(sbuf) && copy_str_bounded(out, cap, sbuf)) {
            return;
        }
        char npath[PATH_MAX];
        if (join_path(npath, sizeof(npath), phys_dir, "/of_node/name") &&
            read_file_str(npath, sbuf, sizeof(sbuf)) &&
            is_safe_dev_token(sbuf) && copy_str_bounded(out, cap, sbuf)) {
            return;
        }
        const char *pbase = strrchr(phys_dir, '/');
        pbase = (pbase && pbase[1] != '\0') ? (pbase + 1) : phys_dir;
        if (extract_nvdla_name_from_entry(pbase, sbuf, sizeof(sbuf)) &&
            (is_google_edgetpu_node_name(sbuf) || str_list_contains(class_entries, class_count, sbuf)) &&
            copy_str_bounded(out, cap, sbuf)) {
            return;
        }
    }
    const char *primary = pick_primary_edgetpu_class_entry(class_entries, class_count);
    if (primary) {
        copy_str_bounded(out, cap, primary);
    }
}

static int edgetpu_dev_link_matches(
    const char *path,
    const char *inst_name,
    const char *const *class_entries,
    size_t class_count
) {
    struct stat st;
    if (lstat(path, &st) != 0) return 0;
    if (!S_ISLNK(st.st_mode)) return 1;
    char target_base[160] = "";
    if (!read_link_basename(path, target_base, sizeof(target_base))) return 0;
    if (inst_name && strcmp(target_base, inst_name) == 0) return 1;
    if (str_list_contains(class_entries, class_count, target_base)) return 1;
    if (strcmp(target_base, "edgetpu-soc") == 0) return 1;
    return 0;
}

static void resolve_edgetpu_dev_info(
    const char *class_root,
    const char *inst_name,
    const char *const *class_entries,
    size_t class_count,
    char *dev_node_out,
    size_t dev_node_cap,
    char *primary_class_dir_out,
    size_t primary_class_dir_cap
) {
    if (dev_node_out && dev_node_cap > 0) dev_node_out[0] = '\0';
    if (primary_class_dir_out && primary_class_dir_cap > 0) primary_class_dir_out[0] = '\0';

    int found = 0;
    struct stat st;
    if (edgetpu_dev_link_matches("/dev/edgetpu", inst_name, class_entries, class_count)) {
        found = copy_str_bounded(dev_node_out, dev_node_cap, "/dev/edgetpu");
    }
    if (!found && is_safe_dev_token(inst_name)) {
        char cand[320];
        if (join_path(cand, sizeof(cand), "/dev/", inst_name) && lstat(cand, &st) == 0) {
            found = copy_str_bounded(dev_node_out, dev_node_cap, cand);
        }
    }
    if (!found) {
        for (size_t i = 0; i < class_count; i++) {
            const char *e = class_entries[i];
            if (!e || strcmp(e, "edgetpu-soc") == 0 ||
                (inst_name && strcmp(e, inst_name) == 0) || !is_safe_dev_token(e)) {
                continue;
            }
            char cand[320];
            if (join_path(cand, sizeof(cand), "/dev/", e) && lstat(cand, &st) == 0) {
                found = copy_str_bounded(dev_node_out, dev_node_cap, cand);
                break;
            }
        }
    }
    if (!found && (class_count == 0 || str_list_contains(class_entries, class_count, "edgetpu-soc"))) {
        if (lstat("/dev/edgetpu-soc", &st) == 0) {
            found = copy_str_bounded(dev_node_out, dev_node_cap, "/dev/edgetpu-soc");
        }
    }
    if (!found) {
        if (is_safe_dev_token(inst_name)) {
            (void)join_path(dev_node_out, dev_node_cap, "/dev/", inst_name);
        } else {
            (void)copy_str_bounded(dev_node_out, dev_node_cap, "/dev/edgetpu");
        }
    }

    if (class_root && class_count > 0 && primary_class_dir_out && primary_class_dir_cap > 0) {
        char link_base[160] = "";
        int have_base = 0;
        if (dev_node_out[0] != '\0') {
            if (lstat(dev_node_out, &st) == 0 && S_ISLNK(st.st_mode)) {
                have_base = read_link_basename(dev_node_out, link_base, sizeof(link_base));
            } else {
                const char *b = strrchr(dev_node_out, '/');
                have_base = copy_str_bounded(link_base, sizeof(link_base), (b && b[1]) ? (b + 1) : dev_node_out);
            }
        }
        const char *chosen = NULL;
        if (have_base && str_list_contains(class_entries, class_count, link_base)) {
            chosen = link_base;
        } else if (inst_name && str_list_contains(class_entries, class_count, inst_name)) {
            chosen = inst_name;
        } else {
            chosen = pick_primary_edgetpu_class_entry(class_entries, class_count);
        }
        if (chosen) {
            (void)join_path3(primary_class_dir_out, primary_class_dir_cap, class_root, "/", chosen);
        }
    }
}

static int read_uevent_matching_edgetpu_compatible(const char *dev_dir, char *out, size_t cap) {
    if (!out || cap == 0) return 0;
    out[0] = '\0';
    char path[PATH_MAX];
    if (!join_path(path, sizeof(path), dev_dir, "/uevent")) return 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char line[512];
    int found = 0;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "OF_COMPATIBLE_", 14) != 0) continue;
        const char *p = line + 14;
        if (!isdigit((unsigned char)*p)) continue;
        while (isdigit((unsigned char)*p)) p++;
        if (*p != '=') continue;
        char *val = (char *)(p + 1);
        size_t len = strlen(val);
        while (len > 0 && (val[len - 1] == '\n' || val[len - 1] == '\r')) val[--len] = '\0';
        if (len > 0 && is_google_edgetpu_compatible_str(val) && copy_str_bounded(out, cap, val)) {
            found = 1;
            break;
        }
    }
    fclose(f);
    return found;
}

static int read_matching_edgetpu_compatible(const char *dev_dir, char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
    char path[PATH_MAX];
    if (join_path(path, sizeof(path), dev_dir, "/of_node/compatible")) {
        FILE *f = fopen(path, "rb");
        if (f) {
            char raw[1024];
            size_t n = fread(raw, 1, sizeof(raw) - 1, f);
            int io_err = ferror(f);
            fclose(f);
            if (!io_err && n > 0) {
                raw[n] = '\0';
                size_t pos = 0;
                while (pos < n) {
                    const char *entry = raw + pos;
                    size_t elen = strlen(entry);
                    if (elen > 0 && is_google_edgetpu_compatible_str(entry)) {
                        return copy_str_bounded(buf, cap, entry);
                    }
                    pos += elen + 1;
                }
            }
            return 0;
        }
    }
    return read_uevent_matching_edgetpu_compatible(dev_dir, buf, cap);
}

static int is_google_edgetpu_platform_node(const char *pdir, const char *entry) {
    char node_name[256] = "";
    resolve_nvdla_name(pdir, entry, node_name, sizeof(node_name));
    if (!is_google_edgetpu_node_name(node_name)) return 0;
    char compat[256] = "";
    if (read_dt_compatible(pdir, compat, sizeof(compat)) ||
        read_uevent_field(pdir, "OF_COMPATIBLE_0=", compat, sizeof(compat))) {
        return (strncmp(compat, "google,", 7) == 0);
    }
    return 1;
}

static int read_edgetpu_bounded_attr(
    const char *phys_dir,
    const char *primary_class_dir,
    const char *attr_suffix,
    char *buf,
    size_t cap
) {
    char fpath[PATH_MAX];
    if (join_path(fpath, sizeof(fpath), phys_dir, attr_suffix) &&
        read_file_str_ex(fpath, buf, cap, 1)) {
        return 1;
    }
    if (primary_class_dir && primary_class_dir[0] != '\0' &&
        join_path(fpath, sizeof(fpath), primary_class_dir, attr_suffix) &&
        read_file_str_ex(fpath, buf, cap, 1)) {
        return 1;
    }
    return 0;
}

static void append_edgetpu_device(
    ErlNifEnv *env,
    const char *phys_dir,
    const char *inst_name,
    int is_pci,
    unsigned int phase,
    const char *state_atom,
    const char *subsystem_name,
    const char *dev_node,
    int warn_missing_dev_node,
    const char *primary_class_dir,
    const char *matched_compat,
    const char *drv_fallback,
    const char *drv_ver_fallback,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list
) {
    ERL_NIF_TERM dev = enif_make_new_map(env);
    ERL_NIF_TERM details = enif_make_new_map(env);
    ERL_NIF_TERM groups = enif_make_list(env, 0);

    map_put(env, &dev, "id", make_bin(env, phys_dir));
    map_put(env, &dev, "name", make_bin(env, inst_name));
    map_put(env, &dev, "bus", enif_make_atom(env, is_pci ? "pci" : "soc"));
    map_put(env, &dev, "phase", enif_make_uint(env, phase));
    map_put(env, &dev, "state", enif_make_atom(env, state_atom));
    map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, subsystem_name));

    if (is_pci) {
        attach_pci_info(env, phys_dir, &dev);
    }
    if (primary_class_dir && primary_class_dir[0] != '\0') {
        attach_dev_major_minor(env, primary_class_dir, &details);
    }
    if (dev_node && dev_node[0] != '\0') {
        if (warn_missing_dev_node) {
            attach_device_node_access(env, dev_node, &dev, warnings_list);
        } else {
            struct stat st;
            if (lstat(dev_node, &st) == 0) {
                map_put(env, &dev, "device_path", make_bin(env, dev_node));
                int ok = (access(dev_node, R_OK | W_OK) == 0);
                map_put(env, &dev, "accessible", enif_make_atom(env, ok ? "true" : "false"));
            }
        }
    }

    attach_numa_node(env, phys_dir, &dev);
    char drv_name[128] = "";
    read_driver_and_version(env, phys_dir, &dev, drv_name, sizeof(drv_name));
    if (drv_name[0] == '\0' && drv_fallback && drv_fallback[0] != '\0') {
        map_put(env, &dev, "driver", make_bin(env, drv_fallback));
        if (drv_ver_fallback && drv_ver_fallback[0] != '\0') {
            map_put(env, &dev, "driver_version", make_bin(env, drv_ver_fallback));
        }
    }
    read_iommu_group_into_list(env, phys_dir, &groups);
    read_devfreq_info(env, phys_dir, &dev);

    char sbuf[256] = "";
    char ftype[64] = "";
    char fpath[PATH_MAX];
    if (join_path(fpath, sizeof(fpath), phys_dir, "/modalias") && read_file_str(fpath, sbuf, sizeof(sbuf))) {
        map_put_bin_key(env, &details, "linux.modalias", make_bin(env, sbuf));
    }
    if (matched_compat && matched_compat[0] != '\0') {
        map_put_bin_key(env, &details, "dt.compatible", make_bin(env, matched_compat));
    } else if (read_matching_edgetpu_compatible(phys_dir, sbuf, sizeof(sbuf)) ||
               read_dt_compatible(phys_dir, sbuf, sizeof(sbuf)) ||
               read_uevent_field(phys_dir, "OF_COMPATIBLE_0=", sbuf, sizeof(sbuf))) {
        map_put_bin_key(env, &details, "dt.compatible", make_bin(env, sbuf));
    }
    if (join_path(fpath, sizeof(fpath), phys_dir, "/power/runtime_status") &&
        read_file_str(fpath, sbuf, sizeof(sbuf))) {
        map_put_bin_key(env, &details, "linux.power_runtime_status", make_bin(env, sbuf));
    }
    if (read_edgetpu_bounded_attr(phys_dir, primary_class_dir, "/firmware_version", sbuf, sizeof(sbuf))) {
        map_put_bin_key(env, &details, "edgetpu.firmware_version", make_bin(env, sbuf));
    }
    if (read_edgetpu_bounded_attr(phys_dir, primary_class_dir, "/firmware_type", ftype, sizeof(ftype))) {
        map_put_bin_key(env, &details, "edgetpu.firmware_type", make_bin(env, ftype));
    }

    map_put(env, &dev, "iommu_groups", groups);
    map_put(env, &dev, "details", details);
    *devices_list = enif_make_list_cell(env, dev, *devices_list);
}

static void probe_linux_edgetpu_class(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    const char *class_root = "/sys/class/edgetpu";
    DirEntryList entries;
    if (!read_sorted_sysfs_dir(class_root, "edgetpu", env, warnings_list, complete, &entries)) return;
    if (entries.count == 0) {
        free_dir_entry_list(&entries);
        return;
    }

    char **phys_for_entry = (char **)enif_alloc(entries.count * sizeof(char *));
    char **unique_phys = (char **)enif_alloc(entries.count * sizeof(char *));
    const char **group_entries = (const char **)enif_alloc(entries.count * sizeof(const char *));
    if (!phys_for_entry || !unique_phys || !group_entries) {
        if (phys_for_entry) enif_free(phys_for_entry);
        if (unique_phys) enif_free(unique_phys);
        if (group_entries) enif_free(group_entries);
        free_dir_entry_list(&entries);
        emit_dir_warning("sysfs_alloc_error:", "edgetpu", env, warnings_list, complete);
        return;
    }
    memset(phys_for_entry, 0, entries.count * sizeof(char *));
    size_t unique_count = 0;
    int alloc_err = 0;

    for (size_t i = 0; i < entries.count; i++) {
        char cdir[PATH_MAX];
        char phys_dir[PATH_MAX];
        if (!join_path3(cdir, sizeof(cdir), class_root, "/", entries.names[i]) ||
            !resolve_edgetpu_class_phys_dir(cdir, phys_dir, sizeof(phys_dir))) {
            *warnings_list = enif_make_list_cell(env, make_bin(env, "vanished_sysfs_device:edgetpu"), *warnings_list);
            continue;
        }
        size_t plen = strlen(phys_dir);
        char *dup = (char *)enif_alloc(plen + 1);
        if (!dup) {
            alloc_err = 1;
            break;
        }
        memcpy(dup, phys_dir, plen + 1);
        phys_for_entry[i] = dup;

        int seen = 0;
        for (size_t j = 0; j < unique_count; j++) {
            if (strcmp(unique_phys[j], dup) == 0) {
                seen = 1;
                break;
            }
        }
        if (!seen) {
            unique_phys[unique_count++] = dup;
        }
    }

    if (alloc_err) {
        emit_dir_warning("sysfs_alloc_error:", "edgetpu", env, warnings_list, complete);
    } else {
        if (unique_count > 1) {
            qsort(unique_phys, unique_count, sizeof(char *), cmp_cstr_ptr);
        }
        for (size_t u = 0; u < unique_count; u++) {
            const char *phys_dir = unique_phys[u];
            size_t gcount = 0;
            for (size_t i = 0; i < entries.count; i++) {
                if (phys_for_entry[i] && strcmp(phys_for_entry[i], phys_dir) == 0) {
                    group_entries[gcount++] = entries.names[i];
                }
            }
            if (gcount == 0) continue;

            int is_pci = is_pci_device_dir(phys_dir);
            char inst_name[256] = "";
            char dev_node[320] = "";
            char primary_class_dir[PATH_MAX] = "";
            resolve_edgetpu_class_name(phys_dir, is_pci, group_entries, gcount, inst_name, sizeof(inst_name));
            resolve_edgetpu_dev_info(
                class_root, inst_name, group_entries, gcount,
                dev_node, sizeof(dev_node),
                primary_class_dir, sizeof(primary_class_dir)
            );
            append_edgetpu_device(
                env, phys_dir, inst_name, is_pci, 1, "ready", "edgetpu",
                dev_node[0] ? dev_node : NULL, 1,
                primary_class_dir[0] ? primary_class_dir : NULL,
                NULL, NULL, NULL,
                devices_list, warnings_list
            );
        }
    }

    for (size_t i = 0; i < entries.count; i++) {
        if (phys_for_entry[i]) enif_free(phys_for_entry[i]);
    }
    enif_free(phys_for_entry);
    enif_free(unique_phys);
    enif_free(group_entries);
    free_dir_entry_list(&entries);
}

static void probe_linux_edgetpu_platform_driver(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    const char *drv_dir = "/sys/bus/platform/drivers/edgetpu_platform";
    DirEntryList entries;
    if (!read_sorted_sysfs_dir(drv_dir, "edgetpu_platform", env, warnings_list, complete, &entries)) return;

    char ver_path[PATH_MAX];
    char drv_ver_fallback[128] = "";
    if (join_path(ver_path, sizeof(ver_path), drv_dir, "/module/version")) {
        (void)read_file_str(ver_path, drv_ver_fallback, sizeof(drv_ver_fallback));
    }

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        if (strcmp(dname, "module") == 0) continue;
        char entry_path[PATH_MAX];
        char phys_dir[PATH_MAX];
        if (!join_path3(entry_path, sizeof(entry_path), drv_dir, "/", dname)) continue;
        if (!is_sysfs_device_symlink(entry_path)) continue;
        if (!resolve_sysfs_realpath_buf(entry_path, phys_dir, sizeof(phys_dir))) continue;

        char inst_name[256] = "";
        char dev_node[320] = "";
        resolve_nvdla_name(phys_dir, dname, inst_name, sizeof(inst_name));
        resolve_edgetpu_dev_info(NULL, inst_name, NULL, 0, dev_node, sizeof(dev_node), NULL, 0);

        append_edgetpu_device(
            env, phys_dir, inst_name, 0, 1, "ready", "platform",
            dev_node[0] ? dev_node : NULL, 1,
            NULL, NULL,
            "edgetpu_platform", drv_ver_fallback[0] ? drv_ver_fallback : NULL,
            devices_list, warnings_list
        );
    }
    free_dir_entry_list(&entries);
}

static void probe_linux_platform_edgetpu(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    const char *plat_dir = "/sys/bus/platform/devices";
    DirEntryList entries;
    if (!read_sorted_sysfs_dir(plat_dir, "platform", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        char pdir[PATH_MAX];
        if (!join_path3(pdir, sizeof(pdir), plat_dir, "/", dname)) continue;

        char matched_compat[256] = "";
        int is_match = read_matching_edgetpu_compatible(pdir, matched_compat, sizeof(matched_compat));
        if (!is_match) {
            char drv_link[PATH_MAX];
            char drv_base[128] = "";
            if (join_path(drv_link, sizeof(drv_link), pdir, "/driver") &&
                read_link_basename(drv_link, drv_base, sizeof(drv_base)) &&
                is_google_edgetpu_driver(drv_base)) {
                is_match = 1;
            } else if (is_google_edgetpu_platform_node(pdir, dname)) {
                is_match = 1;
            }
        }
        if (!is_match) continue;

        char phys_dir[PATH_MAX];
        if (!resolve_sysfs_realpath_buf(pdir, phys_dir, sizeof(phys_dir))) continue;

        char inst_name[256] = "";
        resolve_nvdla_name(phys_dir, dname, inst_name, sizeof(inst_name));

        char drv_link[PATH_MAX];
        char drv_base[128] = "";
        int has_driver = (join_path(drv_link, sizeof(drv_link), phys_dir, "/driver") &&
                          read_link_basename(drv_link, drv_base, sizeof(drv_base)));

        const char *state_atom = "unknown";
        char dev_node[320] = "";
        int attach_dev = 0;
        if (has_driver) {
            struct stat st;
            resolve_edgetpu_dev_info(NULL, inst_name, NULL, 0, dev_node, sizeof(dev_node), NULL, 0);
            if (dev_node[0] != '\0' && lstat(dev_node, &st) == 0) {
                state_atom = "ready";
                attach_dev = 1;
            }
        }

        append_edgetpu_device(
            env, phys_dir, inst_name, 0, 2, state_atom, "platform",
            attach_dev ? dev_node : NULL, 0,
            NULL, matched_compat[0] ? matched_compat : NULL,
            NULL, NULL,
            devices_list, warnings_list
        );
    }
    free_dir_entry_list(&entries);
}

static void probe_linux_remoteproc_cdsp(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DirEntryList entries;
    if (!read_sorted_sysfs_dir("/sys/class/remoteproc", "remoteproc", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        char rdir[PATH_MAX];
        char fpath[PATH_MAX];
        char rname[64] = "";
        if (!join_path(rdir, sizeof(rdir), "/sys/class/remoteproc/", dname)) continue;
        if (!join_path(fpath, sizeof(fpath), rdir, "/name")) continue;
        if (!read_file_str(fpath, rname, sizeof(rname))) continue;
        if (!is_qcom_cdsp_name(rname)) continue;

        char dev_link[PATH_MAX];
        char phys_dir[PATH_MAX];
        if (!join_path(dev_link, sizeof(dev_link), rdir, "/device")) continue;
        if (!resolve_sysfs_realpath_buf(dev_link, phys_dir, sizeof(phys_dir))) {
            if (!resolve_sysfs_realpath_buf(rdir, phys_dir, sizeof(phys_dir))) continue;
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM groups = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, rname));
        map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "remoteproc"));
        map_put_bin_key(env, &details, "remoteproc.name", make_bin(env, rname));

        char rstate[64] = "";
        if (join_path(fpath, sizeof(fpath), rdir, "/state") && read_file_str(fpath, rstate, sizeof(rstate))) {
            map_put_bin_key(env, &details, "remoteproc.state", make_bin(env, rstate));
            if (strcmp(rstate, "running") == 0 || strcmp(rstate, "attached") == 0) {
                map_put(env, &dev, "state", enif_make_atom(env, "ready"));
            } else if (strcmp(rstate, "offline") == 0 || strcmp(rstate, "detached") == 0) {
                map_put(env, &dev, "state", enif_make_atom(env, "offline"));
            } else if (strcmp(rstate, "crashed") == 0) {
                map_put(env, &dev, "state", enif_make_atom(env, "crashed"));
            } else {
                map_put(env, &dev, "state", enif_make_atom(env, "unknown"));
            }
        } else {
            map_put(env, &dev, "state", enif_make_atom(env, "unknown"));
        }

        char fwbuf[128] = "";
        if (join_path(fpath, sizeof(fpath), rdir, "/firmware") && read_file_str(fpath, fwbuf, sizeof(fwbuf))) {
            map_put_bin_key(env, &details, "remoteproc.firmware", make_bin(env, fwbuf));
        }

        attach_numa_node(env, phys_dir, &dev);
        read_driver_and_version(env, phys_dir, &dev, NULL, 0);
        read_iommu_group_into_list(env, phys_dir, &groups);

        char compat[128] = "";
        if (read_dt_compatible(phys_dir, compat, sizeof(compat))) {
            map_put_bin_key(env, &details, "dt.compatible", make_bin(env, compat));
        }

        char dev_node[128];
        char sec_node[128];
        struct stat st;
        int has_primary = (join_path(dev_node, sizeof(dev_node), "/dev/fastrpc-", rname) && lstat(dev_node, &st) == 0);
        int has_sec = (join_path3(sec_node, sizeof(sec_node), "/dev/fastrpc-", rname, "-secure") && lstat(sec_node, &st) == 0);
        if (has_primary) {
            attach_device_node_access(env, dev_node, &dev, warnings_list);
            if (has_sec) {
                map_put_bin_key(env, &details, "fastrpc.secure_device_path", make_bin(env, sec_node));
            }
        } else if (has_sec) {
            attach_device_node_access(env, sec_node, &dev, warnings_list);
            map_put_bin_key(env, &details, "fastrpc.secure_device_path", make_bin(env, sec_node));
        } else if (join_path(dev_node, sizeof(dev_node), "/dev/fastrpc-", rname)) {
            attach_device_node_access(env, dev_node, &dev, warnings_list);
        }

        map_put(env, &dev, "iommu_groups", groups);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    free_dir_entry_list(&entries);
}

static int is_cloud_tpu_vfio_pci(uint16_t vid, uint16_t did) {
    /* Google Cloud TPU v5p, v5e, v6e, and 7x operate natively via vfio-pci. */
    return (vid == 0x1ae0u &&
            (did == 0x0062u || did == 0x0063u || did == 0x006fu || did == 0x0076u));
}

static void probe_linux_pci_allowlist(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DirEntryList entries;
    if (!read_sorted_sysfs_dir("/sys/bus/pci/devices", "pci", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        char pdir[PATH_MAX];
        char vpath[PATH_MAX];
        char dpath[PATH_MAX];
        if (!join_path(pdir, sizeof(pdir), "/sys/bus/pci/devices/", dname)) continue;
        if (!join_path(vpath, sizeof(vpath), pdir, "/vendor")) continue;
        if (!join_path(dpath, sizeof(dpath), pdir, "/device")) continue;

        uint64_t vid = 0, did = 0, sdid = 0, pclass = 0;
        if (!read_file_u64_base(vpath, 16, &vid) || !read_file_u64_base(dpath, 16, &did)) continue;
        char sdpath[PATH_MAX];
        if (join_path(sdpath, sizeof(sdpath), pdir, "/subsystem_device")) {
            (void)read_file_u64_base(sdpath, 16, &sdid);
        }
        if (!is_known_npu_pci((uint16_t)vid, (uint16_t)did, (uint16_t)sdid)) continue;
        char cpath[PATH_MAX];
        if (join_path(cpath, sizeof(cpath), pdir, "/class") &&
            read_file_u64_base(cpath, 16, &pclass) && ((pclass >> 16) & 0xffu) == 0x06u) {
            /* Never classify PCI bridges / root ports (base class 0x06) as NPUs. */
            continue;
        }

        char phys_dir[PATH_MAX];
        if (!resolve_sysfs_realpath_buf(pdir, phys_dir, sizeof(phys_dir))) continue;

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM groups = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, dname));
        map_put(env, &dev, "bus", enif_make_atom(env, "pci"));
        map_put(env, &dev, "phase", enif_make_uint(env, 2));
        map_put(env, &dev, "state", enif_make_atom(env, "unknown"));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "pci"));

        attach_pci_info(env, phys_dir, &dev);
        attach_numa_node(env, phys_dir, &dev);
        char drv_name[128] = "";
        read_driver_and_version(env, phys_dir, &dev, drv_name, sizeof(drv_name));
        uint64_t iommu_gid = 0;
        int has_iommu = read_iommu_group_id(phys_dir, &iommu_gid);
        if (has_iommu) {
            groups = enif_make_list_cell(env, enif_make_uint64(env, iommu_gid), groups);
        }

        /* Google Cloud TPU v5p/v5e/v6e/7x run natively in userspace via vfio-pci
           (legacy group /dev/vfio/<gid>, legacy noiommu /dev/vfio/noiommu-<gid>,
           or cdev /dev/vfio/devices/<vdev> + /dev/iommu). */
        if (is_cloud_tpu_vfio_pci((uint16_t)vid, (uint16_t)did) &&
            strcmp(drv_name, "vfio-pci") == 0) {
            char best_vdev[128] = "";
            char vdev_dir[PATH_MAX];
            if (join_path(vdev_dir, sizeof(vdev_dir), phys_dir, "/vfio-dev")) {
                DIR *vd = opendir(vdev_dir);
                if (vd) {
                    struct dirent *vent;
                    while ((vent = readdir(vd)) != NULL) {
                        if (vent->d_name[0] == '.') continue;
                        if (best_vdev[0] == '\0' || strcmp(vent->d_name, best_vdev) < 0) {
                            copy_str_bounded(best_vdev, sizeof(best_vdev), vent->d_name);
                        }
                    }
                    closedir(vd);
                    if (best_vdev[0] != '\0') {
                        map_put_bin_key(env, &details, "linux.vfio_device", make_bin(env, best_vdev));
                    }
                }
            }

            struct stat st;
            char vfio_node[128] = "";
            char noiommu_node[128] = "";
            char cdev_node[256] = "";
            int found_legacy = 0;
            if (has_iommu) {
                snprintf(vfio_node, sizeof(vfio_node), "/dev/vfio/%llu", (unsigned long long)iommu_gid);
                snprintf(noiommu_node, sizeof(noiommu_node), "/dev/vfio/noiommu-%llu", (unsigned long long)iommu_gid);
                if (lstat(vfio_node, &st) == 0) {
                    found_legacy = 1;
                } else if (lstat(noiommu_node, &st) == 0) {
                    copy_str_bounded(vfio_node, sizeof(vfio_node), noiommu_node);
                    found_legacy = 1;
                }
            }
            int found_cdev = (!found_legacy && best_vdev[0] != '\0' &&
                              join_path(cdev_node, sizeof(cdev_node), "/dev/vfio/devices/", best_vdev) &&
                              lstat(cdev_node, &st) == 0);

            if (found_legacy) {
                map_put(env, &dev, "device_path", make_bin(env, vfio_node));
                int grp_rw = (access(vfio_node, R_OK | W_OK) == 0);
                int ctl_rw = 0;
                if (lstat("/dev/vfio/vfio", &st) == 0) {
                    ctl_rw = (access("/dev/vfio/vfio", R_OK | W_OK) == 0);
                } else {
                    *warnings_list = enif_make_list_cell(
                        env, make_bin(env, "missing_device_node:/dev/vfio/vfio"), *warnings_list);
                }
                map_put(env, &dev, "accessible", enif_make_atom(env, (grp_rw && ctl_rw) ? "true" : "false"));
                map_put(env, &dev, "state", enif_make_atom(env, "ready"));
            } else if (found_cdev) {
                map_put(env, &dev, "device_path", make_bin(env, cdev_node));
                int dev_rw = (access(cdev_node, R_OK | W_OK) == 0);
                int is_noiommu_cdev = (strncmp(best_vdev, "noiommu-", 8) == 0);
                int iommu_rw = 1;
                if (!is_noiommu_cdev) {
                    if (lstat("/dev/iommu", &st) == 0) {
                        iommu_rw = (access("/dev/iommu", R_OK | W_OK) == 0);
                    } else {
                        iommu_rw = 0;
                        *warnings_list = enif_make_list_cell(
                            env, make_bin(env, "missing_device_node:/dev/iommu"), *warnings_list);
                    }
                }
                map_put(env, &dev, "accessible", enif_make_atom(env, (dev_rw && iommu_rw) ? "true" : "false"));
                map_put(env, &dev, "state", enif_make_atom(env, "ready"));
            } else if (has_iommu) {
                char wbuf[192];
                if (join_path(wbuf, sizeof(wbuf), "missing_device_node:", vfio_node)) {
                    *warnings_list = enif_make_list_cell(env, make_bin(env, wbuf), *warnings_list);
                }
            } else if (best_vdev[0] != '\0' && join_path(cdev_node, sizeof(cdev_node), "/dev/vfio/devices/", best_vdev)) {
                char wbuf[320];
                if (join_path(wbuf, sizeof(wbuf), "missing_device_node:", cdev_node)) {
                    *warnings_list = enif_make_list_cell(env, make_bin(env, wbuf), *warnings_list);
                }
            }
        }

        map_put(env, &dev, "iommu_groups", groups);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    free_dir_entry_list(&entries);
}

static void probe_linux_usb_allowlist(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DirEntryList entries;
    if (!read_sorted_sysfs_dir("/sys/bus/usb/devices", "usb", env, warnings_list, complete, &entries)) return;

    for (size_t i = 0; i < entries.count; i++) {
        const char *dname = entries.names[i];
        if (strchr(dname, ':') != NULL || strncmp(dname, "usb", 3) == 0) continue;

        char udir[PATH_MAX];
        char vpath[PATH_MAX];
        char ppath[PATH_MAX];
        if (!join_path(udir, sizeof(udir), "/sys/bus/usb/devices/", dname)) continue;
        if (!join_path(vpath, sizeof(vpath), udir, "/idVendor")) continue;
        if (!join_path(ppath, sizeof(ppath), udir, "/idProduct")) continue;

        uint64_t vid = 0, pid = 0;
        if (!read_file_u64_base(vpath, 16, &vid) || !read_file_u64_base(ppath, 16, &pid)) continue;
        if (!is_known_npu_usb((uint16_t)vid, (uint16_t)pid)) continue;

        char phys_dir[PATH_MAX];
        if (!resolve_sysfs_realpath_buf(udir, phys_dir, sizeof(phys_dir))) continue;

        uint64_t busnum = 0, devnum = 0;
        char bpath[PATH_MAX], npath[PATH_MAX];
        if (!join_path(bpath, sizeof(bpath), phys_dir, "/busnum")) continue;
        if (!join_path(npath, sizeof(npath), phys_dir, "/devnum")) continue;
        int has_bus = read_file_u64_base(bpath, 10, &busnum);
        int has_dev = read_file_u64_base(npath, 10, &devnum);
        if (!has_bus || !has_dev || busnum == 0 || devnum == 0) continue;

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM usb = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, dname));
        map_put(env, &dev, "bus", enif_make_atom(env, "usb"));
        map_put(env, &dev, "phase", enif_make_uint(env, 2));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "usb"));

        map_put(env, &usb, "vendor_id", enif_make_uint64(env, vid & 0xffffu));
        map_put(env, &usb, "product_id", enif_make_uint64(env, pid & 0xffffu));
        map_put(env, &usb, "bus_number", enif_make_uint64(env, busnum));
        map_put(env, &usb, "device_address", enif_make_uint64(env, devnum));
        map_put(env, &usb, "port_path", make_bin(env, dname));

        char fpath[PATH_MAX];
        char sbuf[128] = "";
        uint64_t uv = 0;

        if (join_path(fpath, sizeof(fpath), phys_dir, "/bcdDevice") && read_file_u64_base(fpath, 16, &uv))
            map_put(env, &usb, "bcd_device", enif_make_uint64(env, uv & 0xffffu));

        if (join_path(fpath, sizeof(fpath), phys_dir, "/version") && read_file_str(fpath, sbuf, sizeof(sbuf)))
            map_put(env, &usb, "version_raw", make_bin(env, sbuf));

        if (join_path(fpath, sizeof(fpath), phys_dir, "/speed") && read_file_str(fpath, sbuf, sizeof(sbuf)))
            map_put(env, &usb, "speed_mbps_raw", make_bin(env, sbuf));

        if (join_path(fpath, sizeof(fpath), phys_dir, "/manufacturer") && read_file_str(fpath, sbuf, sizeof(sbuf)))
            map_put_bin_key(env, &details, "usb.vendor_string", make_bin(env, sbuf));

        if (join_path(fpath, sizeof(fpath), phys_dir, "/product") && read_file_str(fpath, sbuf, sizeof(sbuf)))
            map_put_bin_key(env, &details, "usb.product_string", make_bin(env, sbuf));

        char dev_node[64];
        snprintf(dev_node, sizeof(dev_node), "/dev/bus/usb/%03llu/%03llu",
                 (unsigned long long)busnum, (unsigned long long)devnum);
        attach_device_node_access(env, dev_node, &dev, warnings_list);

        map_put(env, &dev, "usb", usb);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    free_dir_entry_list(&entries);
}

static ERL_NIF_TERM probe_linux(ErlNifEnv *env) {
    struct stat st;
    if (stat("/sys", &st) != 0) {
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "sysfs_unavailable"));
    }

    ERL_NIF_TERM root = enif_make_new_map(env);
    map_put(env, &root, "os", make_host_os(env));
    map_put(env, &root, "arch", make_host_arch(env));
    add_kernel_release(env, &root);

    ERL_NIF_TERM devices = enif_make_list(env, 0);
    ERL_NIF_TERM warnings = enif_make_list(env, 0);
    int complete = 1;

    /* Phase 1: Bound NPU devices across kernel subsystems */
    probe_linux_accel(env, &devices, &warnings, &complete);
    probe_linux_hailo(env, &devices, &warnings, &complete);
    probe_linux_chardev_class(env, "hailo1x", NULL, 0, 1, &devices, &warnings, &complete);
    probe_linux_chardev_class(env, "apex", NULL, 0, 0, &devices, &warnings, &complete);
    probe_linux_chardev_class(env, "tenstorrent", NULL, 1, 0, &devices, &warnings, &complete);
    probe_linux_chardev_class(env, "metis", NULL, 0, 0, &devices, &warnings, &complete);
    probe_linux_chardev_class(env, "memx_pcie", NULL, 0, 0, &devices, &warnings, &complete);
    probe_linux_chardev_class(env, "habanalabs", "hl_controlD", 0, 0, &devices, &warnings, &complete);
    probe_linux_rknpu_bsp(env, &devices, &warnings, &complete);
    probe_linux_armchina_aipu(env, &devices, &warnings, &complete);
    probe_linux_tegra_nvdla(env, &devices, &warnings, &complete);
    probe_linux_edgetpu_class(env, &devices, &warnings, &complete);
    probe_linux_edgetpu_platform_driver(env, &devices, &warnings, &complete);
    probe_linux_remoteproc_cdsp(env, &devices, &warnings, &complete);

    /* Phase 2: Explicit-allowlist platform, PCI, and USB discovery (deduped in Erlang normalizer) */
    probe_linux_platform_nvdla(env, &devices, &warnings, &complete);
    probe_linux_platform_edgetpu(env, &devices, &warnings, &complete);
    probe_linux_pci_allowlist(env, &devices, &warnings, &complete);
    probe_linux_usb_allowlist(env, &devices, &warnings, &complete);

    ERL_NIF_TERM ordered_devices = devices;
    if (!enif_make_reverse_list(env, devices, &ordered_devices)) {
        ordered_devices = devices;
    }
    ERL_NIF_TERM ordered_warnings = warnings;
    if (!enif_make_reverse_list(env, warnings, &ordered_warnings)) {
        ordered_warnings = warnings;
    }

    map_put(env, &root, "complete", enif_make_atom(env, complete ? "true" : "false"));
    map_put(env, &root, "warnings", ordered_warnings);
    map_put(env, &root, "raw_devices", ordered_devices);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), root);
}

#endif /* __linux__ */

/* ---------------- NIF Entrypoints ---------------- */

static ERL_NIF_TERM nif_is_loaded(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    return enif_make_atom(env, "true");
}

static ERL_NIF_TERM nif_probe_raw(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argv;
    if (argc != 0) return enif_make_badarg(env);
#if defined(__APPLE__)
    return probe_macos(env);
#elif defined(__linux__)
    return probe_linux(env);
#else
    return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "unsupported_os"));
#endif
}

static int on_load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)env;
    (void)priv_data;
    (void)load_info;
    return 0;
}

static int on_upgrade(ErlNifEnv *env, void **priv_data, void **old_priv_data, ERL_NIF_TERM load_info) {
    (void)env;
    (void)priv_data;
    (void)old_priv_data;
    (void)load_info;
    return 0;
}

static ErlNifFunc nif_funcs[] = {
    {"is_loaded", 0, nif_is_loaded, 0},
    {"probe_raw", 0, nif_probe_raw, ERL_NIF_DIRTY_JOB_IO_BOUND}
};

ERL_NIF_INIT(silico_npu_nif, nif_funcs, on_load, NULL, on_upgrade, NULL)
