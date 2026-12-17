//
//  MuseMultiApp.swift
//  Muse 多开器 (macOS · AppKit)
//
//  原理：
//  1. 为每个分身复制一份 Muse.app 到 /Applications/MuseMulti/Muse <N>.app，
//     修改 CFBundleIdentifier（com.meta.endo.multi.<N>）后 ad-hoc 重签，
//     绕过 Muse 基于 bundle id 的单实例限制；
//  2. 每个分身启动时注入独立 HOME / CFFIXED_USER_HOME / TMPDIR，
//     让所有硬编码路径（Application Support/Hatch、tokens、WebKit、Caches…）
//     全部落在该分身自己的数据目录里，与原版及其他分身完全隔离；
//  3. 分身关闭 Sparkle 自动更新（SUFeedURL 置空），避免自更新把克隆覆盖回原版。
//

import AppKit
import Darwin
import Foundation

// MARK: - 常量与路径

enum Const {
    /// 原版 Muse 应用（只读使用，不修改）
    static let sourceApp = "/Applications/Muse.app"
    /// 分身应用副本存放目录（必须在 /Applications 下，否则 Muse 启动时会自移动到 /Applications）。
    /// 可用环境变量 MUSEMULTI_CLONES_DIR 改到 /Applications 下的其他子目录（每个分身仍是独立安装地址）。
    static let clonesDir: String = ProcessInfo.processInfo.environment["MUSEMULTI_CLONES_DIR"] ?? "/Applications/MuseMulti"

    static var stateDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MuseMulti", isDirectory: true)
    }
    static var instancesDir: URL {
        stateDir.appendingPathComponent("instances", isDirectory: true)
    }
    static var entitlementsPath: URL {
        stateDir.appendingPathComponent("clone-entitlements.plist")
    }

    /// 分身重签用的 entitlements：
    /// - disable-library-validation：ad-hoc 签名后仍允许加载 Sparkle.framework（否则 dyld 拒绝加载）
    /// - allow-dyld-environment-variables：允许包装器通过 DYLD_INSERT_LIBRARIES 注入兼容层 dylib
    /// - audio-input / camera：非受限权限，保留麦克风与摄像头能力
    /// 注意：keychain-access-groups 等带 TeamID 的受限权限 ad-hoc 无法声明，带上会被 AMFI 直接 SIGKILL；
    ///       相关能力由兼容层 libMuseMultiFix.dylib 在运行时补齐（见 keychain_fix.m）
    static let entitlementsXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>com.apple.security.cs.disable-library-validation</key>
        <true/>
        <key>com.apple.security.cs.allow-dyld-environment-variables</key>
        <true/>
        <key>com.apple.security.device.audio-input</key>
        <true/>
        <key>com.apple.security.device.camera</key>
        <true/>
    </dict>
    </plist>
    """
}

struct MultiError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - 分身模型

struct MuseInstance: Equatable {
    let number: Int

    var displayName: String { "Muse \(number)" }
    var clonePath: String { "\(Const.clonesDir)/Muse \(number).app" }
    var cloneURL: URL { URL(fileURLWithPath: clonePath) }
    var bundleID: String { "com.meta.endo.multi.\(number)" }

    var dataRoot: URL { Const.instancesDir.appendingPathComponent("muse\(number)", isDirectory: true) }
    var homeDir: URL { dataRoot.appendingPathComponent("home", isDirectory: true) }
    var tmpDir: URL { dataRoot.appendingPathComponent("tmp", isDirectory: true) }
    var pidFile: URL { dataRoot.appendingPathComponent("pid") }
}

// MARK: - 克隆 / 签名 / 启动等底层操作

enum CloneOps {

    @discardableResult
    static func run(_ exe: String, _ args: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func readInfoPlist(_ appPath: String) -> [String: Any]? {
        let path = appPath + "/Contents/Info.plist"
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    static func versionString(_ appPath: String) -> String? {
        guard let plist = readInfoPlist(appPath) else { return nil }
        let short = plist["CFBundleShortVersionString"] as? String ?? "?"
        let build = plist["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    /// 准备分身的独立数据目录
    static func prepareDirs(_ inst: MuseInstance) throws {
        let fm = FileManager.default
        let lib = inst.homeDir.appendingPathComponent("Library", isDirectory: true)
        for sub in ["Preferences", "Caches", "WebKit", "HTTPStorages", "Application Support", "Saved Application State"] {
            try fm.createDirectory(at: lib.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: inst.tmpDir, withIntermediateDirectories: true)
    }

    static func resourceData(_ name: String, _ ext: String) -> Data? {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext.isEmpty ? nil : ext) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// 克隆内文件是否与多开器内置资源一致
    static func resourceMatches(_ destPath: String, _ resourceName: String, _ ext: String) -> Bool {
        guard let src = resourceData(resourceName, ext),
              let dst = try? Data(contentsOf: URL(fileURLWithPath: destPath)) else { return false }
        return src == dst
    }

    /// 就地刷新克隆里的包装器 / 兼容层（只更新多开器自带的这两个文件，不重新复制原版，分身版本保持不变），必要时重签
    private static func refreshCloneSupportFiles(_ inst: MuseInstance, wrapperURL: URL, fixLibURL: URL) throws {
        let fm = FileManager.default
        let macosDir = inst.clonePath + "/Contents/MacOS"
        let mainPath = macosDir + "/Muse"
        let realPath = macosDir + "/Muse.real"
        let fixDst = macosDir + "/libMuseMultiFix.dylib"
        var changed = false

        if !resourceMatches(mainPath, "clone-wrapper", "") {
            if fm.fileExists(atPath: mainPath) { try? fm.removeItem(atPath: mainPath) }
            try fm.copyItem(atPath: wrapperURL.path, toPath: mainPath)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mainPath)
            changed = true
        }
        if !resourceMatches(fixDst, "libMuseMultiFix", "dylib") {
            if fm.fileExists(atPath: fixDst) { try? fm.removeItem(atPath: fixDst) }
            try fm.copyItem(atPath: fixLibURL.path, toPath: fixDst)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixDst)
            let (fcode, fout) = try run("/usr/bin/codesign", ["--force", "--sign", "-", fixDst])
            if fcode != 0 { throw MultiError("兼容层签名失败：\(fout.trimmingCharacters(in: .whitespacesAndNewlines))") }
            changed = true
        }
        let (vcode, _) = (try? run("/usr/bin/codesign", ["--verify", "--deep", "--strict", inst.clonePath])) ?? (1, "")
        if changed || vcode != 0 {
            // 先签真正的 Muse 主程序（保留 disable-library-validation 等权限），再签整个 bundle
            let (rcode, rout) = try run("/usr/bin/codesign",
                                        ["--force", "--sign", "-",
                                         "--entitlements", Const.entitlementsPath.path,
                                         realPath])
            if rcode != 0 { throw MultiError("Muse 主程序重签失败：\(rout.trimmingCharacters(in: .whitespacesAndNewlines))") }
            let (scode, sout) = try run("/usr/bin/codesign",
                                       ["--force", "--deep", "--sign", "-",
                                        "--entitlements", Const.entitlementsPath.path,
                                        inst.clonePath])
            if scode != 0 { throw MultiError("分身重签失败：\(sout.trimmingCharacters(in: .whitespacesAndNewlines))") }
            let (vc, vout) = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", inst.clonePath])
            if vc != 0 { throw MultiError("分身签名校验失败：\(vout.trimmingCharacters(in: .whitespacesAndNewlines))") }
        }
    }

    /// 从当前原版 Muse 完整复制并生成一个分身副本（独立安装路径 + 独立 bundle id + ad-hoc 重签 + 包装器 + 兼容层）
    private static func buildCloneFromSource(_ inst: MuseInstance, wrapperURL: URL, fixLibURL: URL) throws {
        let fm = FileManager.default
        let plistPath = inst.clonePath + "/Contents/Info.plist"
        guard fm.isExecutableFile(atPath: Const.sourceApp + "/Contents/MacOS/Muse") else {
            throw MultiError("未找到原版 /Applications/Muse.app，请先安装 Muse")
        }
        if fm.fileExists(atPath: inst.clonePath) {
            try? fm.removeItem(atPath: inst.clonePath)
        }
        // 优先 APFS clonefile（秒级完成、几乎不占额外空间），失败则退回普通拷贝
        var (code, _) = try run("/bin/cp", ["-cR", Const.sourceApp, inst.clonePath])
        if code != 0 {
            (code, _) = try run("/bin/cp", ["-R", Const.sourceApp, inst.clonePath])
        }
        if code != 0 || !fm.fileExists(atPath: inst.clonePath + "/Contents/MacOS/Muse") {
            throw MultiError("复制 Muse.app 失败（请检查 /Applications 写入权限与磁盘空间）")
        }
        // 去掉只读权限，便于改写 Info.plist
        _ = try run("/bin/chmod", ["-R", "u+w", inst.clonePath])

        // 改写 Info.plist：独立 bundle id / 显示名，关闭自动更新
        guard let data = fm.contents(atPath: plistPath),
              var plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else {
            throw MultiError("无法读取分身 Info.plist")
        }
        plist["CFBundleIdentifier"] = inst.bundleID
        plist["CFBundleDisplayName"] = inst.displayName
        // CFBundleName 保持 "Muse"：LaunchServices 找不到 CFBundleExecutable 时会用 CFBundleName 推断可执行文件名
        plist["CFBundleName"] = "Muse"
        plist["CFBundleExecutable"] = "Muse"
        // 关闭 Sparkle 自动更新，防止自更新覆盖克隆（写回原版 bundle id）
        plist["SUFeedURL"] = ""
        plist["SUAutomaticallyUpdate"] = false
        plist["SUEnableAutomaticChecks"] = false
        let newData = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try newData.write(to: URL(fileURLWithPath: plistPath))

        // 安装启动包装器：原主程序改名为 Muse.real，Muse 位置放 wrapper。
        // wrapper 会强制注入独立 HOME/CFFIXED_USER_HOME/TMPDIR/钥匙串软链接与兼容层，再 exec Muse.real，
        // 这样即使分身被访达双击 / Spotlight / open -b / 登录项直接拉起，数据依然隔离。
        let macosDir = inst.clonePath + "/Contents/MacOS"
        let realPath = macosDir + "/Muse.real"
        let mainPath = macosDir + "/Muse"
        if fm.fileExists(atPath: realPath) { try? fm.removeItem(atPath: realPath) }
        try fm.moveItem(atPath: mainPath, toPath: realPath)
        try fm.copyItem(atPath: wrapperURL.path, toPath: mainPath)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mainPath)

        // 安装兼容层 dylib（由包装器通过 DYLD_INSERT_LIBRARIES 注入，补齐权限校验与钥匙串隔离）
        let fixDst = macosDir + "/libMuseMultiFix.dylib"
        if fm.fileExists(atPath: fixDst) { try? fm.removeItem(atPath: fixDst) }
        try fm.copyItem(atPath: fixLibURL.path, toPath: fixDst)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixDst)
        let (fcode, fout) = try run("/usr/bin/codesign", ["--force", "--sign", "-", fixDst])
        if fcode != 0 { throw MultiError("兼容层签名失败：\(fout.trimmingCharacters(in: .whitespacesAndNewlines))") }

        // 先签真正的 Muse 主程序（保留 disable-library-validation 等权限）
        let (rcode, rout) = try run("/usr/bin/codesign",
                                    ["--force", "--sign", "-",
                                     "--entitlements", Const.entitlementsPath.path,
                                     realPath])
        if rcode != 0 { throw MultiError("Muse 主程序重签失败：\(rout.trimmingCharacters(in: .whitespacesAndNewlines))") }

        // 再签整个 bundle（主可执行 = wrapper，--deep 一并处理 Sparkle.framework 与辅助程序）
        let (scode, sout) = try run("/usr/bin/codesign",
                                   ["--force", "--deep", "--sign", "-",
                                    "--entitlements", Const.entitlementsPath.path,
                                    inst.clonePath])
        if scode != 0 { throw MultiError("分身重签失败：\(sout.trimmingCharacters(in: .whitespacesAndNewlines))") }
        let (vcode, vout) = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", inst.clonePath])
        if vcode != 0 { throw MultiError("分身签名校验失败：\(vout.trimmingCharacters(in: .whitespacesAndNewlines))") }
    }

    /// 确保分身副本存在且有效。
    /// 设计原则：分身是独立安装（独立安装路径、独立 bundle id、独立数据目录），
    /// 版本与创建时的原版绑定，**不随原版更新而重建**；原版升级后仍沿用旧版分身，除非用户主动「更新」（rebuildClone）。
    /// 已有副本时只就地刷新多开器自带的包装器/兼容层（不触碰 Muse.real，不改变分身版本）。
    static func ensureClone(_ inst: MuseInstance) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: Const.clonesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: Const.stateDir, withIntermediateDirectories: true)
        try Const.entitlementsXML.write(to: Const.entitlementsPath, atomically: true, encoding: .utf8)

        let macosDir = inst.clonePath + "/Contents/MacOS"
        let exePath = macosDir + "/Muse"
        let realPath = macosDir + "/Muse.real"
        let fixDst = macosDir + "/libMuseMultiFix.dylib"

        guard let wrapperURL = Bundle.main.url(forResource: "clone-wrapper", withExtension: nil),
              fm.isExecutableFile(atPath: wrapperURL.path) else {
            throw MultiError("缺少 clone-wrapper 资源，请重新运行 build.sh 构建多开器")
        }
        guard let fixLibURL = Bundle.main.url(forResource: "libMuseMultiFix", withExtension: "dylib") else {
            throw MultiError("缺少 libMuseMultiFix.dylib 资源，请重新运行 build.sh 构建多开器")
        }

        let intact = fm.isExecutableFile(atPath: exePath)
            && fm.fileExists(atPath: realPath)
            && fm.fileExists(atPath: fixDst)
            && (readInfoPlist(inst.clonePath)?["CFBundleIdentifier"] as? String) == inst.bundleID

        if intact {
            try refreshCloneSupportFiles(inst, wrapperURL: wrapperURL, fixLibURL: fixLibURL)
        } else {
            try buildCloneFromSource(inst, wrapperURL: wrapperURL, fixLibURL: fixLibURL)
        }
        try prepareDirs(inst)
    }

    /// 主动按当前原版 Muse 重新生成分身副本（保留数据目录与登录态；分身版本随之更新到原版当前版本）
    static func rebuildClone(_ inst: MuseInstance) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: Const.clonesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: Const.stateDir, withIntermediateDirectories: true)
        try Const.entitlementsXML.write(to: Const.entitlementsPath, atomically: true, encoding: .utf8)
        guard let wrapperURL = Bundle.main.url(forResource: "clone-wrapper", withExtension: nil),
              fm.isExecutableFile(atPath: wrapperURL.path) else {
            throw MultiError("缺少 clone-wrapper 资源，请重新运行 build.sh 构建多开器")
        }
        guard let fixLibURL = Bundle.main.url(forResource: "libMuseMultiFix", withExtension: "dylib") else {
            throw MultiError("缺少 libMuseMultiFix.dylib 资源，请重新运行 build.sh 构建多开器")
        }
        try buildCloneFromSource(inst, wrapperURL: wrapperURL, fixLibURL: fixLibURL)
        try prepareDirs(inst)
    }

    /// 以独立 HOME/TMPDIR 启动分身，返回 (Process, pid)
    static func spawn(_ inst: MuseInstance) throws -> (Process, pid_t) {
        let fm = FileManager.default
        let exe = inst.clonePath + "/Contents/MacOS/Muse"
        guard fm.isExecutableFile(atPath: exe) else { throw MultiError("分身程序不存在：\(exe)") }
        try prepareDirs(inst)

        var env = ProcessInfo.processInfo.environment
        env["HOME"] = inst.homeDir.path
        env["CFFIXED_USER_HOME"] = inst.homeDir.path
        env["TMPDIR"] = inst.tmpDir.path
        env.removeValue(forKey: "__CFBundleIdentifier")
        env.removeValue(forKey: "XPC_SERVICE_NAME")

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.environment = env
        p.currentDirectoryURL = inst.homeDir
        // 输出写入分身自己的 launch.log，便于排障
        let logURL = inst.dataRoot.appendingPathComponent("launch.log")
        fm.createFile(atPath: logURL.path, contents: nil)
        if let fh = FileHandle(forWritingAtPath: logURL.path) {
            p.standardOutput = fh
            p.standardError = fh
        }
        p.standardInput = FileHandle.nullDevice
        try p.run()
        try "\(p.processIdentifier)".write(to: inst.pidFile, atomically: true, encoding: .utf8)
        return (p, p.processIdentifier)
    }

    static func savedPid(_ inst: MuseInstance) -> pid_t? {
        guard let s = try? String(contentsOf: inst.pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let v = Int32(s) else { return nil }
        return v
    }

    /// 进程是否存活（pid 文件 + 进程命令行校验，避免 pid 复用误判）
    static func pidAlive(_ pid: pid_t, matching pathFragment: String) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        if let (code, out) = try? run("/bin/ps", ["-p", "\(pid)", "-o", "command="]), code == 0 {
            return out.contains(pathFragment)
        }
        return true
    }

    /// 删除分身时清理真实 HOME 下按 bundle id 命名的零散残留（系统框架可能写入）
    static func cleanupRealHomeLeftovers(bundleID: String) {
        let fm = FileManager.default
        // 先让 cfprefsd 丢弃该域缓存，否则删掉 plist 后会被立刻重写
        _ = try? run("/usr/bin/defaults", ["delete", bundleID])
        let lib = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        let urls: [URL] = [
            lib.appendingPathComponent("Preferences/\(bundleID).plist"),
            lib.appendingPathComponent("Caches/\(bundleID)"),
            lib.appendingPathComponent("HTTPStorages/\(bundleID)"),
            lib.appendingPathComponent("WebKit/\(bundleID)"),
            lib.appendingPathComponent("Application Support/\(bundleID)"),
            lib.appendingPathComponent("Saved Application State/\(bundleID).savedState"),
            lib.appendingPathComponent("Cookies/\(bundleID).binarycookies")
        ]
        for u in urls where fm.fileExists(atPath: u.path) {
            if (try? fm.trashItem(at: u, resultingItemURL: nil)) == nil {
                try? fm.removeItem(at: u)
            }
        }
    }
}

// MARK: - 状态管理

final class InstanceManager {
    var onChange: (() -> Void)?

    private(set) var instances: [MuseInstance] = []
    private(set) var running: Set<Int> = []
    private(set) var busy: Set<Int> = []
    private(set) var sourceVersion: String = "未找到"

    private var procs: [Int: Process] = [:]
    private var timer: Timer?
    private let knownKey = "MuseMulti.knownInstances"

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    deinit { timer?.invalidate() }

    // 持久化的分身编号列表（保证「添加后未启动」的分身也能显示）
    private func loadKnown() -> [Int] {
        (UserDefaults.standard.array(forKey: knownKey) as? [Int]) ?? []
    }
    private func saveKnown(_ nums: [Int]) {
        UserDefaults.standard.set(Array(Set(nums)).sorted(), forKey: knownKey)
    }

    /// 扫描 /Applications/MuseMulti 下已存在的分身副本
    private func scanClones() -> [Int] {
        var nums: [Int] = []
        if let items = try? FileManager.default.contentsOfDirectory(atPath: Const.clonesDir) {
            for name in items where name.hasPrefix("Muse ") && name.hasSuffix(".app") {
                let mid = String(name.dropFirst(5).dropLast(4))
                if let n = Int(mid), n >= 2 { nums.append(n) }
            }
        }
        return nums
    }

    func isRunning(_ inst: MuseInstance) -> Bool {
        if let p = procs[inst.number], p.isRunning { return true }
        if NSRunningApplication.runningApplications(withBundleIdentifier: inst.bundleID).contains(where: { !$0.isTerminated }) {
            return true
        }
        if let pid = CloneOps.savedPid(inst), CloneOps.pidAlive(pid, matching: "Muse \(inst.number).app") {
            return true
        }
        return false
    }

    func isPrepared(_ inst: MuseInstance) -> Bool {
        FileManager.default.isExecutableFile(atPath: inst.clonePath + "/Contents/MacOS/Muse")
    }

    func refresh() {
        let nums = Array(Set(loadKnown() + scanClones())).sorted()
        let fresh = nums.map { MuseInstance(number: $0) }
        let listChanged = (fresh != instances)
        if listChanged { instances = fresh }

        var run = Set<Int>()
        for inst in instances where isRunning(inst) { run.insert(inst.number) }
        let runChanged = (run != running)
        if runChanged { running = run }

        let ver = CloneOps.versionString(Const.sourceApp) ?? "未找到"
        let verChanged = (ver != sourceVersion)
        if verChanged { sourceVersion = ver }

        if listChanged || runChanged || verChanged {
            onChange?()
        }
    }

    // MARK: 操作

    func addInstance() {
        let next = max(instances.map { $0.number }.max() ?? 1, 1) + 1
        var known = loadKnown()
        known.append(next)
        saveKnown(known)
        refresh()
    }

    func launch(_ inst: MuseInstance) {
        if isRunning(inst) {
            activate(inst)
            return
        }
        guard !busy.contains(inst.number) else { return }
        busy.insert(inst.number)
        onChange?()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try CloneOps.ensureClone(inst)
                let (p, _) = try CloneOps.spawn(inst)
                p.terminationHandler = { [weak self] _ in
                    DispatchQueue.main.async {
                        self?.procs.removeValue(forKey: inst.number)
                        self?.refresh()
                    }
                }
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.procs[inst.number] = p
                    self.busy.remove(inst.number)
                    self.running.insert(inst.number)
                    self.refresh()
                    self.onChange?()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.busy.remove(inst.number)
                    self.onChange?()
                    self.showError("启动 \(inst.displayName) 失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func launchAll() {
        for inst in instances where !isRunning(inst) { launch(inst) }
    }

    func activate(_ inst: MuseInstance) {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: inst.bundleID)
        apps.first(where: { !$0.isTerminated })?.activate(options: [.activateAllWindows])
    }

    func stop(_ inst: MuseInstance) {
        guard !busy.contains(inst.number) else { return }
        busy.insert(inst.number)
        onChange?()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            InstanceManager.stopSync(inst)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.procs.removeValue(forKey: inst.number)
                self.busy.remove(inst.number)
                self.refresh()
                self.onChange?()
            }
        }
    }

    static func stopSync(_ inst: MuseInstance) {
        func alive() -> Bool {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: inst.bundleID).filter { !$0.isTerminated }
            if !apps.isEmpty { return true }
            if let pid = CloneOps.savedPid(inst), CloneOps.pidAlive(pid, matching: "Muse \(inst.number).app") { return true }
            return false
        }
        // 1) 温和退出
        for a in NSRunningApplication.runningApplications(withBundleIdentifier: inst.bundleID) where !a.isTerminated {
            a.terminate()
        }
        if let pid = CloneOps.savedPid(inst) { kill(pid, SIGTERM) }
        // 2) 最多等 4 秒
        var waited = 0.0
        while waited < 4.0 && alive() {
            usleep(200_000)
            waited += 0.2
        }
        // 3) 仍存活则强杀
        if alive() {
            for a in NSRunningApplication.runningApplications(withBundleIdentifier: inst.bundleID) where !a.isTerminated {
                a.forceTerminate()
            }
            if let pid = CloneOps.savedPid(inst) { kill(pid, SIGKILL) }
            usleep(300_000)
        }
        try? FileManager.default.removeItem(at: inst.pidFile)
    }

    func stopAll() {
        for inst in instances where isRunning(inst) { stop(inst) }
    }

    /// 按当前原版重新生成分身副本（先停止该分身；数据目录保留）
    func rebuild(_ inst: MuseInstance) {
        guard !busy.contains(inst.number) else { return }
        busy.insert(inst.number)
        onChange?()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            InstanceManager.stopSync(inst)
            var errMsg: String? = nil
            do {
                try CloneOps.rebuildClone(inst)
            } catch {
                errMsg = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.procs.removeValue(forKey: inst.number)
                self.busy.remove(inst.number)
                self.refresh()
                self.onChange?()
                if let m = errMsg { self.showError("更新 \(inst.displayName) 失败：\(m)") }
            }
        }
    }

    func remove(_ inst: MuseInstance) {
        guard !busy.contains(inst.number) else { return }
        busy.insert(inst.number)
        onChange?()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            InstanceManager.stopSync(inst)
            let fm = FileManager.default
            if fm.fileExists(atPath: inst.clonePath) {
                if (try? fm.trashItem(at: inst.cloneURL, resultingItemURL: nil)) == nil {
                    try? fm.removeItem(at: inst.cloneURL)
                }
            }
            if fm.fileExists(atPath: inst.dataRoot.path) {
                if (try? fm.trashItem(at: inst.dataRoot, resultingItemURL: nil)) == nil {
                    try? fm.removeItem(at: inst.dataRoot)
                }
            }
            CloneOps.cleanupRealHomeLeftovers(bundleID: inst.bundleID)
            DispatchQueue.main.async {
                guard let self = self else { return }
                var known = self.loadKnown()
                known.removeAll { $0 == inst.number }
                self.saveKnown(known)
                self.procs.removeValue(forKey: inst.number)
                self.busy.remove(inst.number)
                self.refresh()
                self.onChange?()
            }
        }
    }

    func revealData(_ inst: MuseInstance) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: inst.dataRoot.path) {
            try? CloneOps.prepareDirs(inst)
        }
        NSWorkspace.shared.open(inst.dataRoot)
    }

    func showError(_ msg: String) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "出错了"
        a.informativeText = msg
        a.addButton(withTitle: "好")
        a.runModal()
    }
}

// MARK: - 视图辅助

/// 翻转坐标系视图，便于放进 NSScrollView 顶部对齐
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = NSFont.systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingMiddle
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

final class InstanceRowView: NSView {
    let inst: MuseInstance
    var onLaunch: (() -> Void)?
    var onStop: (() -> Void)?
    var onReveal: (() -> Void)?
    var onUpdate: (() -> Void)?
    var onDelete: (() -> Void)?

    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let bundleLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private var launchBtn: NSButton!
    private var stopBtn: NSButton!
    private var updateBtn: NSButton!
    private var dataBtn: NSButton!
    private var deleteBtn: NSButton!

    init(inst: MuseInstance) {
        self.inst = inst
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.stringValue = inst.displayName
        nameLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        bundleLabel.font = NSFont.systemFont(ofSize: 11)
        bundleLabel.textColor = .secondaryLabelColor
        bundleLabel.stringValue = "bundle: \(inst.bundleID)"
        bundleLabel.translatesAutoresizingMaskIntoConstraints = false

        pathLabel.font = NSFont.systemFont(ofSize: 11)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        pathLabel.stringValue = inst.dataRoot.path.replacingOccurrences(of: home, with: "~")
        pathLabel.toolTip = inst.dataRoot.path
        pathLabel.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        launchBtn = NSButton(title: "启动", target: self, action: #selector(launchClicked))
        launchBtn.bezelStyle = .rounded
        launchBtn.translatesAutoresizingMaskIntoConstraints = false
        stopBtn = NSButton(title: "停止", target: self, action: #selector(stopClicked))
        stopBtn.bezelStyle = .rounded
        stopBtn.translatesAutoresizingMaskIntoConstraints = false
        updateBtn = NSButton(title: "更新", target: self, action: #selector(updateClicked))
        updateBtn.bezelStyle = .rounded
        updateBtn.toolTip = "按当前原版 Muse 重新生成此分身的应用副本（本地数据与登录态保留，会先停止该分身）"
        updateBtn.translatesAutoresizingMaskIntoConstraints = false
        dataBtn = NSButton(title: "数据", target: self, action: #selector(revealClicked))
        dataBtn.bezelStyle = .rounded
        dataBtn.toolTip = "在访达中打开该分身的独立数据目录"
        dataBtn.translatesAutoresizingMaskIntoConstraints = false
        deleteBtn = NSButton(title: "删除", target: self, action: #selector(deleteClicked))
        deleteBtn.bezelStyle = .rounded
        deleteBtn.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [nameRow(), bundleLabel, pathLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let btnStack = NSStackView(views: [spinner, launchBtn, stopBtn, updateBtn, dataBtn, deleteBtn])
        btnStack.orientation = .horizontal
        btnStack.spacing = 6
        btnStack.alignment = .centerY
        btnStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(textStack)
        addSubview(btnStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 86),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 44),
            iconView.heightAnchor.constraint(equalToConstant: 44),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: btnStack.leadingAnchor, constant: -10),

            btnStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            btnStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            launchBtn.widthAnchor.constraint(equalToConstant: 68),
            stopBtn.widthAnchor.constraint(equalToConstant: 56),
            updateBtn.widthAnchor.constraint(equalToConstant: 56),
            dataBtn.widthAnchor.constraint(equalToConstant: 56),
            deleteBtn.widthAnchor.constraint(equalToConstant: 56),
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func nameRow() -> NSView {
        let row = NSStackView(views: [nameLabel, statusDot, statusLabel])
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8)
        ])
        return row
    }

    func update(running: Bool, busy: Bool, prepared: Bool) {
        let path = prepared ? inst.clonePath : Const.sourceApp
        iconView.image = NSWorkspace.shared.icon(forFile: path)

        let statusText: String
        let statusColor: NSColor
        if busy {
            statusText = "处理中…"; statusColor = .systemOrange
        } else if running {
            statusText = "运行中"; statusColor = .systemGreen
        } else if prepared {
            statusText = "已就绪"; statusColor = .systemBlue
        } else {
            statusText = "未创建副本"; statusColor = .secondaryLabelColor
        }
        statusLabel.stringValue = statusText
        statusLabel.textColor = statusColor
        statusDot.layer?.backgroundColor = statusColor.cgColor

        launchBtn.title = running ? "激活" : "启动"
        launchBtn.isEnabled = !busy
        stopBtn.isEnabled = running && !busy
        updateBtn.isEnabled = prepared && !busy && !running
        deleteBtn.isEnabled = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

        // 版本信息：分身使用自己副本的版本，不随原版更新；与原版不一致时提示可手动「更新」
        let cloneVer = prepared ? CloneOps.versionString(inst.clonePath) : nil
        let srcVer = CloneOps.versionString(Const.sourceApp)
        var info = "bundle: \(inst.bundleID)"
        if let cv = cloneVer { info += " · 分身版本 \(cv)" }
        if prepared, let cv = cloneVer, let sv = srcVer, cv != sv {
            info += " · 原版已是 \(sv)，可点「更新」"
        }
        bundleLabel.stringValue = info
        bundleLabel.toolTip = info
    }

    @objc private func launchClicked() { onLaunch?() }
    @objc private func stopClicked() { onStop?() }
    @objc private func updateClicked() { onUpdate?() }
    @objc private func revealClicked() { onReveal?() }
    @objc private func deleteClicked() { onDelete?() }
}

// MARK: - 主控制器

final class MainViewController: NSViewController {
    private let mgr = InstanceManager()
    private var rowViews: [Int: InstanceRowView] = [:]

    private let sourceLabel = NSTextField(labelWithString: "")
    private let rowsStack = NSStackView()
    private let scrollView = NSScrollView()
    private let emptyView = NSStackView()
    private let addBtn = NSButton(title: "添加分身", target: nil, action: nil)
    private let launchAllBtn = NSButton(title: "全部启动", target: nil, action: nil)
    private let stopAllBtn = NSButton(title: "全部停止", target: nil, action: nil)

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 780, height: 560))
        root.wantsLayer = true
        self.view = root

        // ---- 顶部标题 ----
        let icon = NSImageView(image: NSImage(systemSymbolName: "square.stack.3d.up.fill", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 30, weight: .regular)
        icon.contentTintColor = .controlAccentColor
        icon.translatesAutoresizingMaskIntoConstraints = false

        let title = makeLabel("Muse 多开器", size: 22, weight: .bold)
        sourceLabel.font = NSFont.systemFont(ofSize: 12)
        sourceLabel.textColor = .secondaryLabelColor
        sourceLabel.translatesAutoresizingMaskIntoConstraints = false

        let titleStack = NSStackView(views: [title, sourceLabel])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 3
        titleStack.translatesAutoresizingMaskIntoConstraints = false

        let refreshBtn = NSButton(title: "刷新", target: self, action: #selector(refreshClicked))
        refreshBtn.bezelStyle = .rounded
        refreshBtn.translatesAutoresizingMaskIntoConstraints = false

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(icon)
        header.addSubview(titleStack)
        header.addSubview(refreshBtn)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 18),
            icon.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 36),
            icon.heightAnchor.constraint(equalToConstant: 36),
            titleStack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            titleStack.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: refreshBtn.leadingAnchor, constant: -10),
            refreshBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -18),
            refreshBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            header.heightAnchor.constraint(equalToConstant: 72)
        ])

        let topDivider = NSBox()
        topDivider.boxType = .separator
        topDivider.translatesAutoresizingMaskIntoConstraints = false

        // ---- 中部列表 ----
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 10
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(rowsStack)
        NSLayoutConstraint.activate([
            rowsStack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 16),
            rowsStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 16),
            rowsStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -16),
            rowsStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16)
        ])

        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.documentView = doc
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            doc.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
        ])

        // 空状态
        let emptyIcon = NSImageView(image: NSImage(systemSymbolName: "plus.square.on.square", accessibilityDescription: nil) ?? NSImage())
        emptyIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 44, weight: .regular)
        emptyIcon.contentTintColor = .secondaryLabelColor
        let emptyTitle = makeLabel("还没有分身", size: 17, weight: .semibold)
        let emptyDesc = NSTextField(wrappingLabelWithString: "点击「添加分身」创建 Muse 2，启动时会自动复制一份独立副本并重签（APFS 克隆，几秒完成）。\n每个分身拥有独立的数据目录，与原版和其他分身互不干扰。")
        emptyDesc.font = NSFont.systemFont(ofSize: 12)
        emptyDesc.textColor = .secondaryLabelColor
        emptyDesc.alignment = .center
        let emptyBtn = NSButton(title: "添加第一个分身", target: self, action: #selector(addClicked))
        emptyBtn.bezelStyle = .rounded
        emptyBtn.controlSize = .large
        emptyView.orientation = .vertical
        emptyView.alignment = .centerX
        emptyView.spacing = 12
        emptyView.setViews([emptyIcon, emptyTitle, emptyDesc, emptyBtn], in: .top)
        emptyView.translatesAutoresizingMaskIntoConstraints = false

        let center = NSView()
        center.translatesAutoresizingMaskIntoConstraints = false
        center.addSubview(scrollView)
        center.addSubview(emptyView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: center.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: center.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: center.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: center.trailingAnchor),
            emptyView.centerXAnchor.constraint(equalTo: center.centerXAnchor),
            emptyView.centerYAnchor.constraint(equalTo: center.centerYAnchor),
            emptyView.leadingAnchor.constraint(greaterThanOrEqualTo: center.leadingAnchor, constant: 30),
            emptyView.trailingAnchor.constraint(lessThanOrEqualTo: center.trailingAnchor, constant: -30)
        ])

        let bottomDivider = NSBox()
        bottomDivider.boxType = .separator
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false

        // ---- 底部操作栏 ----
        addBtn.target = self; addBtn.action = #selector(addClicked)
        launchAllBtn.target = self; launchAllBtn.action = #selector(launchAllClicked)
        stopAllBtn.target = self; stopAllBtn.action = #selector(stopAllClicked)
        for b in [addBtn, launchAllBtn, stopAllBtn] {
            b.bezelStyle = .rounded
            b.translatesAutoresizingMaskIntoConstraints = false
        }
        let hint = makeLabel("隔离数据：~/Library/Application Support/MuseMulti/instances/", size: 10, color: .secondaryLabelColor)
        hint.alignment = .right
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(addBtn)
        footer.addSubview(launchAllBtn)
        footer.addSubview(stopAllBtn)
        footer.addSubview(hint)
        NSLayoutConstraint.activate([
            footer.heightAnchor.constraint(equalToConstant: 48),
            addBtn.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            addBtn.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            launchAllBtn.leadingAnchor.constraint(equalTo: addBtn.trailingAnchor, constant: 8),
            launchAllBtn.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            stopAllBtn.leadingAnchor.constraint(equalTo: launchAllBtn.trailingAnchor, constant: 8),
            stopAllBtn.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            hint.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            hint.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            hint.leadingAnchor.constraint(greaterThanOrEqualTo: stopAllBtn.trailingAnchor, constant: 8)
        ])

        root.addSubview(header)
        root.addSubview(topDivider)
        root.addSubview(center)
        root.addSubview(bottomDivider)
        root.addSubview(footer)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            topDivider.topAnchor.constraint(equalTo: header.bottomAnchor),
            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            center.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            center.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            center.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            bottomDivider.topAnchor.constraint(equalTo: center.bottomAnchor),
            bottomDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            footer.topAnchor.constraint(equalTo: bottomDivider.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        mgr.onChange = { [weak self] in self?.reload() }
        reload()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.title = "Muse 多开器"
        view.window?.minSize = NSSize(width: 760, height: 520)
        view.window?.center()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func reload() {
        sourceLabel.stringValue = "原版 Muse \(mgr.sourceVersion) · 分身 = 独立安装副本（/Applications/MuseMulti）+ 独立数据目录，不随原版更新"

        let nums = Set(mgr.instances.map { $0.number })
        // 移除已不存在的行
        for (n, v) in rowViews where !nums.contains(n) {
            rowsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
            rowViews.removeValue(forKey: n)
        }
        // 添加新行 / 更新状态
        for inst in mgr.instances {
            let row: InstanceRowView
            if let existing = rowViews[inst.number] {
                row = existing
            } else {
                row = InstanceRowView(inst: inst)
                row.onLaunch = { [weak self] in self?.mgr.launch(inst) }
                row.onStop = { [weak self] in self?.mgr.stop(inst) }
                row.onReveal = { [weak self] in self?.mgr.revealData(inst) }
                row.onUpdate = { [weak self] in self?.confirmUpdate(inst) }
                row.onDelete = { [weak self] in self?.confirmDelete(inst) }
                rowViews[inst.number] = row
                rowsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            }
            row.update(running: mgr.running.contains(inst.number),
                       busy: mgr.busy.contains(inst.number),
                       prepared: mgr.isPrepared(inst))
        }

        let empty = mgr.instances.isEmpty
        emptyView.isHidden = !empty
        scrollView.isHidden = empty
        launchAllBtn.isEnabled = !empty
        stopAllBtn.isEnabled = !mgr.running.isEmpty
    }

    @objc private func refreshClicked() { mgr.refresh(); reload() }
    @objc private func addClicked() { mgr.addInstance(); reload() }
    @objc private func launchAllClicked() { mgr.launchAll() }
    @objc private func stopAllClicked() { mgr.stopAll() }

    private func confirmUpdate(_ inst: MuseInstance) {
        let srcVer = CloneOps.versionString(Const.sourceApp) ?? "未找到"
        let a = NSAlert()
        a.alertStyle = .informational
        a.messageText = "按当前原版更新「\(inst.displayName)」？"
        a.informativeText = "将用当前原版 Muse（\(srcVer)）重新生成该分身的应用副本，并先停止该分身。分身的本地数据、登录态、钥匙串条目全部保留；原版 Muse 不受影响。"
        a.addButton(withTitle: "更新")
        a.addButton(withTitle: "取消")
        if a.runModal() == .alertFirstButtonReturn {
            mgr.rebuild(inst)
        }
    }

    private func confirmDelete(_ inst: MuseInstance) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "删除「\(inst.displayName)」？"
        a.informativeText = "将删除该分身的应用副本和全部本地数据（登录状态、聊天记录、缓存）。原版 Muse 不受影响，此操作不可撤销。"
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "取消")
        if let btn = a.buttons.first { btn.hasDestructiveAction = true }
        if a.runModal() == .alertFirstButtonReturn {
            mgr.remove(inst)
        }
    }
}

// MARK: - 应用入口

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private let controller = MainViewController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 580),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Muse 多开器"
        w.contentViewController = controller
        w.setFrameAutosaveName("MuseMultiMainWindow")
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        self.window = w
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Muse 多开器", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 Muse 多开器", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let winItem = NSMenuItem()
        main.addItem(winItem)
        let winMenu = NSMenu(title: "窗口")
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winItem.submenu = winMenu

        NSApp.mainMenu = main
    }
}

// MARK: - 命令行模式（便于脚本化 / 排障）
//
// 用法：
//   MuseMulti --cli list
//   MuseMulti --cli add
//   MuseMulti --cli launch 2
//   MuseMulti --cli stop 2
//   MuseMulti --cli remove 2
//   MuseMulti --cli rebuild 2   # 按当前原版重新生成分身副本（保留数据）
//
enum CLI {
    static func run(_ args: [String]) -> Int32 {
        let mgr = InstanceManager()
        guard let cmd = args.first else {
            print("用法: MuseMulti --cli <list|add|launch N|stop N|remove N|rebuild N>")
            return 1
        }
        func waitIdle(_ timeout: TimeInterval = 120) {
            let deadline = Date().addingTimeInterval(timeout)
            // 先让异步任务入队，再等待 busy 清空
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            while Date() < deadline && !mgr.busy.isEmpty {
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            }
        }
        func find(_ n: Int) -> MuseInstance? {
            mgr.refresh()
            return mgr.instances.first { $0.number == n }
        }
        switch cmd {
        case "list":
            mgr.refresh()
            if mgr.instances.isEmpty { print("（暂无分身）") }
            for inst in mgr.instances {
                let st = mgr.running.contains(inst.number) ? "运行中" : (mgr.isPrepared(inst) ? "已就绪" : "未创建副本")
                let ver = mgr.isPrepared(inst) ? (CloneOps.versionString(inst.clonePath) ?? "?") : "-"
                print("\(inst.displayName)\t\(st)\t\(inst.bundleID)\t版本 \(ver)\t\(inst.dataRoot.path)")
            }
            return 0
        case "add":
            mgr.addInstance()
            mgr.refresh()
            if let last = mgr.instances.last { print("已添加 \(last.displayName)") }
            return 0
        case "launch":
            guard args.count >= 2, let n = Int(args[1]), let inst = find(n) else { print("用法: launch <编号>"); return 1 }
            mgr.launch(inst)
            waitIdle()
            mgr.refresh()
            if mgr.isRunning(inst) { print("\(inst.displayName) 已启动") ; return 0 }
            print("\(inst.displayName) 启动失败，日志：\(inst.dataRoot.path)/launch.log")
            return 1
        case "stop":
            guard args.count >= 2, let n = Int(args[1]), let inst = find(n) else { print("用法: stop <编号>"); return 1 }
            mgr.stop(inst)
            waitIdle()
            print("\(inst.displayName) 已停止")
            return 0
        case "remove":
            guard args.count >= 2, let n = Int(args[1]), let inst = find(n) else { print("用法: remove <编号>"); return 1 }
            mgr.remove(inst)
            waitIdle()
            print("\(inst.displayName) 已删除")
            return 0
        case "rebuild":
            guard args.count >= 2, let n = Int(args[1]), let inst = find(n) else { print("用法: rebuild <编号>"); return 1 }
            mgr.rebuild(inst)
            waitIdle()
            mgr.refresh()
            let ver = CloneOps.versionString(inst.clonePath) ?? "?"
            if mgr.isPrepared(inst) { print("\(inst.displayName) 已按当前原版重建，版本 \(ver)") ; return 0 }
            print("\(inst.displayName) 重建失败")
            return 1
        default:
            print("未知命令：\(cmd)")
            return 1
        }
    }
}

@main
struct MuseMultiMain {
    static func main() {
        // 命令行模式：不启动 GUI
        if let idx = CommandLine.arguments.firstIndex(of: "--cli") {
            let rest = Array(CommandLine.arguments[(idx + 1)...])
            exit(CLI.run(rest))
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
