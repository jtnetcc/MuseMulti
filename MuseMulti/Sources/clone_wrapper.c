//
//  clone_wrapper.c
//  Muse 分身启动包装器（被安装为 "Muse N.app/Contents/MacOS/Muse"）
//
//  作用：无论分身是通过多开器、访达双击、Spotlight、open -b 还是登录项启动，
//  都强制把 HOME / CFFIXED_USER_HOME / TMPDIR 指到该分身自己的数据目录，
//  再 exec 真正的 Muse 主程序（同目录 Muse.real），保证数据隔离不依赖启动方式。
//
//  构建：clang -O2 -arch arm64 -arch x86_64 clone_wrapper.c -o clone-wrapper
//

#include <libgen.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static void mkdir_p(const char *path) {
    char tmp[PATH_MAX];
    snprintf(tmp, sizeof(tmp), "%s", path);
    size_t len = strlen(tmp);
    if (len == 0) return;
    if (tmp[len - 1] == '/') tmp[len - 1] = 0;
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

int main(int argc, char *argv[]) {
    (void)argc;

    // 1. 解析自身真实路径：/Applications/MuseMulti/Muse N.app/Contents/MacOS/Muse
    char exe[PATH_MAX];
    uint32_t size = sizeof(exe);
    if (_NSGetExecutablePath(exe, &size) != 0) {
        fprintf(stderr, "[muse-wrapper] executable path too long\n");
        return 1;
    }
    char real[PATH_MAX];
    if (!realpath(exe, real)) {
        perror("[muse-wrapper] realpath");
        return 1;
    }

    // 2. 向上三级得到 bundle 路径，并从 "Muse N.app" 解析分身编号
    char bundleDir[PATH_MAX];
    snprintf(bundleDir, sizeof(bundleDir), "%s", real);
    for (int i = 0; i < 3; i++) {
        char *slash = strrchr(bundleDir, '/');
        if (!slash) {
            fprintf(stderr, "[muse-wrapper] unexpected executable path: %s\n", real);
            return 1;
        }
        *slash = 0;
    }
    const char *base = strrchr(bundleDir, '/');
    base = base ? base + 1 : bundleDir;

    int number = 0;
    if (sscanf(base, "Muse %d.app", &number) != 1 || number < 2) {
        fprintf(stderr, "[muse-wrapper] cannot parse instance number from bundle name: %s\n", base);
        return 1;
    }

    // 3. 用 passwd 里的真实主目录（不信任 HOME，避免嵌套注入）
    struct passwd *pw = getpwuid(getuid());
    if (!pw || !pw->pw_dir) {
        fprintf(stderr, "[muse-wrapper] cannot resolve real home directory\n");
        return 1;
    }

    char home[PATH_MAX], tmp[PATH_MAX], p[PATH_MAX];
    snprintf(home, sizeof(home), "%s/Library/Application Support/MuseMulti/instances/muse%d/home", pw->pw_dir, number);
    snprintf(tmp, sizeof(tmp), "%s/Library/Application Support/MuseMulti/instances/muse%d/tmp", pw->pw_dir, number);
    mkdir_p(home);
    mkdir_p(tmp);

    const char *subs[] = {"Preferences", "Caches", "WebKit", "HTTPStorages", "Application Support", "Saved Application State"};
    for (size_t i = 0; i < sizeof(subs) / sizeof(subs[0]); i++) {
        snprintf(p, sizeof(p), "%s/Library/%s", home, subs[i]);
        mkdir_p(p);
    }

    // 3.1 钥匙串：HOME 被重定向后，Security 框架会去 $HOME/Library/Keychains 找登录钥匙串，
    //     找不到会弹出“找不到用于储存…的钥匙串”并阻塞。这里用软链接指回真实用户的 Keychains 目录，
    //     条目隔离由兼容层给 service/account 追加 ".museN" 后缀完成（见 keychain_fix.m）。
    {
        char kcLink[PATH_MAX], kcReal[PATH_MAX];
        snprintf(kcLink, sizeof(kcLink), "%s/Library/Keychains", home);
        snprintf(kcReal, sizeof(kcReal), "%s/Library/Keychains", pw->pw_dir);
        struct stat st;
        if (lstat(kcLink, &st) != 0) {
            mkdir_p(kcReal);
            if (symlink(kcReal, kcLink) != 0) {
                fprintf(stderr, "[muse-wrapper] symlink keychains failed: %s\n", kcLink);
            }
        }
    }

    // 4. 注入隔离环境
    setenv("HOME", home, 1);
    setenv("CFFIXED_USER_HOME", home, 1);
    setenv("TMPDIR", tmp, 1);
    unsetenv("__CFBundleIdentifier");
    unsetenv("XPC_SERVICE_NAME");

    // 5. exec 同目录下的 Muse.real，参数原样透传（如 --endo-screen-permission-prefl）
    char target[PATH_MAX];
    char *lastSlash = strrchr(real, '/');
    if (!lastSlash) return 1;
    snprintf(target, sizeof(target), "%.*s/Muse.real", (int)(lastSlash - real), real);

    // 5.1 兼容层：若同目录存在 libMuseMultiFix.dylib，则注入到 Muse.real 进程
    //     （克隆已用 ad-hoc 重签并带 allow-dyld-environment-variables 权限，可正常加载）
    char fixlib[PATH_MAX];
    snprintf(fixlib, sizeof(fixlib), "%.*s/libMuseMultiFix.dylib", (int)(lastSlash - real), real);
    if (access(fixlib, R_OK) == 0) {
        setenv("DYLD_INSERT_LIBRARIES", fixlib, 1);
        char fixlog[PATH_MAX];
        snprintf(fixlog, sizeof(fixlog), "%s/fix.log", tmp);
        unlink(fixlog);
        setenv("MUSEMULTI_FIX_LOG", fixlog, 1);
    }

    argv[0] = target;
    execv(target, argv);
    perror("[muse-wrapper] execv Muse.real");
    return 127;
}
