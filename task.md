# 架构设计与任务规划 (`feat/transfer-files`)

> 目标分支：`feat/transfer-files`（`rarnhe/windows11-ios7-transfer`）
> 本文档完成以下两项工作：**1. 六边形架构文件夹分层设计**；**2. iOS 7（iPad Air 一代越狱）控制面/执行面解耦方案与构建链路的可行性分析**。本次不包含具体业务代码实现。

---

## 一、目标目录结构与六边形架构分层

遵循**六边形架构（Hexagonal Architecture）**，在 `src/` 下按职责分为 `adapter`、`port`、`shared`、`host` 四个一级分类目录，**不再嵌套更深层子文件夹**；文件按**业务功能**命名，而非技术实现名称。

```text
windows11-ios7-transfer/
├── assets/                     # 静态 HTML 页面资源
│   ├── album.html              # 相册浏览页
│   └── login.html              # 登录/配对页
├── dist/                       # 构建产物目录（.gitignore 忽略）
│   ├── host_ios7.js            # iOS 7 JSC 可执行的 ES5 脚本
│   ├── host_cscript.js         # Windows cscript 可执行的 ES3 脚本（无 Node 依赖）
│   └── *.ipa                   # iPad Air (iOS 7, arm64) 越狱可用 IPA（及配套 Daemon 产物）
├── native/                     # iOS 7 Objective-C 原生壳与守护进程源码（独立于 src/）
│   ├── toggle/                 # JSCToggle.app（桌面开关，控制面）
│   └── daemon/                 # jsc_daemon（LaunchDaemon，执行面）+ plist
├── script/                     # 根目录独立构建脚本文件夹
│   ├── build.ts                # 编译生成 dist/host_ios7.js、dist/host_cscript.js 等
│   └── build-ios7.ts           # 调用 Theos 编译并打包 iOS 7 IPA 至 dist/
├── src/                        # TypeScript 源码（严格两层，无更深嵌套）
│   ├── adapter/                # 适配器层：外部 I/O、HTTP 服务、SSH/文件传输、相册存储等具体实现
│   ├── port/                   # 端口层：输入/输出接口契约（相册、传输、宿主能力等）
│   ├── shared/                 # 共享层：领域模型、纯业务逻辑、通用工具（对应原需求中的 shhared）
│   └── host/                   # 宿主入口层（严格仅保留以下 4 个文件）
│       ├── node.ts             # Node.js 宿主入口
│       ├── ios7.ts             # iOS 7 JavaScriptCore 宿主入口
│       ├── wsh.ts              # Windows Script Host (cscript) 宿主入口
│       └── wsh_legacy.js       # ES3 兼容胶水脚本（使 cscript 脱离 Node.js 运行）
├── tests/                      # 根目录独立测试与 CI 文件夹
│   ├── ci.ts                   # CI 总入口
│   ├── gallery.ts              # 相册浏览测试
│   └── transfer.ts             # 文件传输测试
├── config.json
├── package.json
├── tsconfig.json
└── task.md                     # 本文档
```

### 分层约束说明

1. **目录深度约束**：`src/` 下仅允许 `adapter/`、`port/`、`shared/`、`host/` 四个目录，目录内直接放置 `.ts`（及 `host/wsh_legacy.js`）文件，不建立子文件夹。
2. **命名约束**：`adapter/`、`port/`、`shared/` 中的文件名按功能命名（如 `album.ts`、`transfer.ts`、`pairing.ts`、`photos.ts`），不按技术名称命名（如 `http.ts`、`ssh.ts`、`fs.ts`）。
3. **`src/host/` 文件约束**：严格限定为 `node.ts`、`ios7.ts`、`wsh.ts`、`wsh_legacy.js` 共 4 个文件（需清理现有分支中多余的 `ios7-legacy.js`）。
4. **原生代码位置**：现有分支中的 `src/native/` 包含 Objective-C 源码与 `Resources/` 子目录，为满足 `src/` 内仅保留 `adapter`、`port`、`shared`、`host` 且无更深层文件夹的要求，后续实施时将原生工程迁移至根目录 `native/` 下。

---

## 二、现有分支文件迁移映射（参考）

当前 `feat/transfer-files` 分支已有文件与目标结构的对应关系：

| 现有路径 | 目标路径 / 处理方式 | 说明 |
| --- | --- | --- |
| `src/transfer/copy-ports.ts` | `src/port/transfer.ts` | 传输端口定义 |
| `src/browsing/open-album.ts` | `src/port/album.ts` + `src/shared/album.ts` | 拆分宿主端口契约与共享逻辑 |
| `src/photos/photos.ts` | `src/adapter/photos.ts`（或拆分端口至 `src/port/photos.ts`） | 相册数据读取适配 |
| `src/browsing/server.ts`, `control.ts` | `src/adapter/gallery-server.ts`, `src/adapter/gallery-control.ts` | 浏览服务与控制适配器 |
| `src/transfer/copy-photos.ts`, `pair.ts`, `sync.ts` | `src/adapter/transfer.ts`, `src/adapter/pair.ts`, `src/adapter/sync.ts` | 传输与配对适配器 |
| `src/host/node.ts`, `ios7.ts`, `wsh.ts`, `wsh_legacy.js` | 保留在 `src/host/` | 更新内部 import 路径 |
| `src/host/ios7-legacy.js` | **移除** | 由 `build.ts` 或 `ios7.ts` 统一处理，确保 `host/` 仅 4 个文件 |
| `src/native/*` | 迁移至 `native/` | 重构为 `JSCToggle.app` + `jsc_daemon` 双模块 |
| `assets/album.html`, `login.html` | 保持在 `assets/` | 已符合要求 |
| `tests/*` | 保持在 `tests/` | 更新 import 路径与构建产物名校验 |
| `script/build.ts`, `script/build-ios7.ts` | 保持在 `script/` | 调整产物名为 `dist/host_ios7.js`、`dist/host_cscript.js` 与 `dist/*.ipa` |

---

## 三、架构可行性分析与确认

### 1. 六边形架构与多宿主（Node / iOS 7 JSC / Windows cscript）可行性：**可行**

- **核心解耦**：业务逻辑与协议处理放在 `src/shared/`，对外依赖通过 `src/port/` 抽象，不同运行环境在 `src/host/` 中注入各自的能力实现。
- **ES3 兼容（`dist/host_cscript.js`）**：
  - Windows `cscript.exe`（JScript 5.8）仅支持 ES3，不支持 `Object.defineProperty`、`Array.prototype.forEach/map`、保留字属性名及尾逗号。
  - `script/build.ts` 可通过 `esbuild` 打包后，使用 TypeScript 编译器降级至 `ts.ScriptTarget.ES3`，并拼接 `src/host/wsh_legacy.js`（提供必要的 ES3 入口/polyfill），最后用 `acorn` 以 `{ ecmaVersion: 3 }` 做静态语法校验，确保零 Node 依赖直接运行。
- **ES5 兼容（`dist/host_ios7.js`）**：
  - iOS 7 内置 `JavaScriptCore` 完整支持 ES5.1。
  - `script/build.ts` 将 `src/host/ios7.ts` 打包并降级至 `ts.ScriptTarget.ES5`，用 `acorn` 以 `{ ecmaVersion: 5 }` 校验后输出至 `dist/host_ios7.js`。

### 2. iOS 7 控制面（`JSCToggle.app`）与执行面（`jsc_daemon`）解耦架构可行性：**完全可行**

针对目标设备 **iPad Air 一代（Apple A7, `arm64`, iOS 7.0+，已越狱）**：

| 模块 | 技术方案 | 可行性结论 |
| --- | --- | --- |
| **IPC 与状态存储** | `<notify.h>`（Darwin Notification `com.local.jsc.toggle` + 64-bit `notify_set_state` / `notify_get_state`） | **可行**。iOS 7 原生系统库支持，无需文件锁，微秒级响应，跨进程安全。 |
| **控制面 (`JSCToggle.app`)** | 极简 `UIApplication` 壳，不链接 `JavaScriptCore`；启动时翻转状态、更新图标角标、播放系统提示音，调用 `suspend` 后延迟 `exit(0)` | **可行**。体积极小、启动瞬时完成，视觉体验平滑。 |
| **执行面 (`jsc_daemon`)** | Theos `iphone/tool` 模板，仅链接 `Foundation` + `JavaScriptCore`（不链接 `UIKit`），以 `mobile` 用户运行于 `LaunchDaemon` | **可行**。常驻内存约 3~5 MB，通过 `dispatch_main()` 零空转，串行 GCD 队列保证 `JSContext` 线程安全。 |
| **热更新与持久化** | 从 `/var/mobile/JSCTools/main.js`（即 `dist/host_ios7.js`）每次开启时重新加载；`/var/mobile/JSCTools/.state` 同步重启后状态 | **可行**。SSH 覆盖脚本即可热更新，无需重装 App。 |

### 3. Theos 编译与打包链路可行性及关键注意点

1. **工具链与 MinGW 路径说明**：
   - iOS 7 `arm64` Mach-O 交叉编译依赖 **Theos + Clang + `iPhoneOS9.3.sdk`（部署目标 `7.0`）+ `ld64` + `ldid`（伪签名）**，该工具链在 Linux / WSL 环境下最为成熟稳定。
   - 用户提供的 Windows MinGW 路径（`C:\Users\User\Projects\smallTools\x86_64-16.2.0-release-posix-seh-ucrt-rt_v14-rev1\mingw64\bin`）可用于 Windows 侧原生辅助工具编译，无法直接生成 iOS `arm64` Mach-O 二进制；`script/build-ios7.ts` 在 Windows 下应继续通过 WSL 调用 Theos，在 Linux 环境下直接调用 Theos。
2. **`.ipa` 产物与 `LaunchDaemon` 部署的衔接（需重点注意）**：
   - 标准 `.ipa`（`Payload/JSCToggle.app`）通过越狱 AppSync 安装后会落盘在沙盒目录，无法自动安装 `/usr/local/bin/jsc_daemon` 和 `/Library/LaunchDaemons/com.local.jscdaemon.plist`。
   - **推荐实现方案**：`script/build-ios7.ts` 在 `dist/` 下统一产出：
     1. `dist/JSCToggle.ipa`：已伪签名的标准 `.ipa` 包（满足 `.ipa` 产物要求）；
     2. `dist/ios7-daemon/`（或 `.deb` 包）：包含 `jsc_daemon`、`com.local.jscdaemon.plist`、`JSCToggle.app`、`host_ios7.js`（作为 `main.js`）及一键部署脚本，方便越狱设备通过 SSH/dpkg 完整安装控制面与执行面。
3. **锁屏保活（按需）**：
   - 如需锁屏不插电持续运行，可在 `jsc_daemon` 中按需引入 `IOKit` 的 `IOPMAssertionCreateWithName`；否则建议插电运行以减少电量消耗。

---

## 四、后续实施任务清单

- [ ] **阶段 1：目录重构与六边形分层迁移**
  - 建立 `src/adapter/`、`src/port/`、`src/shared/`，清理旧目录（`src/browsing/`、`src/photos/`、`src/transfer/`、`src/native/`）。
  - 精简 `src/host/` 仅保留 `node.ts`、`ios7.ts`、`wsh.ts`、`wsh_legacy.js`。
- [ ] **阶段 2：构建脚本升级 (`script/build.ts`)**
  - 输出 `dist/host_ios7.js`（ES5 + `acorn` 校验）与 `dist/host_cscript.js`（ES3 + `acorn` 校验）。
  - 更新 `package.json` 与 `tests/ci.ts` 验证全部构建产物与测试。
- [ ] **阶段 3：iOS 7 原生双模块与 Theos 构建 (`native/` + `script/build-ios7.ts`)**
  - 实现 `JSCToggle.app`（Darwin Notification + 角标 + 音效 + `suspend` 退出）。
  - 实现 `jsc_daemon`（串行 GCD 队列 + `JSContext` 生命周期管理 + Native API 注入 + 热加载 `main.js`）。
  - 配置 Theos 环境与 `script/build-ios7.ts`，产出 `dist/JSCToggle.ipa` 及守护进程部署包。
- [ ] **阶段 4：端到端验证**
  - 运行 `npm test`（`typecheck` + `build` + `tests/ci.ts`）。
  - 验证 `build-ios7.ts` 产物结构与 `arm64` Mach-O 架构信息。
