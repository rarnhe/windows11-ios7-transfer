# Windows 11 & iOS 7 局域网双向读写传输工具 (`windows11-ios7-transfer`)

面向可信局域网的跨代设备文件与照片双向传输工具，同时支持 **Windows 11**（零 Node 依赖的资源管理器右键 `wscript.exe` / `cscript.exe` ES3 宿主，以及 `Node.js` 宿主）和 **已越狱 iOS 7（iPad Air 一代 `arm64`）**（桌面拨杆开关 `Transfer.app` + 后台 `JavaScriptCore` 守护进程 `jsc_daemon`）。

在可信局域网内采用**免密直连设计**：同一局域网内的任意设备只要在浏览器中输入正确的共享网址（如 `http://192.168.1.88:8787/`），即可直接获得完整的 **读权限**（浏览、预览、单文件下载、**顺序下载全部**）与 **写权限**（多文件分块上传、拖拽上传、新建子文件夹、删除文件）。

---

## 快速启动

安装依赖后在仓库根目录运行 `node build.ts`。以下命令每次任选一条，默认端口为 8787。

| 命令 | 共享目录 |
| --- | --- |
| `node src\host\node.ts` | 仓库的 `assets` |
| `node src\host\node.ts dist` | 当前工作目录下的 `dist` |
| `cscript //nologo //E:JScript dist\transfer_cscript.js` | JS 文件所在目录 |
| `cscript //nologo //E:JScript dist\transfer_cscript.js "D:\旅行 照片"` | 指定目录，相对路径从当前工作目录解析 |

自动打开的 `http://127.0.0.1:8787/` 是本机控制页。请将页面里显示的局域网网址发给 iPad，保持本机页面打开。关闭最后一个本机控制页后约 2 秒自动停止 Node 或 cscript 服务，进行中的传输也会断开。刷新和关闭远端页面不会主动停服。控制页依靠浏览器 EventSource 连接，未打开控制页时仍可手动停止。

若其他设备无法打开，先在电脑上核对 `ipconfig` 中实际 Wi-Fi 或以太网的 IPv4，检查网页分享地址是否一致。避免使用虚拟网卡地址。确认两台设备之间允许互访，检查 Windows 防火墙专用网络的入站规则。Node 由 node.exe 监听，WSH 由 `%LOCALAPPDATA%\TransferHttp` 内当前版本的 HTTP 程序监听。程序不会自动修改防火墙。

Node 前台运行时按 Ctrl+C 停止。WSH 后台运行时用 `cscript //nologo dist\transfer_cscript.js --stop` 停止。两个宿主均在监听成功后调用浏览器。仅在可信局域网中使用，目录可被其他设备读写和删除，建议为日常传输指定专用目录。构建会覆盖同名发布文件，保留其余文件和子目录。`state` 存储缓存及守护进程状态。

WSH 使用系统 .NET Framework 4.x 的 csc.exe 首次编译内嵌 C# TcpListener，按源码 SHA-256 缓存在 `%LOCALAPPDATA%\TransferHttp`，通过标准输入输出连接 cscript 路由。配置采用 UTF-16，传输帧采用 ASCII 和 Base64。无需 PowerShell、注册 DLL 或安装 Node。iOS 7 将 `transfer_ios7.js` 部署为守护进程的 `main.js`，手动开启时打开 Safari，后台恢复保持静默。

`npm test` 生成 `test_report.md`。Actions 在 Windows、Ubuntu、macOS 各自上传报告，Windows 另测真实 cscript 和 .NET 服务并上传两个单文件脚本。

## 一、环境配置

### 1. Windows 11 Node.js 环境配置（构建与开发必配）

在打开 CMD 执行构建或测试前，请先将本地便携版 Node.js 加入当前会话 `PATH`：

```bat
set "PATH=C:\Users\User\Projects\smallTools\node-v26.15.1-win-x64;%PATH%"
node -v
```

如果使用 PowerShell，可执行：

```powershell
$env:PATH = "C:\Users\User\Projects\smallTools\node-v26.15.1-win-x64;$env:PATH"
node -v
```

> 说明：Windows 资源管理器右键日常共享运行时调用的是系统内置 `C:\Windows\System32\wscript.exe` 执行 `dist\transfer_cscript.js`，**日常右键共享不依赖 Node.js**；Node.js 仅在编译构建（`npm run build` / `npm run build:ios7`）、运行测试（`npm test`）或使用 Node 守护模式时需要。

### 2. WSL 环境配置（仅编译 iOS 7 `.ipa` / `.deb` 时需要）

`npm run build:ios7` 在 Windows 下通过 WSL 调用 Theos 交叉编译 iOS 7 `arm64` 原生二进制。

- **自动下载与 CRLF 防护**：`script/build-ios7.ts` 已内置宿主机侧工具链预下载（自动缓存至 `.theos-cache/`，首次运行自动装配 Theos、`iPhoneOS11.4.sdk`、Linux `arm64` Clang/ld64 工具链及 `ldid`），并通过内存 LF 管道向 `wsl.exe` 传输脚本、强制开启 `WSL_UTF8=1`，彻底避免 Windows Git `CRLF` 导致的 `set: pipefail: invalid option name` 报错以及 WSL 控制台乱码。
- **消除 WSL 代理提示（可选）**：若终端出现 `wsl: 检测到 localhost 代理配置，但未镜像到 WSL。NAT 模式下的 WSL 不支持 localhost 代理`，可在 `%USERPROFILE%\.wslconfig`（即 `C:\Users\User\.wslconfig`）中写入以下配置并执行 `wsl --shutdown` 重启 WSL：

```ini
[wsl2]
networkingMode=mirrored
```

---

## 二、架构说明

### 1. 六边形架构（Hexagonal Architecture）与目录布局

项目源码按业务职责而非技术名词划分为扁平的六边形架构分层，`src/` 各分层目录内不再嵌套更深层子目录（原生 Objective-C 工程独立位于 `src/native/`）：

```text
windows11-ios7-transfer/
├── assets/
│   └── index.html              # 唯一前端页面（兼容 iOS 7 Safari ES5，构建时 Base64 内嵌至单文件 JS）
├── dist/                       # 扁平化构建产物目录（无任何一级子文件夹）
│   ├── transfer_cscript.js     # Windows WSH (cscript/wscript) 纯 ASCII ES3 单文件包
│   ├── transfer_ios7.js        # iOS 7 JavaScriptCore ES5.1 单文件包
│   ├── install-folder-share.reg    # Windows 11/10 资源管理器右键菜单安装脚本（UTF-16LE BOM）
│   ├── uninstall-folder-share.reg  # Windows 11/10 资源管理器右键菜单卸载脚本（UTF-16LE BOM）
│   ├── Transfer.ipa            # build:ios7 生成的 iOS 7 arm64 越狱可用 IPA（内附 daemon 部署组件）
│   └── com.local.transfer_1.0.0_iphoneos-arm.deb  # build:ios7 生成的 Cydia/dpkg 一键安装包
├── build.ts                # 单文件 JS 打包器（esbuild + Babel IE6/ES3 & ES5 + acorn 语法校验 + .reg 生成）
├── script/
│   ├── build-ios7.ts           # Windows/WSL/Linux 自举式 Theos IPA/DEB 构建入口
│   └── package-ios.sh          # Theos 编译、ldid 伪签名与 IPA/DEB 打包脚本
├── src/
│   ├── port/                   # 端口层：file-port.ts、http-port.ts
│   ├── core/                   # 核心层：共享路由 (router.ts)、会话编排 (album.ts)、照片校验复制用例 (transfer.ts)
│   ├── shared/                 # 共享层：页面渲染 (gallery.ts)、Base64/媒体工具 (media.ts)、网段校验 (pairing.ts)
│   ├── adapter/                # 适配器层：按 node、activex、cocoa 分离文件与 HTTP 实现，另有 Node 配对及 SFTP
│   ├── host/                   # 宿主入口层（严格仅 4 个文件：node.ts、ios7.ts、wsh.ts、wsh_legacy.js）
│   └── native/                 # iOS 7 Objective-C 原生控制面 (Transfer.app) 与执行面 (jsc_daemon)
└── tests/                      # 架构约束校验、Node 读写集成测试与 iOS 7/WSH 双沙箱端到端测试
```

### 2. 单文件 JS 打包设计（参考 `rarnhe/faci-not-fancy`）

`build.ts` 将 TypeScript 模块与 `assets/index.html` 完整打包进单一 `.js` 文件，`dist/` 下**不生成任何子目录，且仅输出两个 `.js` 文件**：

1. **资源内嵌**：将 `assets/index.html`（经 `acorn` ES5 静态语法校验）编码为 4KB 分块 Base64 数组（`transferHtmlBase64`）注入脚本头部，运行时按需纯 ES3 UTF-8 解码，无需依赖外部 HTML 文件。
2. **`dist/transfer_cscript.js`（Windows WSH 纯 ASCII ES3）**：拼接 `src/host/wsh_legacy.js` 兼容层后，由 `esbuild` 静态链接模块，再经 Babel（`@babel/preset-env` `ie: 6` + 保留字属性转换 + 正则字面量转 `new RegExp(...)` + 启动期正则预校验 + 非 ASCII 转 `\uXXXX`）降级，最后通过 `acorn`（`ecmaVersion: 3, allowReserved: false`）严格校验。
3. **`dist/transfer_ios7.js`（iOS 7 JSC ES5.1）**：由 `esbuild` + TypeScript ES5 转译并通过 `acorn`（`ecmaVersion: 5`）校验。

### 3. iOS 7 控制面与执行面解耦架构

针对 **iPad Air 一代（A7 `arm64`，iOS 7.0+，已越狱）**，采用「桌面无状态轻量开关 + 后台系统守护进程」解耦设计：

- **控制面（`/Applications/Transfer.app`）**：仅链接 `UIKit`、`Foundation`、`AudioToolbox`（不加载 `JavaScriptCore`）。点击拟物化拨杆开关图标后，通过 `<notify.h>` 读取并翻转 `com.local.jsc.toggle` 的 64 位状态寄存器，更新桌面角标（开启为 `1`，关闭消除）并播放反馈音效，随后调用 `suspend` 平滑退回桌面并退出，常驻内存为零。
- **执行面（`/usr/local/bin/jsc_daemon`）**：由 `/Library/LaunchDaemons/com.local.jscdaemon.plist` 以 `mobile` 用户托管运行，仅链接 `Foundation` 与 `JavaScriptCore`（严禁链接 `UIKit`）。内部所有通知、定时器、HTTP 请求与 `JSContext` 调用均收敛于单一串行队列 `com.local.jsc.queue`，通过 `/var/mobile/JSCTools/.state` 同步重启状态，动态加载 `IOKit` `IOPMAssertionCreateWithName` 实现锁屏保活，并在每次开启时从 `/var/mobile/JSCTools/main.js` 热加载业务脚本。

---

## 三、构建与使用说明

### 1. 安装依赖、构建与测试

```bat
set "PATH=C:\Users\User\Projects\smallTools\node-v26.15.1-win-x64;%PATH%"

:: 安装依赖
npm install

:: 编译生成 dist/transfer_cscript.js、dist/transfer_ios7.js 及 dist/*.reg
npm run build

:: 运行类型检查 + 构建 + 全套架构与读写测试
npm test

:: 通过 WSL + Theos 编译生成 dist/Transfer.ipa 与 dist/com.local.transfer_1.0.0_iphoneos-arm.deb
npm run build:ios7
```

---

### 2. Windows 11 资源管理器右键共享使用说明

1. 先运行 `npm run build`，确认 `dist\` 目录下已生成 `transfer_cscript.js` 与 `install-folder-share.reg`（注意：`.reg` 内记录的是当前项目 `dist\transfer_cscript.js` 的绝对路径，移动项目目录后请重新执行 `npm run build` 并重新导入）。
2. 双击 **`dist\install-folder-share.reg`** 并确认导入注册表（写入当前用户 `HKEY_CURRENT_USER\Software\Classes`，无需管理员权限；如需卸载双击 `dist\uninstall-folder-share.reg` 即可）。
3. **在文件资源管理器中触发共享**：
   - 支持在 **任意文件夹上右键**、**文件夹右侧空白处右键**、**「图片 / 文档」等库文件夹空白处右键**、**右侧列表中的任意文件上右键（自动共享该文件所在文件夹）** 以及 **磁盘分区上右键**。
   - **Windows 11 右键菜单提示**：Windows 11 默认弹出新版精简右键菜单，传统注册表扩展项默认折叠在二级菜单中：
     - **方式 A（无需改系统设置）**：在文件管理器中按住 **`Shift + 右键`**（或右键后点击底部的 **「显示更多选项」**），菜单**顶部第一项**即为 **「通过局域网共享此文件夹 (Win11 / iOS 7)」**（空白处右键同时提供 **「停止局域网文件夹共享 (Win11 / iOS 7)」**）。
     - **方式 B（可选：让 Windows 11 普通单击右键直接显示完整菜单）**：在 CMD 中执行以下命令并重启资源管理器：
       ```bat
       reg add "HKCU\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32" /f /ve
       taskkill /f /im explorer.exe & start explorer.exe
       ```
       （如需恢复 Windows 11 默认折叠菜单：`reg delete "HKCU\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}" /f` 后重启 `explorer.exe`。）
4. 点击 **「通过局域网共享此文件夹 (Win11 / iOS 7)」** 后，后台自动隐式启动局域网 HTTP 读写服务（默认端口 `8787`），并在本机默认浏览器打开 `http://<本机局域网IP>:8787/`，将该网址输入同一 Wi-Fi 下的 iPad Safari 即可双向传输文件。

---

### 3. iOS 7（iPad Air 一代，已越狱）安装与使用说明

编译执行 `npm run build:ios7` 后，`dist/` 下会生成 `com.local.transfer_1.0.0_iphoneos-arm.deb` 与 `Transfer.ipa`。

#### 推荐方式：通过 `.deb` 一键完整安装（同时部署桌面开关与后台守护进程）

将 `dist/com.local.transfer_1.0.0_iphoneos-arm.deb` 通过 SCP / Filza 传至已越狱 iPad，在 SSH 终端以 `root` 执行：

```sh
dpkg -i /var/mobile/com.local.transfer_1.0.0_iphoneos-arm.deb
```

安装脚本会自动完成：
- 部署桌面开关 `/Applications/Transfer.app` 并执行 `uicache` 刷新桌面图标；
- 部署守护进程 `/usr/local/bin/jsc_daemon` 与 `/Library/LaunchDaemons/com.local.jscdaemon.plist`（以 `mobile` 用户运行）；
- 部署业务脚本 `/var/mobile/JSCTools/main.js` 并通过 `launchctl load -w` 启动守护监听。

> 若使用 `dist/Transfer.ipa` 解压/安装，`Payload/Transfer.app/daemon/` 内同样完整附带了 `jsc_daemon`、`com.local.jscdaemon.plist`、`main.js` 与一键部署脚本 `install.sh`（在越狱终端以 `root` 运行 `sh install.sh` 即可激活后台守护进程）。

#### 日常使用与热更新

- **开启共享**：点击 iPad 桌面上的 **Transfer** 拨杆图标 -> 角标变为 `1` 并响起提示音 -> 后台启动 `/var/mobile/Media/DCIM` 局域网读写服务并自动跳转 Safari 打开 `http://<iPad局域网IP>:8787/`。
- **关闭共享**：再次点击桌面 **Transfer** 图标 -> 角标消失，后台彻底销毁 `JSContext`、关闭端口并释放锁屏电源断言。
- **脚本热更新**：后续修改前端或 TS 逻辑后，只需运行 `npm run build`，将生成的 `dist/transfer_ios7.js` 覆盖到 iPad 的 `/var/mobile/JSCTools/main.js`，在桌面关开一次图标即刻生效，无需重装 IPA/DEB。

---

### 4. 网页端免密读写功能说明

同一局域网设备访问 `http://<共享端IP>:8787/` 后直接进入单页控制台（`assets/index.html`）：

- **读操作（Read）**：
  - 支持按 **全部 / 照片 / 视频 / 其他文件** 及 **子文件夹** 筛选，支持 **网格 / 列表** 视图切换与全屏灯箱左右滑动预览。
  - 点击 **「顺序下载全部」**：自动对当前列表中的所有文件逐个按顺序下载（Windows 11 / 现代浏览器采用 XHR Blob 精确进度模式；iOS 7 Safari 自动切换节流队列模式），避免多文件并发阻塞。
- **写操作（Write）**：
  - 点击 **「上传照片 / 文件」**（或在电脑浏览器中直接将多个文件拖拽到页面顶部区域）：按 2 MB 分块流式写入当前选定的目标目录；针对 iOS 7 Safari 从相册多选上传时所有图片均命名为 `image.jpg` 的特性，服务端自动执行防覆盖重命名（`image.jpg`、`image_1.jpg`、`image_2.jpg`…）。
  - 点击 **「新建文件夹」**：直接在远端共享目录下创建新子目录并切换为当前上传目标目录。
  - 点击文件卡片、列表行或全屏预览右上角的 **「删除」**：经确认后直接从共享目录移除对应文件。
