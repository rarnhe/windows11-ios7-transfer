# windows11-ios7-transfer

Hexagonal multi-host LAN folder & photo transfer toolkit supporting **Windows 11** (`Node.js` & zero-Node `wscript.exe` / `cscript.exe` ES3 right-click folder share) and **jailbroken iOS 7 (`arm64`, iPad Air 1)** (`Transfer.app` SpringBoard toggle + `jsc_daemon` JavaScriptCore ES5 execution daemon).

## Build & Verification

```bash
npm ci
npm test           # tsc --noEmit + node script/build.ts + node tests/ci.ts
npm run build:ios7 # Theos arm64 iOS 7 build -> dist/Transfer.ipa + dist/ios7-daemon/ + .deb
```

## Build Deliverables (`dist/`)

- `dist/transfer_ios7.js`: Self-contained ES5.1 bundle for iOS 7 `JavaScriptCore` (`/var/mobile/JSCTools/main.js`).
- `dist/transfer_cscript.js`: Self-contained pure-ASCII ES3 bundle for Windows `wscript.exe` / `cscript.exe` (`//E:JScript`).
- `dist/reg/install-folder-share.reg` & `dist/reg/uninstall-folder-share.reg`: Windows Explorer folder context-menu registration invoking `wscript //nologo //E:JScript "<project>\dist\transfer_cscript.js" "%1"`.
- `dist/Transfer.ipa`: Ad-hoc `ldid`-signed iOS 7 `arm64` control-plane app (`Payload/Transfer.app`).
- `dist/ios7-daemon/`: Complete jailbroken iOS 7 deployment bundle (`jsc_daemon`, `com.local.jscdaemon.plist`, `Transfer.app`, `main.js`, `install.sh`, and Cydia `.deb`).
