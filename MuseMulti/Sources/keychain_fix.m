//
//  keychain_fix.m
//  Muse 分身兼容层（被注入到 Muse.real 进程中）
//
//  背景：Muse 启动/登录时会校验自身的 keychain-access-groups 权限（SecTaskCopyValueForEntitlement），
//  克隆副本是 ad-hoc 签名，无法携带 Meta 的受限权限，于是被判定为“未经 Meta 签名的副本”而拒绝保存登录信息。
//
//  本 dylib 做三件事（只作用于分身进程，不修改原版 Muse）：
//  1. 伪造 SecTaskCopyValueForEntitlement / SecCodeCopySigningInformation 返回的权限与团队信息，
//     让分身通过应用自身的“已授权副本”检查；
//  2. 拦截 SecItem* / SecKeyCreateRandomKey：去掉分身无权使用的 kSecAttrAccessGroup、
//     kSecUseDataProtectionKeychain、kSecAttrSynchronizable，改走默认登录钥匙串；
//  3. 给 service / account 统一追加 ".museN" 后缀，让每个分身的钥匙串条目与原版及其他分身完全隔离。
//
//  构建：clang -dynamiclib -O2 -arch arm64 -arch x86_64 keychain_fix.m \
//          -framework CoreFoundation -framework Security -o libMuseMultiFix.dylib
//

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <Security/SecTask.h>
#import <Security/SecCode.h>
#import <Security/CodeSigning.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>
#import <limits.h>
#import <sys/mman.h>

#pragma mark - 日志

static FILE *g_log = NULL;
static char g_suffix[32] = ".muse0";
static int g_inited = 0;

static void fix_log(const char *fmt, ...) {
    if (!g_log) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(g_log, fmt, ap);
    va_end(ap);
    fflush(g_log);
}

#pragma mark - 原始函数指针

static CFTypeRef (*orig_SecTaskCopyValueForEntitlement)(SecTaskRef, CFStringRef, CFErrorRef *) = NULL;
static OSStatus (*orig_SecCodeCopySigningInformation)(SecCodeRef, SecCSFlags, CFDictionaryRef *) = NULL;
static OSStatus (*orig_SecItemAdd)(CFDictionaryRef, CFTypeRef *) = NULL;
static OSStatus (*orig_SecItemCopyMatching)(CFDictionaryRef, CFTypeRef *) = NULL;
static OSStatus (*orig_SecItemUpdate)(CFDictionaryRef, CFDictionaryRef) = NULL;
static OSStatus (*orig_SecItemDelete)(CFDictionaryRef) = NULL;
static SecKeyRef (*orig_SecKeyCreateRandomKey)(CFDictionaryRef, CFErrorRef *) = NULL;

static uint64_t read_uleb(const uint8_t **pp) {
    uint64_t result = 0;
    int bit = 0;
    const uint8_t *p = *pp;
    uint8_t b;
    do {
        b = *p++;
        result |= ((uint64_t)(b & 0x7F)) << bit;
        bit += 7;
    } while ((b & 0x80) != 0);
    *pp = p;
    return result;
}

/// 在导出 trie 中查找符号，返回相对镜像基址的偏移；找不到返回 0。
/// 节点格式：terminalSize(uleb) + terminal + childCount(uleb) + 若干(edge 字符串 + uleb 子节点偏移)
static void *find_export_in_trie(const uint8_t *trie, size_t trieSize, const char *sym) {
    const uint8_t *p = trie;
    const uint8_t *end = trie + trieSize;
    const char *s = sym;
    for (;;) {
        uint64_t termSize = read_uleb(&p);
        const uint8_t *term = p;
        p += termSize;
        if (p >= end) return NULL;
        if (termSize > 0 && *s == 0) {
            const uint8_t *q = term;
            uint64_t flags = read_uleb(&q);
            if (flags & 0x08) return NULL; // re-export
            if (flags & 0x03) return NULL; // absolute / thread-local
            uint64_t addr = read_uleb(&q);
            return (void *)(uintptr_t)addr;
        }
        if (*s == 0) return NULL;
        uint64_t nchildren = read_uleb(&p);
        int found = 0;
        for (uint64_t i = 0; i < nchildren; i++) {
            if (p >= end) return NULL;
            const char *edge = (const char *)p;
            size_t maxLen = (size_t)(end - p);
            size_t elen = strnlen(edge, maxLen);
            if (elen == 0 || elen >= maxLen) return NULL;
            if (!found && strncmp(s, edge, elen) == 0) {
                s += elen;
                const uint8_t *np = (const uint8_t *)edge + elen + 1;
                uint64_t off = read_uleb(&np);
                if (off >= trieSize) return NULL;
                p = trie + off;
                found = 1;
                break;
            }
            const uint8_t *np = (const uint8_t *)edge + elen + 1;
            (void)read_uleb(&np);
            p = np;
        }
        if (!found) return NULL;
    }
}

static int page_is_mapped(const void *addr) {
    unsigned char vec = 0;
    uintptr_t page = (uintptr_t)addr & ~(uintptr_t)0xFFF;
    return mincore((void *)page, 4096, (char *)&vec) == 0;
}

/// 解析 Security.framework 中原始函数地址。
/// 注意：DYLD_INTERPOSE 生效时，dlsym / NSLookupSymbolInImage 都会被 dyld 重定向回替换函数，
/// 造成无限递归，因此直接解析 Security.framework 镜像的导出 trie（不经过符号绑定）。
static void *lookup_original(const char *name) {
    static const char *kFrameworkPath = "/Security.framework/Versions/A/Security";
    char sym[256];
    snprintf(sym, sizeof(sym), "_%s", name); // Mach-O 导出符号带前导下划线
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *imgName = _dyld_get_image_name(i);
        if (!imgName || !strstr(imgName, kFrameworkPath)) continue;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const struct load_command *lc = (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
        uint32_t exportOff = 0, exportSize = 0;
        uint64_t linkeditVmaddr = 0, linkeditFileoff = 0;
        for (uint32_t c = 0; c < mh->ncmds; c++) {
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
                if (strncmp(sg->segname, "__LINKEDIT", 16) == 0) {
                    linkeditVmaddr = sg->vmaddr;
                    linkeditFileoff = sg->fileoff;
                }
            } else if (lc->cmd == LC_DYLD_EXPORTS_TRIE) {
                const struct linkedit_data_command *ed = (const struct linkedit_data_command *)lc;
                if (ed->dataoff && ed->datasize) {
                    exportOff = ed->dataoff;
                    exportSize = ed->datasize;
                }
            } else if (lc->cmd == LC_DYLD_INFO_ONLY || lc->cmd == LC_DYLD_INFO) {
                const struct dyld_info_command *di = (const struct dyld_info_command *)lc;
                if (!exportOff && di->export_off && di->export_size) {
                    exportOff = di->export_off;
                    exportSize = di->export_size;
                }
            }
            lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
        }
        if (!exportOff || !exportSize) continue;

        // 普通镜像：dataoff 相对 mach_header；
        // dyld 共享缓存镜像：dataoff 是缓存文件偏移，需换算到合并 __LINKEDIT 的运行时地址
        const uint8_t *cands[2];
        size_t ncands = 0;
        if (page_is_mapped((const uint8_t *)mh + exportOff)) {
            cands[ncands++] = (const uint8_t *)mh + exportOff;
        }
        if (linkeditVmaddr && exportOff >= linkeditFileoff) {
            const uint8_t *t = (const uint8_t *)(linkeditVmaddr + slide) + (exportOff - linkeditFileoff);
            if (page_is_mapped(t)) cands[ncands++] = t;
        }
        for (size_t k = 0; k < ncands; k++) {
            uintptr_t off = (uintptr_t)find_export_in_trie(cands[k], exportSize, sym);
            if (off) return (void *)((const uint8_t *)mh + off);
        }
    }
    return NULL;
}

static void *resolve_orig(const char *name) {
    void *p = lookup_original(name);
    if (!p) p = dlsym(RTLD_NEXT, name);
    return p;
}

static void init_fix(void) {
    if (g_inited) return;
    g_inited = 1;

    // 从可执行路径 "/Applications/MuseMulti/Muse N.app/Contents/MacOS/Muse.real" 解析分身编号
    char buf[PATH_MAX];
    uint32_t sz = sizeof(buf);
    int num = 0;
    if (_NSGetExecutablePath(buf, &sz) == 0) {
        char real[PATH_MAX];
        if (realpath(buf, real)) {
            const char *p = real;
            while ((p = strstr(p, "/Muse ")) != NULL) {
                int n = 0;
                if (sscanf(p, "/Muse %d.app/", &n) == 1 && n >= 2) {
                    num = n;
                    break;
                }
                p++;
            }
        }
    }
    snprintf(g_suffix, sizeof(g_suffix), ".muse%d", num);

    const char *lp = getenv("MUSEMULTI_FIX_LOG");
    if (lp && *lp) g_log = fopen(lp, "a");
    fix_log("[muse-fix] loaded, clone suffix=%s\n", g_suffix);

    orig_SecTaskCopyValueForEntitlement = resolve_orig("SecTaskCopyValueForEntitlement");
    orig_SecCodeCopySigningInformation = resolve_orig("SecCodeCopySigningInformation");
    orig_SecItemAdd = resolve_orig("SecItemAdd");
    orig_SecItemCopyMatching = resolve_orig("SecItemCopyMatching");
    orig_SecItemUpdate = resolve_orig("SecItemUpdate");
    orig_SecItemDelete = resolve_orig("SecItemDelete");
    orig_SecKeyCreateRandomKey = resolve_orig("SecKeyCreateRandomKey");
    if (!orig_SecTaskCopyValueForEntitlement || !orig_SecCodeCopySigningInformation ||
        !orig_SecItemAdd || !orig_SecItemCopyMatching || !orig_SecItemUpdate ||
        !orig_SecItemDelete || !orig_SecKeyCreateRandomKey) {
        fix_log("[muse-fix] WARN: failed to resolve some original functions: task=%p code=%p add=%p copy=%p upd=%p del=%p key=%p\n",
                (void *)orig_SecTaskCopyValueForEntitlement, (void *)orig_SecCodeCopySigningInformation,
                (void *)orig_SecItemAdd, (void *)orig_SecItemCopyMatching,
                (void *)orig_SecItemUpdate, (void *)orig_SecItemDelete, (void *)orig_SecKeyCreateRandomKey);
    }
}

#pragma mark - 伪造权限（与原版 Muse 的 entitlements 保持一致）

static CFStringRef cfstr_from_c(const char *s) {
    return CFStringCreateWithCString(kCFAllocatorDefault, s, kCFStringEncodingUTF8);
}

/// 返回 +1 的伪造权限值；不认识的 key 返回 NULL（走原始实现）
static CFTypeRef fake_entitlement_for_key(CFStringRef key) {
    if (!key) return NULL;

    if (CFEqual(key, CFSTR("keychain-access-groups"))) {
        CFStringRef g1 = cfstr_from_c("V9WTTPBFK9.com.meta.endo");
        CFStringRef g2 = cfstr_from_c("V9WTTPBFK9.com.meta.endo.cvm");
        const void *vals[] = { g1, g2 };
        CFArrayRef arr = CFArrayCreate(kCFAllocatorDefault, vals, 2, &kCFTypeArrayCallBacks);
        CFRelease(g1);
        CFRelease(g2);
        return arr;
    }
    if (CFEqual(key, CFSTR("com.apple.application-identifier"))) {
        return cfstr_from_c("V9WTTPBFK9.com.meta.endo");
    }
    if (CFEqual(key, CFSTR("com.apple.developer.team-identifier"))) {
        return cfstr_from_c("V9WTTPBFK9");
    }
    if (CFEqual(key, CFSTR("com.apple.developer.associated-domains"))) {
        const char *domains[] = {
            "applinks:agent.meta.ai",
            "webcredentials:agent.meta.ai",
            "webcredentials:muse.ai",
            "webcredentials:www.muse.ai",
            "webcredentials:accounts.meta.com",
            "webcredentials:meta.com",
            "webcredentials:facebook.com"
        };
        CFMutableArrayRef arr = CFArrayCreateMutable(kCFAllocatorDefault, 0, &kCFTypeArrayCallBacks);
        for (size_t i = 0; i < sizeof(domains) / sizeof(domains[0]); i++) {
            CFStringRef s = cfstr_from_c(domains[i]);
            CFArrayAppendValue(arr, s);
            CFRelease(s);
        }
        return arr;
    }
    if (CFEqual(key, CFSTR("com.apple.security.device.audio-input")) ||
        CFEqual(key, CFSTR("com.apple.security.device.camera")) ||
        CFEqual(key, CFSTR("com.apple.security.automation.apple-events"))) {
        return CFRetain(kCFBooleanTrue);
    }
    return NULL;
}

static CFDictionaryRef fake_entitlements_dict(void) {
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                                         &kCFTypeDictionaryKeyCallBacks,
                                                         &kCFTypeDictionaryValueCallBacks);
    const char *keys[] = {
        "keychain-access-groups",
        "com.apple.application-identifier",
        "com.apple.developer.team-identifier",
        "com.apple.developer.associated-domains",
        "com.apple.security.device.audio-input",
        "com.apple.security.device.camera",
        "com.apple.security.automation.apple-events"
    };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        CFStringRef k = cfstr_from_c(keys[i]);
        CFTypeRef v = fake_entitlement_for_key(k);
        if (v) {
            CFDictionarySetValue(d, k, v);
            CFRelease(v);
        }
        CFRelease(k);
    }
    return d;
}

static CFTypeRef my_SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error) {
    init_fix();
    CFTypeRef fake = fake_entitlement_for_key(entitlement);
    if (fake) {
        if (g_log) {
            char buf[256] = {0};
            if (entitlement && CFGetTypeID(entitlement) == CFStringGetTypeID()) {
                CFStringGetCString(entitlement, buf, sizeof(buf), kCFStringEncodingUTF8);
            }
            fix_log("[muse-fix] entitlement %s -> fake\n", buf);
        }
        return fake;
    }
    return orig_SecTaskCopyValueForEntitlement ? orig_SecTaskCopyValueForEntitlement(task, entitlement, error) : NULL;
}

static OSStatus my_SecCodeCopySigningInformation(SecCodeRef code, SecCSFlags flags, CFDictionaryRef *information) {
    init_fix();
    if (!orig_SecCodeCopySigningInformation) return errSecUnimplemented;
    OSStatus st = orig_SecCodeCopySigningInformation(code, flags, information);
    if (st != errSecSuccess || !information || !*information) return st;
    if (CFGetTypeID(*information) != CFDictionaryGetTypeID()) return st;

    CFMutableDictionaryRef m = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, *information);
    CFStringRef team = cfstr_from_c("V9WTTPBFK9");
    CFStringRef ident = cfstr_from_c("com.meta.endo");
    int runtimeFlags = 0x10000; // CS_RUNTIME，原版 Muse 的 flags
    CFNumberRef flagsNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &runtimeFlags);
    CFDictionaryRef ents = fake_entitlements_dict();

    CFDictionarySetValue(m, kSecCodeInfoTeamIdentifier, team);
    CFDictionarySetValue(m, kSecCodeInfoIdentifier, ident);
    CFDictionarySetValue(m, kSecCodeInfoFlags, flagsNum);
    CFDictionarySetValue(m, kSecCodeInfoEntitlementsDict, ents);

    CFRelease(team);
    CFRelease(ident);
    CFRelease(flagsNum);
    CFRelease(ents);
    CFRelease(*information);
    *information = m;
    fix_log("[muse-fix] SecCodeCopySigningInformation -> spoofed\n");
    return st;
}

#pragma mark - 钥匙串命名空间隔离 + 去权限组

static CFStringRef suffixed_string(CFStringRef s) {
    CFStringRef suf = cfstr_from_c(g_suffix);
    CFStringRef r = CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("%@%@"), s, suf);
    CFRelease(suf);
    return r;
}

/// 复制一份字典并做净化：去掉分身无权使用的属性，并给 service/account 追加分身后缀
static CFDictionaryRef sanitize_dict(CFDictionaryRef in) {
    if (!in || CFGetTypeID(in) != CFDictionaryGetTypeID()) return NULL;
    CFMutableDictionaryRef m = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, in);
    if (!m) return NULL;

    CFDictionaryRemoveValue(m, kSecAttrAccessGroup);
    CFDictionaryRemoveValue(m, kSecAttrSynchronizable);
    // 注意：kSecUseDataProtectionKeychain 是 extern 常量而非宏，不能用 #ifdef 判断
    CFDictionaryRemoveValue(m, CFSTR("nleg"));

    CFTypeRef svce = CFDictionaryGetValue(m, kSecAttrService);
    if (svce && CFGetTypeID(svce) == CFStringGetTypeID()) {
        CFStringRef nv = suffixed_string((CFStringRef)svce);
        CFDictionarySetValue(m, kSecAttrService, nv);
        CFRelease(nv);
    }
    CFTypeRef acct = CFDictionaryGetValue(m, kSecAttrAccount);
    if (acct && CFGetTypeID(acct) == CFStringGetTypeID()) {
        CFStringRef nv = suffixed_string((CFStringRef)acct);
        CFDictionarySetValue(m, kSecAttrAccount, nv);
        CFRelease(nv);
    }
    return m;
}

static void log_dict(const char *tag, CFDictionaryRef d) {
    if (!g_log || !d) return;
    CFStringRef desc = CFCopyDescription(d);
    if (!desc) return;
    CFStringRef s = CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("%@"), desc);
    char buf[4096] = {0};
    if (s && CFStringGetCString(s, buf, sizeof(buf), kCFStringEncodingUTF8)) {
        fix_log("[muse-fix] %s: %s\n", tag, buf);
    }
    if (s) CFRelease(s);
    CFRelease(desc);
}

static OSStatus my_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    init_fix();
    // 注意：不要自定义 kSecAttrAccess。ACL 若用 bundle 路径构造，会指向 CFBundleExecutable（包装器 Muse），
    // 而实际运行的是 Muse.real，导致读取时弹“想要使用钥匙串中的机密信息”密码框；
    // 保持默认 ACL（securityd 按当前进程签名建立，信任 Muse.real）即可。
    CFDictionaryRef s = sanitize_dict(attributes);
    OSStatus st = orig_SecItemAdd(s ? s : attributes, result);
    fix_log("[muse-fix] SecItemAdd -> %d\n", (int)st);
    if (st != errSecSuccess) {
        log_dict("SecItemAdd orig attrs", attributes);
        log_dict("SecItemAdd sanitized attrs", s);
    }
    if (s) CFRelease(s);
    return st;
}

static OSStatus my_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    init_fix();
    CFDictionaryRef s = sanitize_dict(query);
    OSStatus st = orig_SecItemCopyMatching(s ? s : query, result);
    if (st != errSecSuccess && st != errSecItemNotFound) {
        fix_log("[muse-fix] SecItemCopyMatching -> %d\n", (int)st);
    }
    if (s) CFRelease(s);
    return st;
}

static OSStatus my_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) {
    init_fix();
    CFDictionaryRef q = sanitize_dict(query);
    CFDictionaryRef a = sanitize_dict(attributesToUpdate);
    OSStatus st = orig_SecItemUpdate(q ? q : query, a ? a : attributesToUpdate);
    fix_log("[muse-fix] SecItemUpdate -> %d\n", (int)st);
    if (q) CFRelease(q);
    if (a) CFRelease(a);
    return st;
}

static OSStatus my_SecItemDelete(CFDictionaryRef query) {
    init_fix();
    CFDictionaryRef q = sanitize_dict(query);
    OSStatus st = orig_SecItemDelete(q ? q : query);
    fix_log("[muse-fix] SecItemDelete -> %d\n", (int)st);
    if (q) CFRelease(q);
    return st;
}

static SecKeyRef my_SecKeyCreateRandomKey(CFDictionaryRef parameters, CFErrorRef *error) {
    init_fix();
    if (!orig_SecKeyCreateRandomKey) return NULL;
    CFDictionaryRef s = sanitize_dict(parameters);
    SecKeyRef k = orig_SecKeyCreateRandomKey(s ? s : parameters, error);
    fix_log("[muse-fix] SecKeyCreateRandomKey -> %s\n", k ? "ok" : "nil");
    if (s) CFRelease(s);
    return k;
}

#pragma mark - dyld interpose 注册

#define DYLD_INTERPOSE(_replacement, _replacee)                                              \
    __attribute__((used)) static struct {                                                    \
        const void *replacement;                                                             \
        const void *replacee;                                                                \
    } _interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = {              \
        (const void *)(unsigned long)&_replacement,                                          \
        (const void *)(unsigned long)&_replacee};

DYLD_INTERPOSE(my_SecTaskCopyValueForEntitlement, SecTaskCopyValueForEntitlement)
DYLD_INTERPOSE(my_SecCodeCopySigningInformation, SecCodeCopySigningInformation)
DYLD_INTERPOSE(my_SecItemAdd, SecItemAdd)
DYLD_INTERPOSE(my_SecItemCopyMatching, SecItemCopyMatching)
DYLD_INTERPOSE(my_SecItemUpdate, SecItemUpdate)
DYLD_INTERPOSE(my_SecItemDelete, SecItemDelete)
DYLD_INTERPOSE(my_SecKeyCreateRandomKey, SecKeyCreateRandomKey)
