# Muse 多开器（MuseMulti）

一个 macOS 上的 **Muse 多开器**：为每个分身生成独立的安装副本、独立的数据目录与独立的钥匙串命名空间，与原版 `/Applications/Muse.app` 互不影响。原版只读使用，**不修改原版任何文件**。

> GitHub 仓库：<https://github.com/jtnetcc/MuseMulti> · 下载：[Releases](https://github.com/jtnetcc/MuseMulti/releases)

![界面截图](docs/screenshot.png)

## 特性

- **独立安装副本**：每个分身在 `/Applications/MuseMulti/Muse N.app` 单独安装，独立 `CFBundleIdentifier`（`com.meta.endo.multi.N`）与 ad-hoc 签名，绕过 Muse 的单实例限制。
- **全量数据隔离**：启动包装器强制把 `HOME`、`CFFIXED_USER_HOME`、`TMPDIR` 指向 `~/Library/Application Support/MuseMulti/instances/museN/`，Hatch、tokens、WebKit、Caches、Application Support 等全部落在各自目录；访达双击 / Spotlight / `open -b` / 登录项启动同样隔离。
- **钥匙串隔离**：兼容层给 `service` / `account` 追加 `.museN` 后缀，登录令牌与原版及其他分身互不干扰。
- **可正常登录**：兼容层伪造 Meta 签名权限（`keychain-access-groups` 等），解决分身“此 Muse 副本未经 Meta 签名，无法保存登录信息”的问题；实测登录成功且重启后保持登录。
- **原版更新不影响分身**：克隆禁用 Sparkle 自动更新，且**不随原版升级自动重建**——分身固定使用自己的版本；需要升级时在界面点「更新」（或 `--cli rebuild N`），数据与登录态保留。
- **通用二进制**：arm64 + x86_64（Apple Silicon / Intel 通用）。
- **GUI + CLI**：图形界面管理分身，命令行支持脚本化与排障。

## 系统要求

| 项 | 要求 |
| --- | --- |
| 系统 | macOS 13 及以上（在 macOS 27.2.1 / Apple Silicon 上开发验证） |
| 原版应用 | 已安装 `/Applications/Muse.app`（开发验证版本：17.1 / build 1140073630） |
| 磁盘权限 | `/Applications` 对当前用户可写（用于放置分身副本） |
| 构建依赖 | 仅重新编译时需要 Xcode Command Line Tools（`swiftc`、`clang`） |

## 下载安装

- **方式 A**：到 [Releases](https://github.com/jtnetcc/MuseMulti/releases) 下载 `MuseMulti-1.0.0.dmg`，双击挂载后把 `MuseMulti.app` 拖入 `Applications`。
- **方式 B**：从源码构建（见下文），产物为 `MuseMulti/MuseMulti.app`。

首次打开若被 Gatekeeper 拦截（本项目使用 ad-hoc 签名），在 Finder 中右键 `MuseMulti.app` →「打开」一次即可。

## 使用

### 图形界面

打开 `MuseMulti.app`：

| 按钮 | 作用 |
| --- | --- |
| 添加分身 | 新增 Muse 2、Muse 3…（首次启动时才复制副本） |
| 启动 / 激活 | 未运行时：创建独立副本（首次）→ 启动；已运行时：把该分身窗口提到前台 |
| 停止 | 先温和退出，4 秒未退则强制结束 |
| 更新 | 按当前原版重新生成该分身的应用副本（保留本地数据、登录态、钥匙串条目） |
| 数据 | 在访达中打开该分身的独立数据目录 |
| 删除 | 二次确认后删除副本 + 数据目录 + 偏好残留 |
| 全部启动 / 全部停止 | 批量操作 |
| 刷新 | 手动刷新状态（平时每 1.5 秒自动刷新） |

首次使用：添加分身 → 启动 → 在出现的 `登录` 窗口中用另一个账号登录 → 完成。

### 命令行

```bash
APP="/Applications/MuseMulti.app/Contents/MacOS/MuseMulti"
"$APP" --cli list          # 列出分身、状态、版本与数据目录
"$APP" --cli add           # 添加一个分身
"$APP" --cli launch 2      # 启动 Muse 2（首次自动克隆+重签）
"$APP" --cli stop 2        # 停止 Muse 2
"$APP" --cli rebuild 2     # 按当前原版重建副本（保留数据与登录态）
"$APP" --cli remove 2      # 删除 Muse 2（副本+数据）
```

环境变量 `MUSEMULTI_CLONES_DIR` 可把分身安装根目录改到 `/Applications` 下的其他子目录（必须仍在 `/Applications` 下，否则 Muse 启动时会自移动到 `/Applications`）。

## 隔离与原理

| 维度 | 原版 Muse | 分身 Muse N |
| --- | --- | --- |
| 安装路径 | `/Applications/Muse.app` | `/Applications/MuseMulti/Muse N.app` |
| Bundle ID | `com.meta.endo` | `com.meta.endo.multi.N` |
| 签名 | Meta 官方签名 | ad-hoc 重签（保留 `disable-library-validation`、`allow-dyld-environment-variables`、`audio-input`、`camera`） |
| 数据目录 | `~/Library/...` 原版路径 | `~/Library/Application Support/MuseMulti/instances/museN/home` |
| 钥匙串条目 | 无后缀 | `service` / `account` 带 `.museN` 后缀 |
| 偏好 plist | `com.meta.endo.plist` | `com.meta.endo.multi.N.plist` |
| 自动更新 | 原版 Sparkle | 已禁用（`SUFeedURL` 置空） |
| 原版升级 | 更新 `/Applications/Muse.app` | 不受影响；需手动「更新」才切换版本 |

### 兼容层（`libMuseMultiFix.dylib`）

克隆副本是 ad-hoc 签名，无法携带 Meta 的受限权限。包装器通过 `DYLD_INSERT_LIBRARIES` 向 `Muse.real` 注入兼容层（只作用于分身进程，不影响原版和系统其他应用）：

1. `SecTaskCopyValueForEntitlement` / `SecCodeCopySigningInformation`：返回伪造的 Meta 权限与 TeamID，让分身通过应用自身的“已授权副本”检查；
2. `SecItemAdd` / `SecItemCopyMatching` / `SecItemUpdate` / `SecItemDelete` / `SecKeyCreateRandomKey`：去掉分身无权使用的 `kSecAttrAccessGroup`、`kSecUseDataProtectionKeychain`、`kSecAttrSynchronizable`，改走登录钥匙串；并给 `service` / `account` 追加 `.museN` 后缀实现命名空间隔离；
3. 原始函数地址通过解析 Security.framework 镜像的导出 trie 获得（`DYLD_INTERPOSE` 下 `dlsym` 会被 dyld 重定向回替换函数，不能直接使用）。

> 更详细的原理、排障与验证记录见 [交接文档.md](交接文档.md)。

## 目录结构

```
.
├── README.md
├── LICENSE
├── 交接文档.md                 # 技术细节、排障、验证记录
├── docs/
│   └── screenshot.png
└── MuseMulti/
    ├── build.sh                # 构建 MuseMulti.app
    ├── package.sh              # 构建 + 生成 dist/MuseMulti-1.0.0.dmg
    ├── Resources/AppIcon.icns  # 应用图标
    └── Sources/
        ├── MuseMultiApp.swift  # 多开器全部源码（AppKit UI + 克隆/签名/启动 + CLI）
        ├── clone_wrapper.c     # 分身启动包装器（注入 HOME/TMPDIR/钥匙串软链接/兼容层）
        └── keychain_fix.m      # 兼容层源码（权限伪造 + 钥匙串隔离）
```

运行时产物（不进入版本库）：

- `/Applications/MuseMulti/Muse N.app`：分身副本
- `~/Library/Application Support/MuseMulti/instances/museN/`：分身数据目录（`home/`、`tmp/`、日志）
- `~/Library/Application Support/MuseMulti/clone-entitlements.plist`：重签用 entitlements

## 从源码构建

```bash
cd MuseMulti
./build.sh      # 编译 arm64 + x86_64 → 打包图标 → ad-hoc 签名 → MuseMulti.app
./package.sh    # 构建并生成 dist/MuseMulti-1.0.0.dmg
```

## 已知限制

- **分身需要重新登录**：分身与原版登录态互相隔离，每个分身需用自己的账号登录。
- **Passkey 不可用**：分身中建议使用账号密码 / 验证码登录。
- **系统权限需单独授权**：麦克风、摄像头、辅助功能、屏幕录制等 TCC 权限按 bundle id 隔离，分身首次使用需在「系统设置 → 隐私与安全性」为 `Muse N` 单独授权。
- **Muse 版本适配**：针对 17.1 开发验证；若后续 Muse 修改签名/钥匙串校验逻辑，兼容层可能需要更新。
- **请勿重命名克隆文件夹**：包装器按 `Muse N.app` 目录名解析分身编号。
- **Chrome 扩展桥接**：`~/Library/Application Support/Muse/ChromeBridge` 位于真实 HOME，同一时间只有一个实例能连 Chrome 扩展。

## 免责声明

- 本项目与 Meta 无关，未获 Meta 认可或授权；Muse 及相关商标归其权利人所有。
- 本项目不包含、不分发 Muse 的任何二进制文件；使用者需自行安装正版 Muse。
- 仅供个人学习与在自己合法账号上管理多实例使用，请遵守 Muse 的服务条款及当地法律法规。

## License

[MIT](LICENSE)
