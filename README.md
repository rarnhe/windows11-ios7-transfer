# Windows 11 & iOS 7 局域网双向读写传输工具 (`windows11-ios7-transfer`)

面向可信局域网的跨代设备文件与媒体双向传输工具，同时支持 **Windows 11**（零 Node 依赖的资源管理器右键 `wscript.exe` / `cscript.exe` ES3 宿主，以及 `Node.js` 宿主）和 **已越狱 iOS 7（iPad Air 一代 `arm64`）**（SpringBoard 零闪屏桌面双态城池图标开关 + 后台 `transferd` 守护进程 + 系统照片/视频库与持久通知中心深度集成）。

在可信局域网内采用**免密直连设计**：同一局域网内的任意设备只要在浏览器中输入正确的共享网址（如 `http://192.168.1.88:8787/`），即可直接获得完整的 **读权限**（自然排序一次全量展示、320px 原生缩略图加速、断点续看、灯箱胶片条预览、单文件下载、**顺序下载全部**）与 **写权限**（高速 Keep-Alive 流式上传照片/视频、上传文件夹/相簿为独立同步相簿、实时入库进度展示、删除文件及独立同步相簿）。

---

## 快速启动

安装依赖后在仓库根目录运行 `node build.ts`（或 `npm run build`）。以下命令每次任选一条，默认端口为 `8787`。

| 命令 | 共享目录 |
| --- | --- |
| `node src\host\node.ts` | 仓库的 `assets` |
| `node src\host\node.ts dist` | 当前工作目录下的 `dist` |
| `cscript //nologo //E:JScript dist\transfer_cscript.js` | JS 文件所在目录 |
| `cscript //nologo //E:JScript dist\transfer_cscript.js "D:\旅行 照片"` | 指定目录，相对路径从当前工作目录解析 |

自动打开的 `http://127.0.0.1:8787/` 是本机控制页（回环地址下自动隐藏远端上传/批量下载按钮，保持清爽）。请将页面里显示的局域网网址发给另一台设备，保持本机页面打开。Windows 端关闭最后一个本机控制页后约 2 秒自动停止 Node 或 cscript 服务，进行中的传输也会断开；刷新和关闭远端页面不会主动停服。控制页依靠浏览器 `EventSource` 连接，未打开控制页时仍可手动停止。

若其他设备无法打开，先在电脑上核对 `ipconfig` 中实际 Wi-Fi（如 `无线局域网适配器 WLAN`）或以太网的 IPv4，检查网页分享地址是否一致（程序已自动过滤 WSL / Hyper-V 虚拟网卡地址）。确认两台设备处于允许互访的家庭/专用局域网、关闭拦截局域网网段的全局系统代理，并检查 Windows 防火墙专用网络的入站规则。Node 由 `node.exe` 监听，WSH 由 `%LOCALAPPDATA%\TransferHttp` 内当前版本的 HTTP 程序监听。程序不会自动修改防火墙。

Node 前台运行时按 `Ctrl+C` 停止。WSH 后台运行时用 `cscript //nologo dist\transfer_cscript.js --stop` 停止。仅在可信局域网中使用，共享目录可被其他设备读写和删除，建议为日常传输指定专用目录。构建会覆盖同名发布文件，保留其余文件和子目录。

WSH 使用系统 `.NET Framework 4.x` 的 `csc.exe` 首次编译内嵌 C# `TcpListener`（支持 HTTP/1.1 `Keep-Alive` 长连接复用），按源码 SHA-256 缓存在 `%LOCALAPPDATA%\TransferHttp`，通过标准输入输出连接 `cscript` 路由。配置采用 UTF-16，控制帧采用 ASCII 和 Base64，大文件上传直接由 `.NET FileStream` 流式落盘。无需 PowerShell、注册 DLL 或安装 Node。iOS 7 将 `transfer_ios7.js` 部署为守护进程 `transferd` 的 `/var/mobile/Library/Transfer/main.js`，点击桌面图标原地切换图标并直接唤起 Safari，后台崩溃或重启恢复时保持静默。

`npm test` 生成 `test_report.md`。GitHub Actions 在 Windows、Ubuntu、macOS 各自上传报告，Windows 另测真实 `cscript` 和 `.NET` 服务并上传两个单文件脚本。

---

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

项目源码按业务职责而非技术名词划分为扁平的六边形架构分层，`src/` 各 TypeScript 分层目录内不再嵌套更深层子目录（原生 Objective-C 多目标工程独立位于 `src/native/`）：

```text
windows11-ios7-transfer/
├── assets/
│   └── index.html              # 唯一前端单页应用（兼容 iOS 7 Safari ES5，构建时 Base64 内嵌至单文件 JS）
├── dist/                       # 扁平化构建产物目录（无任何一级子文件夹）
│   ├── transfer_cscript.js     # Windows WSH (cscript/wscript) 纯 ASCII ES3 单文件包
│   ├── transfer_ios7.js        # iOS 7 JavaScriptCore ES5.1 单文件包
│   ├── install-folder-share.reg    # Windows 11/10 资源管理器右键菜单安装脚本（UTF-16LE BOM）
│   ├── uninstall-folder-share.reg  # Windows 11/10 资源管理器右键菜单卸载脚本（UTF-16LE BOM）
│   ├── Transfer.ipa            # build:ios7 生成的 iOS 7 arm64 越狱可用 IPA（内附全套越狱组件与 install.sh）
│   └── com.local.transfer_1.0.0_iphoneos-arm.deb  # build:ios7 生成的 Cydia/dpkg 一键安装包
├── build.ts                    # 单文件 JS 打包器（esbuild + Babel IE6/ES3 & ES5 + acorn 语法门禁 + .reg 生成）
├── script/
│   ├── build-ios7.ts           # Windows/WSL/Linux 自举式 Theos IPA/DEB 构建入口
│   ├── package-ios.sh          # Theos 编译、libtinfo5 兼容垫片、ldid 伪签名与 IPA/DEB 打包脚本
│   └── registry.ts             # Windows 资源管理器多场景右键菜单注册表生成器
├── src/
│   ├── port/                   # 端口层：file-port.ts、http-port.ts（纯粹接口契约，零平台依赖）
│   ├── core/                   # 核心层：共享路由 (router.ts)、会话编排 (album.ts)、校验复制用例 (transfer.ts)
│   ├── shared/                 # 共享层：页面渲染 (gallery.ts)、Base64/自然排序/媒体工具 (media.ts)、网段筛选 (pairing.ts)
│   ├── adapter/                # 适配器层：按 node-*、activex-*、cocoa-* 分离文件、HTTP 与配对实现
│   ├── host/                   # 宿主入口层（严格仅 4 个文件：node.ts、ios7.ts、wsh.ts、wsh_legacy.js）
│   └── native/                 # iOS 7 Objective-C 原生五件套工程
│       ├── main.m              #   1. Transfer.app：桌面无界面图标壳（攻城/破城双态图标资源）
│       ├── tweak/Tweak.m       #   2. TransferToggle.dylib：SpringBoard 零闪屏点击拦截、原地换图标与直开 Safari
│       ├── daemon/main.m       #   3. transferd：无 UIKit 后台守护进程（Keep-Alive 流式 HTTP、ImageIO 缩略图缓存、串行 JSC、FIFO 入库）
│       ├── photos/TransferPhotos.m # 4. TransferPhotos.dylib：assetsd 独立同步相簿事务、照片 App 相簿深链与视频 App 定向播放
│       └── bulletin/TransferBulletinDataProvider.m # 5. TransferBulletin.bundle：原生「照片/视频」双 Section 持久通知与 defaultAction 跳转
└── tests/                      # 架构约束校验、Node 读写集成测试、生命周期测试与 iOS 7/WSH 双沙箱端到端测试
```

### 2. 单文件 JS 打包设计（参考 `rarnhe/faci-not-fancy`）

`build.ts` 将 TypeScript 模块与 `assets/index.html` 完整打包进单一 `.js` 文件，`dist/` 下**不生成任何子目录，且仅输出两个 `.js` 文件**：

1. **资源内嵌**：将 `assets/index.html`（所有 `<script>` 块先经 `acorn` ES5 静态语法校验）编码为 4KB 分块 Base64 数组（`transferHtmlBase64`）注入脚本头部，运行时按需解码输出，彻底消除外部静态文件依赖。
2. **`dist/transfer_cscript.js`（Windows WSH 纯 ASCII ES3）**：拼接 `src/host/wsh_legacy.js` 兼容层后，由 `esbuild` 静态链接模块，再经 Babel（`@babel/preset-env` `ie: 6` + 具名函数表达式剥离防 JScript 作用域泄漏 + 保留字属性转换 + 正则字面量转 `new RegExp(...)` + 启动期正则预探针 + 非 ASCII 转 `\uXXXX`）降级，最后通过 `acorn`（`ecmaVersion: 3, allowReserved: false`）严格 AST 校验。
3. **`dist/transfer_ios7.js`（iOS 7 JSC ES5.1）**：由 `esbuild` + TypeScript ES5 转译并通过 `acorn`（`ecmaVersion: 5`）严格 AST 校验。

### 3. iOS 7 原生五件套协同架构（控制面、执行面与系统服务解耦）

针对 **iPad Air 一代（A7 `arm64`，iOS 7.0+，已越狱）**，采用「SpringBoard 零闪屏控制面 + 无 UIKit 守护执行面 + 系统守护进程专属插件」的多进程协同设计：

```text
+-------------------------------------------------------------------------+
|                         SpringBoard (桌面与通知面)                       |
|  - Transfer.app + TransferToggle.dylib:                                 |
|      拦截图标点击（零黑屏过渡） -> 原地切换 攻城(关) / 破城(开) 双态图标   |
|      翻转 notifyd 64 位开关状态 -> 开启时直接打开 Safari 127.0.0.1:8787  |
|  - TransferBulletin.bundle (双原生 BBDataProvider):                     |
|      以系统「照片」(com.apple.mobileslideshow) 与「视频」(com.apple.videos)|
|      身份发出原生图标持久通知，绑定 defaultAction 直达对应相簿或指定影片   |
+------------------------------------+------------------------------------+
                                     | Darwin Notification (<notify.h>)
                                     | + notify_queue/*.plist 队列载荷
                                     v
+-------------------------------------------------------------------------+
|                 LaunchDaemon (/usr/local/bin/transferd)                 |
|  - 运行身份: mobile（严禁链接 UIKit，极低常驻内存）                      |
|  - 网络数据面: C/GCD 非阻塞 Socket + HTTP/1.1 Keep-Alive 复用，          |
|                大文件直接流式写入 inbox/ 零 Base64，启动自动清理残留     |
|  - 缩略图缓存: ImageIO (CGImageSourceCreateThumbnailAtIndex) 按需生成    |
|                320px JPEG 缩略图并缓存至 /var/mobile/Library/Transfer/cache|
|  - 业务控制面: 单一串行队列 com.local.transfer.queue 托管 JSContext      |
|  - 媒体入库面: MediaImportSerialQueue 严格 FIFO 异步顺序入库 + 进度查询  |
|      ├── 单张图片 / 文件夹内图片与视频 -> 照片库                          |
|      └── 单独上传的视频 (MP4/MOV) -> SSDownloadKindMovie ("feature-movie")|
|                                      以“影片/电影”归类进入“视频”App       |
+------------------------------------+------------------------------------+
                                     | /var/mobile/Media/PhotoData/TransferIPC
                                     | + com.local.transfer.{photos.*,videos.open}
                                     v
+-------------------------------------------------------------------------+
|        assetsd & MobileSlideShow & Videos (TransferPhotos.dylib)        |
|  - assetsd 进程内 CoreData 主线程事务:                                   |
|      创建/复用独立同步相簿 (kind=1550) -> 资产重分类 savedAssetType=0    |
|      从相机胶卷 (savedPhotosAlbum / kind=1000) 双向关系彻底摘除          |
|      支持 127.0.0.1 与局域网双端彻底删除独立同步相簿及其底层资产          |
|  - MobileSlideShow 进程内 Hook:                                         |
|      解析 photos-redirect://?transferAlbum=... 自动打开对应独立相簿/胶卷  |
|  - Videos 进程内 Hook (动态加载 MediaPlayer，零静态 UIKit 链接):          |
|      消费 deeplink.plist / videos://?transferVideo=... 检索影片并定向播放 |
+-------------------------------------------------------------------------+
```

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
4. 点击 **「通过局域网共享此文件夹 (Win11 / iOS 7)」** 后，后台自动隐式启动局域网 HTTP 读写服务（默认端口 `8787`），并在本机默认浏览器打开 `http://127.0.0.1:8787/` 控制页，将页面显示的局域网网址输入同一 Wi-Fi 下的 iPad Safari 即可双向传输文件。

---

### 3. iOS 7（iPad Air 一代，已越狱）安装与使用说明

编译执行 `npm run build:ios7` 后，`dist/` 下会生成 `com.local.transfer_1.0.0_iphoneos-arm.deb` 与 `Transfer.ipa`。

#### 推荐方式：通过 `.deb` 一键完整安装（同时部署桌面开关、守护进程与系统插件）

将 `dist/com.local.transfer_1.0.0_iphoneos-arm.deb` 通过 SCP / Filza 传至已越狱 iPad，在 SSH 终端以 `root` 执行：

```sh
dpkg -i /var/mobile/com.local.transfer_1.0.0_iphoneos-arm.deb
```

安装脚本（`postinst`）会自动完成：
- 自动卸载并清理旧版 `com.local.jscdaemon.plist` 与 `/usr/local/bin/jsc_daemon`，确保升级覆盖无端口冲突；
- 部署桌面开关 `/Applications/Transfer.app` 并执行 `uicache` 刷新桌面图标；
- 部署守护进程 `/usr/local/bin/transferd` 与 `/Library/LaunchDaemons/com.local.transferd.plist`（以 `mobile` 用户运行），并向系统 `TCC.db` 预授权 `kTCCServicePhotos` 相册访问权限；
- 部署 MobileSubstrate 插件 `TransferToggle.dylib`（桌面零闪屏切换）、`TransferPhotos.dylib`（独立同步相簿事务与深链跳转）及 `TransferBulletin.bundle`（通知中心持久通知）；
- 初始化运行目录 `/var/mobile/Library/Transfer/`（含 `inbox/`、`video_queue/`、`cache/`）并部署 `/var/mobile/Library/Transfer/main.js`，加载 `transferd` 并平滑重启 `assetsd` / `SpringBoard` 使插件生效。

> 若使用 `dist/Transfer.ipa` 解压/安装，`Payload/Transfer.app/daemon/` 内同样完整附带了 `transferd`、各插件组件、`main.js` 与一键部署脚本 `install.sh`（在越狱终端以 `root` 运行 `sh install.sh` 即可完成同等部署）。

#### 日常使用与热更新

- **开启共享**：点击 iPad 桌面上的 **Transfer** 图标（关闭态为 iOS 7 照片风格城池下的黑色剪影小人攻城锤图标） -> 无黑屏闪屏，桌面图标原地切换为开启态（城门已破、城内起火，剪影小人手举彩色照片与视频进进出出） -> 后台启动局域网读写服务并直接唤起 Safari 打开 `http://127.0.0.1:8787/` 查看本机局域网地址与相簿管理页。
- **关闭共享**：再次点击桌面 **Transfer** 图标 -> 图标切回关闭态，后台彻底销毁 `JSContext`、关闭监听端口并释放锁屏电源断言。
- **脚本热更新**：后续修改前端 `assets/index.html` 或 TypeScript 业务逻辑后，只需运行 `npm run build`，将生成的 `dist/transfer_ios7.js` 覆盖到 iPad 的 `/var/mobile/Library/Transfer/main.js`，在桌面关开一次图标即刻生效，无需重装 IPA/DEB。

---

### 4. 网页端免密读写与媒体交互说明

- **本机控制页 vs 局域网访客视图自动分流**：
  - 本机通过 `127.0.0.1` 打开时自动识别为控制页，隐藏「顺序下载全部」「上传照片 / 视频」「上传文件夹」按钮，保留浏览、预览与删除（含删除 iOS 7 独立同步相簿）能力。
  - 另一台设备通过局域网 IP（如 `192.168.1.xx:8787`）接入时展示完整读写按钮；当宿主为 Windows 且客户端为 iPad 时，「上传文件夹」按钮自动切换为 **「上传相簿」**，支持直接读取并推送 iPad 相簿。
- **全量极速网格与全屏灯箱阅读体验**：
  - **一次全量展示 + 原生缩略图加速**：取消分页条数限制，文件夹内所有照片与文件通过 `DocumentFragment` 一次性流畅渲染；iOS 7 端由 `transferd` 通过 `ImageIO` 按需生成并缓存 `320px` JPEG 缩略图，搭配 HTTP/1.1 `Keep-Alive` 长连接复用，百图网格首屏秒开。
  - **自然排序与统一画幅外框**：图片按文件名自然顺序排列；网格外框结合首张图片的横竖画幅与当前客户端屏幕旋向/长宽比自适应统一比例，`object-fit: cover` 铺满无留白。
  - **本地断点续看**：基于 `localStorage` 自动记录最后浏览的图片名称，下次进入目录时顶部弹出「继续浏览」快捷横幅并在对应缩略图打标，一键定位续看。
  - **沉浸式线框灯箱与居中胶片条**：打开图片默认页面内全屏；点击图片正中呼出/收起浮动上下栏（上栏左侧 `<` 返回、居中 `当前/总数` 计数、右上角统一无边框黑白线框风格的 **信息 / 下载 / 直接删除** 图标；下栏为全宽缩略图胶片条，当前页始终居中且加宽突出）；点击画面左/右侧直接翻到上一张/下一张。
- **高速分流上传与 iOS 7 媒体库精准落位**：
  - **上传照片 / 视频**：单张图片写入 iOS 7「照片」App，完成后由系统 **「照片」App（`com.apple.mobileslideshow`）** 发出原生图标持久通知，点击直达相机胶卷；单独上传的视频（`MP4` / `MOV`）以 `SSDownloadKindMovie`（`feature-movie`，“影片/电影”）写入 iOS 7「视频」App（不会被「音乐」App 误识别为音乐视频），完成后由系统 **「视频」App（`com.apple.videos`）** 发出原生图标持久通知，点击自动拉起「视频」App 并直接播放对应影片。
  - **上传文件夹与实时入库进度**：发往 Windows 时原样还原目录树；发往 iOS 7 时网络极速传完后前端自动轮询 `/api/import-status`，实时显示 **「正在写入照片库 X/N」**，在「照片」App 自动创建同名**独立同步相簿**（内部包含的图片与视频一并归入该相簿，**不混入“相机胶卷”**），全部入库完成后由系统 **「照片」App** 发出可留存通知中心的「`xxx相簿已上传`」原生通知，点击通知直接打开「照片」App 对应独立相簿。

---

## 四、当前代码工程亮点深度剖析

### 1. 架构设计：跨越 20 年运行时代差的六边形同源架构

- **纯粹的端口-适配器隔离（Hexagonal Architecture）**：
  - `src/port/` 仅定义最小化的 `FilePort` 与 `HttpPort` 契约，不夹带任何 Node、DOM、ActiveX 或 Objective-C 类型。
  - `src/core/`（HTTP 路由、分块上传重组、路径穿越防护、并发同名防覆盖）与 `src/shared/`（自然排序、IPv4 物理网卡优选、HTML 模板渲染）100% 平台无关。同一套核心代码同时在 **Node.js v26（现代 V8）**、**iOS 7 JavaScriptCore（2013 年 WebKit ES5.1）** 与 **Windows WSH JScript 5.8（2001 年 IE6 期 ES3 引擎）** 上零分叉运行。
- **“数据面下沉原生、控制面保留 JS”的双层性能架构**：
  - 早期在受限引擎（WSH ES3 / iOS 7 JSC）中用 JS 处理二进制 HTTP 请求体极易因 Base64 膨胀与 GC 抖动卡死在 2MB 左右。
  - 当前架构将**重 I/O 数据面彻底下沉到原生层**：Windows WSH 侧由内嵌 C# `.NET TcpListener` 的 `FileStream`（256KB 缓冲区 + `TCP_NODELAY` + HTTP/1.1 `Keep-Alive`）直接落盘；iOS 7 侧由 `transferd` 的 C 层非阻塞 Socket（同样支持 `Keep-Alive` 与 `ImageIO` 320px 缩略图磁盘缓存）直接流式写入临时文件，仅向 `JSContext` 传递轻量的 `bodyFilePath` 与 JSON 元数据。这让 JS 层只承担它最擅长的路由编排，而网络吞吐直接逼近局域网物理上限。
- **前端并发与后端串行的精准匹配**：
  - 对 Windows 宿主（磁盘随机写无全局锁），前端启用多连接并发池（桌面 6 路 / iOS 浏览器 3 路）+ 16MB 大分块阈值 + 零 `FileReader` 内存拷贝（`Blob.slice` 直传 `XHR`），并移除了服务端每次上传后的全盘重扫。
  - 对 iOS 7 宿主（`Photos.sqlite` 要求严格写入顺序），采用「前端单连接连续推送 + 守护进程立即落盘返回 HTTP 200 + 后台 `MediaImportSerialQueue` 严格 FIFO 异步入库 + `/api/import-status` 实时进度闭环」的流水线，既实现了百倍级的上传提速，又 100% 保证了相册内照片顺序与元数据零错乱。

### 2. 文件层级与工程约束设计：“架构即测试”防止腐化

- **扁平化、按业务职责组织的目录树**：
  - 严格限制 `src/` 下各 TS 分层（`port`、`core`、`shared`、`adapter`、`host`）为**单层扁平结构**，禁止再建深层嵌套子目录，一眼即可看清全部模块边界。
  - 禁止使用笼统的技术名词（如 `http.ts`、`fs.ts`、`utils.ts`）命名文件；`adapter/` 下采用 `<宿主前缀>-<职责>.ts`（如 `cocoa-fs.ts`、`activex-http.ts`），`host/` 下严格只允许 `node.ts`、`ios7.ts`、`wsh.ts`、`wsh_legacy.js` 四个组合根（Composition Root）。
  - 构建产物 `dist/` 完全扁平化，零外部静态资源目录依赖，拷贝单文件即可分发运行。
- **自动化架构门禁（`tests/architecture.ts`）**：
  - 架构规范不只写在文档里，而是固化在每次 `npm test` 必跑的断言中：自动检查目录层级深度、文件名黑名单、`host/` 文件白名单、`assets/index.html` 唯一性、`dist/` 产物纯度、`.reg` 的 `UTF-16LE BOM` 字节头，以及用 `acorn` 对构建产物执行严格的 ES3 / ES5 AST 静态扫描，任何越界代码在编译测试阶段就会被立即拦截。

### 3. 守护进程与越狱原生体系设计：遵循系统边界的精密协同

- **极致的控制面与执行面分离**：
  - 桌面图标点击由轻量 SpringBoard 插件 `TransferToggle.dylib` 在桌面进程原地消化：直接翻转 `<notify.h>` 64 位寄存器、热换双态城池图标纹理并按需唤起 Safari，全程不启动笨重的 UI 进程，消除黑屏与过场闪烁，关闭状态下业务内存占用严格归零。
  - 后台守护进程 `transferd` **严禁链接 `UIKit`**（连缩略图生成都采用纯 `ImageIO` + `CoreGraphics`），并以 `mobile` 普通用户而非 `root` 运行（彻底避免生成 `root` 属主文件锁死用户目录或相册数据库）；启动自动清理 `inbox/` 崩溃残留、`daemon.log` / `photos.log` 统一 2MB 滚动轮转，所有 Socket 事件、GCD 定时器、Darwin 通知回调与 `JSContext` 执行全部收敛到同一个串行队列 `com.local.transfer.queue`，从根源上杜绝了 `JavaScriptCore` 非线程安全导致的随机崩溃。
- **顺应 iOS 7 系统守护进程所有权边界，而非暴力直写 SQLite**：
  - iOS 7 的 `Photos.sqlite` 由 `assetsd` 独占托管，外部进程直接用 SQLite 改表极易引发 WAL 锁冲突、缓存不一致或触发系统重建数据库。
  - 本项目将相簿事务精准注入到拥有数据库所有权的 `assetsd` 进程内部（`TransferPhotos.dylib`），在 `PLPhotoLibrary` 的主线程事务中创建 `kind = 1550` 同步相簿、将资产设为 `savedAssetType = 0` 并从真实相机胶卷（`savedPhotosAlbum` / `kind = 1000`）双向关系中干净摘除；同理，视频导入通过 `StoreServices` 的 `SSDownloadManager` + `SSDownloadKindMovie`（`feature-movie`）走系统正规入库管道，通知则通过注入 SpringBoard 的 `BBDataProvider`（`TransferBulletin.bundle`）走正规 BulletinBoard 管道。这种“让正确的系统进程做正确的事”的设计极大提升了越狱环境下的稳定性。

---

## 五、后续开发越狱 iOS 7（Objective-C + JS）项目的可沿用范式与资产

如果你后续继续在越狱 iOS 7（或 iOS 6 ~ iOS 9 经典越狱体系）上开发 **Objective-C 原生底座 + JavaScript 业务逻辑** 架构的应用，本仓库中有 6 套成熟模块与工程范式可以直接复用：

### 1. 「零闪屏桌面开关 + 无 UIKit LaunchDaemon + 热更新 `main.js`」标准脚手架
- **可直接复用的文件**：`src/native/com.local.transferd.plist`、`src/native/tweak/Tweak.m`、`src/native/daemon/main.m` 中的生命周期控制器、Keep-Alive 非阻塞 HTTP 引擎与 `IOKit` 电源断言模块。
- **复用价值**：几乎所有后台工具类越狱应用（本地 Web 服务、自动化定时脚本、局域网同步器、剪贴板/截图监听器）都不需要复杂的原生 UI。沿用这套底座后，原生层只需编译一次，日常 95% 的业务迭代只需通过 SCP 覆盖 `/var/mobile/Library/<AppName>/main.js` 并在桌面点两下图标即可完成秒级热更新，且不会污染 SpringBoard 内存。

### 2. 跨沙盒零依赖 IPC 组合拳：`notify.h` 状态信号 + 沙盒白名单目录原子文件
- **可直接复用的模式**：`src/native/daemon/main.m` 与 `src/native/photos/TransferPhotos.m` 之间的 `TransferIPC` 通信机制。
- **避坑经验与复用价值**：在 iOS 7 上，诸如 `assetsd` 等系统守护进程虽然存在，但仍受 Seatbelt 沙盒配置约束（无法读写 `/tmp` 或 `/var/mobile/Library/Transfer`），而私有 XPC / Mach Port 在越狱注入场景下又容易受 Entitlements 拦截。采用 **`<notify.h>`（Darwin 通知广播 + 64 位内存状态位）传递唤醒信号**，配合 **目标进程沙盒天然可读写的目录（如 `/var/mobile/Media/PhotoData/...`）下的 `NSDictionary writeToFile:atomically:YES` 原子 plist 请求/响应文件**，零第三方库依赖、无并发半写损坏，还能直接通过查看目录文件排障。

### 3. Objective-C 与 `JavaScriptCore` 桥接的黄金铁律
- **单串行队列铁律**：`JSContext` 与 `JSValue` 绝不能跨线程并发访问。务必像 `transferd` 一样创建全局唯一的 `dispatch_queue_create("com.yourapp.<biz>.queue", DISPATCH_QUEUE_SERIAL)`，将 `notify_register_dispatch`、`dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER/READ/WRITE)` 全部绑定到该串行队列。
- **二进制流旁路铁律**：切忌将大于数百 KB 的文件编码为 Base64 字符串传入或传出 `JSContext`。应在 Objective-C 层完成 Socket 收发、文件落盘与 `ImageIO` 缩略图缩放，只把文件路径（`bodyFilePath` / `filePath`）和轻量状态码交给 JS 路由层决策。

### 4. 守护进程权限与无界面二进制的 TCC 预授权模板
- **可直接复用的文件**：`src/native/daemon/Makefile`（`transferd_FRAMEWORKS` 与 `entitlements.plist`）、`src/native/daemon/main.m`（`__TEXT,__info_plist` 内嵌段）以及 `script/package-ios.sh` 中的 `postinst` SQLite 注入片段。
- **避坑经验**：命令行守护进程（`iphone/tool`）默认没有 `.app/Info.plist`，调用相册、定位或通讯录框架时会直接因缺少 Bundle ID 崩溃或卡死在无法弹出的权限弹窗上。在编译期将 `Info.plist` 嵌入 `__TEXT,__info_plist` 段，并在 `.deb` 的 `postinst` 安装脚本里向 `/var/mobile/Library/TCC/TCC.db` 执行 `INSERT OR REPLACE INTO access` 预写授权，是后台守护进程静默获取系统框架权限的最稳妥方案。

### 5. 零私有头文件的防御式运行时反射与 `dlsym` 常量解析
- **可直接复用的写法**：`src/native/photos/TransferPhotos.m`、`src/native/bulletin/TransferBulletinDataProvider.m` 与 `SaveVideoToVideosApp`。
- **复用价值**：调用 `PhotoLibraryServices`、`StoreServices`、`BulletinBoard` 等私有框架时，无需搜集脆弱的逆向 `.h` 头文件：
  - 用 `dlopen` 按需加载私有框架，用 `dlsym` 读取 Apple 内部真实的字符串常量符号（例如视频分类常量 `SSDownloadKindMovie` 实际值为 `@"feature-movie"` 而非直觉猜测的 `@"movie"`）；
  - 用 `NSClassFromString` + `NSSelectorFromString` + `respondsToSelector:` 探测方法，在 ARC 下通过 `methodForSelector:` 转显式 C 函数指针调用，既无编译警告，又能在不同小版本系统 API 微调时优雅降级而不崩溃。

### 6. 跨平台自举式 Theos 构建链与 Node `vm` 原生仿真测试
- **可直接复用的文件**：`script/build-ios7.ts`、`script/package-ios.sh`、`build.ts`、`tests/hosts.ts`。
- **复用价值**：
  - `build-ios7.ts` + `package-ios.sh` 已经踩平了在现代 Windows 11 + WSL2（Ubuntu 22.04/24.04）上交叉编译 iOS 7 `arm64` 的所有历史深坑：包括 `iPhoneOS11.4.sdk` + `-miphoneos-version-min=7.0` 组合、自动现场编译 `libtinfo.so.5` 符号版本垫片兼容旧版预编译 `clang`、清理 WSL 无效 localhost 代理、LF 内存管道防 CRLF 报错，以及编译后清理 `.dSYM` 防止 `ldid` Mach-O 类型断言崩溃。
  - `build.ts` 的 `acorn` ES5 AST 编译门禁 + `tests/hosts.ts` 用 Node `vm` 模拟 `__ios7*` 原生桥接函数的做法，让你在没有真机连接的情况下，也能在本地 2 秒内跑完 90% 的 JS 业务逻辑回归测试。

### 7. 复用模板开发新越狱 iOS 7 应用时的业务命名替换清单（防冲突必改项）

> 当你基于本仓库框架开发**第二个独立越狱 iOS 7 应用**（假设新业务代号为 `myapp` / `MyApp`）时，请务必按以下清单统一替换所有业务相关命名，避免与本传输工具在真机上发生进程覆盖、通知误触发、目录混写或端口争抢：

| 类别 | 本仓库当前业务命名 | 新应用建议命名（示例） | 涉及的主要文件 |
| --- | --- | --- | --- |
| 守护进程二进制 | `/usr/local/bin/transferd` | `/usr/local/bin/myappd` | `src/native/daemon/Makefile`、`src/native/com.local.transferd.plist`、`src/native/main.m`、`src/native/tweak/Tweak.m`、`script/package-ios.sh` |
| LaunchDaemon 标识与配置 | `com.local.transferd` / `com.local.transferd.plist` | `com.local.myappd` / `com.local.myappd.plist` | `src/native/com.local.transferd.plist`、`src/native/daemon/main.m`（`__info_plist`）、`script/package-ios.sh` |
| 桌面开关 App 与包名 | `/Applications/Transfer.app` / `com.local.transfer` | `/Applications/MyApp.app` / `com.local.myapp` | `src/native/Makefile`、`src/native/Resources/Info.plist`、`src/native/tweak/Tweak.m`、`script/package-ios.sh`（`DEBIAN/control`） |
| 数据与脚本目录 | `/var/mobile/Library/Transfer/`（含 `main.js`、`cache/`、`inbox/`、`notify_queue/`、`daemon.log`） | `/var/mobile/Library/MyApp/` | `src/native/daemon/main.m`、`src/native/main.m`、`src/native/tweak/Tweak.m`、`src/native/bulletin/TransferBulletinDataProvider.m`、`src/adapter/cocoa-fs.ts`、`script/package-ios.sh` |
| Darwin 通知与状态通道 | `com.local.transfer.{toggle,start,stop,state,tweak,notify,bbplugin,photos.*,videos.open}` | `com.local.myapp.{toggle,start,stop,state,...}` | `src/native/daemon/main.m`、`src/native/main.m`、`src/native/tweak/Tweak.m`、`src/native/bulletin/TransferBulletinDataProvider.m`、`src/native/photos/TransferPhotos.m` |
| GCD 队列、电源断言与错误域 | `com.local.transfer.{queue,media.import.fifo,push}` / `com.local.transferd.{keepalive,media}` | `com.local.myapp.queue` / `com.local.myappd.*` | `src/native/daemon/main.m` |
| TCC 隐私授权 Client ID | `com.local.transferd` | `com.local.myappd` | `src/native/daemon/main.m`（`CFBundleIdentifier`）、`script/package-ios.sh`（`TCC.db` 预授权 SQL） |
| 系统插件文件名与 Section ID | `TransferToggle.dylib`、`TransferPhotos.dylib`、`TransferBulletin.bundle`（复用系统 `com.apple.mobileslideshow` / `com.apple.videos`） | `MyAppToggle.dylib`、`MyAppBulletin.bundle`（独立 `com.local.myapp.bulletin` 或对应系统 App） | `src/native/tweak/`、`src/native/photos/`、`src/native/bulletin/`、`script/package-ios.sh` |
| 跨沙盒 IPC 目录与日志 | `/var/mobile/Media/PhotoData/TransferIPC`（`photos.log`） | `/var/mobile/Media/<目标沙盒目录>/MyAppIPC` | `src/native/daemon/main.m`、`src/native/photos/TransferPhotos.m`、`script/package-ios.sh` |
| 监听端口与环境变量 | `8787` / `TRANSFER_DATA_DIR` | 独立端口（如 `8788`）/ `MYAPP_DATA_DIR` | `src/native/daemon/main.m`、`src/native/main.m`、`src/native/tweak/Tweak.m`、`src/host/ios7.ts` |

---

## 六、现有仓库可继续演进与改进的方向

> 注：前期规划中的 **iOS 7 原生 `ImageIO` 320px 缩略图缓存**、**`transferd` 与 WSH `.NET` 双端 HTTP/1.1 `Keep-Alive` 复用**、**前端 `/api/import-status` 实时入库进度闭环 + 启动 `inbox/` 清理 + 2MB 日志轮转**、**`node-http.ts` 客户端断连日志降噪**、**文件夹全量图片一次展示** 以及 **`transferd` 业务命名空间重构** 均已在本版本落地完成。

若未来继续迭代扩展，可优先从以下 2 个方向演进：

1. **超大单文件的源码期模块化拆分（保持单文件产物不变）**
   - **现状**：随着原生能力与 UI 交互不断丰富，`src/native/daemon/main.m`（约 4300 行，涵盖 Keep-Alive HTTP 引擎、ImageIO 缩略图缓存、照片/视频入库、相簿 HTTP 推送客户端、JSC 桥接）与 `assets/index.html`（约 3750 行，内聚全部 CSS 与前端 ES5 状态机）单文件体量较大。
   - **改进建议**：
     - 将 `src/native/daemon/` 按职责拆分为 `HttpServer.m`、`ThumbnailCache.m`、`MediaImporter.m`、`AlbumPusher.m`、`JsBridge.m` 与 `main.m`，在 `daemon/Makefile` 的 `transferd_FILES` 中统一编译链接；
     - 将 `assets/` 下的样式与前端脚本按组件拆分为多个开发期源码文件，由 `build.ts` 在打包阶段自动内联拼装并做 ES5 校验，既保留「零外部依赖单文件产物」的优势，又大幅降低后续维护的心智负担。

2. **Windows 开启系统代理 / VPN 时的局域网直连自检与一键绕行**
   - **现状**：当 Windows 开启全局系统代理或部分 TUN 规则时，本机或局域网请求 `192.168.x.x:8787` 可能被代理软件劫持并返回 `HTTP 403/502`，需要手动关闭系统代理。
   - **改进建议**：在 Windows 启动逻辑中读取注册表 `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings` 的 `ProxyEnable` 与 `ProxyOverride`；若检测到系统代理开启且未排除当前局域网网段，在本机控制页顶部给出醒目提示，并提供可选的辅助脚本一键将私有局域网网段（`192.168.*;10.*;172.16.*;127.0.0.1;<local>`）追加进系统代理绕行列表。


