#!/usr/bin/env bash
set -euo pipefail

project=$1
cache_dir="$project/.theos-cache"
export THEOS="${THEOS:-$HOME/theos}"
mkdir -p "$HOME/.local/bin" "$HOME/.local/lib"

# In WSL2 NAT mode, inherited 127.0.0.1 / localhost proxy variables point to WSL itself rather than Windows
if grep -qiE "microsoft|wsl" /proc/sys/kernel/osrelease 2>/dev/null; then
  for pvar in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; do
    pval="${!pvar:-}"
    if [[ "$pval" == *"127.0.0.1"* ]] || [[ "$pval" == *"localhost"* ]]; then
      unset "$pvar" || true
    fi
  done
fi

# Ubuntu 22.04 / 24.04 WSL2 compatibility shim: prebuilt libLLVM-10.so requires libtinfo.so.5 (NCURSES_TINFO_5.0.19991023)
if ! ldconfig -p 2>/dev/null | grep -q "libtinfo\.so\.5" && [ ! -s "$HOME/.local/lib/libtinfo.so.5" ]; then
  tinfo_tmp=$(mktemp -d)
  cat > "$tinfo_tmp/tinfo5.c" << 'CEOF'
int setupterm(const char *term, int filedes, int *errret) { (void)term; (void)filedes; if (errret) *errret = 1; return 0; }
int tigetnum(const char *capname) { (void)capname; return 8; }
void *set_curterm(void *nterm) { return nterm; }
int del_curterm(void *oterm) { (void)oterm; return 0; }
CEOF
  cat > "$tinfo_tmp/tinfo5.map" << 'MEOF'
NCURSES_TINFO_5.0.19991023 {
  global:
    setupterm;
    tigetnum;
    set_curterm;
    del_curterm;
  local:
    *;
};
MEOF
  sys_cc=""
  for cand in /usr/bin/gcc /usr/bin/cc /usr/bin/clang; do
    if [ -x "$cand" ]; then sys_cc="$cand"; break; fi
  done
  if [ -n "$sys_cc" ]; then
    PATH="/usr/bin:/bin" "$sys_cc" -B/usr/bin -shared -fPIC -O2 "$tinfo_tmp/tinfo5.c" \
      -Wl,--version-script="$tinfo_tmp/tinfo5.map" \
      -Wl,-soname,libtinfo.so.5 \
      -o "$HOME/.local/lib/libtinfo.so.5"
  fi
  rm -rf "$tinfo_tmp"
fi
export LD_LIBRARY_PATH="$HOME/.local/lib:${LD_LIBRARY_PATH:-}"
export PATH="$HOME/.local/bin:$THEOS/toolchain/linux/iphone/bin:$PATH"

extract_strip_top() {
  local archive=$1
  local dest=$2
  mkdir -p "$dest"
  tar -xzf "$archive" -C "$dest" --strip-components=1
}

# 1. Auto-bootstrap Theos core & vendor submodules from host cache if missing
if [ ! -f "$THEOS/makefiles/common.mk" ] || [ ! -d "$THEOS/vendor/include" ] || [ ! -d "$THEOS/vendor/lib" ]; then
  echo "[theos] Installing Theos into $THEOS..."
  mkdir -p "$THEOS"
  extract_strip_top "$cache_dir/theos-master.tar.gz" "$THEOS"
  extract_strip_top "$cache_dir/theos-headers.tar.gz" "$THEOS/vendor/include"
  extract_strip_top "$cache_dir/theos-lib.tar.gz" "$THEOS/vendor/lib"
  extract_strip_top "$cache_dir/theos-logos.tar.gz" "$THEOS/vendor/logos"
  extract_strip_top "$cache_dir/theos-nic.tar.gz" "$THEOS/vendor/nic"
  extract_strip_top "$cache_dir/theos-dm.pl.tar.gz" "$THEOS/vendor/dm.pl"
fi
mkdir -p "$THEOS/vendor/include/.git" "$THEOS/vendor/lib/.git"

# 2. Auto-bootstrap iPhoneOS11.4.sdk (clean arm64 device TBDs + supports deployment target iOS 7.0)
if [ ! -d "$THEOS/sdks/iPhoneOS11.4.sdk/System/Library/Frameworks/JavaScriptCore.framework" ]; then
  echo "[theos] Installing iPhoneOS11.4.sdk..."
  mkdir -p "$THEOS/sdks"
  tar -xJf "$cache_dir/iPhoneOS11.4.sdk.tar.xz" -C "$THEOS/sdks"
fi

# 3. Auto-bootstrap Linux iOS arm64 Clang/ld64 toolchain
if [ "$(uname -s)" = "Linux" ]; then
  if [ ! -x "$THEOS/toolchain/linux/iphone/bin/arm64-apple-darwin14-ld" ] && [ ! -x "$THEOS/toolchain/linux/iphone/bin/ld" ]; then
    echo "[theos] Installing Linux iOS arm64 Clang toolchain..."
    mkdir -p "$THEOS/toolchain"
    tar --lzma -xf "$cache_dir/linux-ios-arm64e-clang-toolchain.tar.lzma" -C "$THEOS/toolchain"
    if [ -d "$THEOS/toolchain/ios-arm64e-clang-toolchain" ] && [ ! -d "$THEOS/toolchain/linux/iphone" ]; then
      mkdir -p "$THEOS/toolchain/linux"
      mv "$THEOS/toolchain/ios-arm64e-clang-toolchain" "$THEOS/toolchain/linux/iphone"
    fi
  fi
fi

# 4. Auto-bootstrap ldid ad-hoc Mach-O code signer
if ! command -v ldid >/dev/null 2>&1; then
  arch=$(uname -m)
  ldid_src="$cache_dir/ldid_linux_x86_64"
  if [ "$arch" = "aarch64" ] || [ "$arch" = "arm64" ]; then
    ldid_src="$cache_dir/ldid_linux_aarch64"
  fi
  echo "[theos] Installing ldid into $HOME/.local/bin/ldid..."
  cp "$ldid_src" "$HOME/.local/bin/ldid"
  chmod 0755 "$HOME/.local/bin/ldid"
fi

if [ ! -d "$project/src/native" ]; then
  echo "Error: missing native source directory at $project/src/native" >&2
  exit 1
fi

if [ ! -f "$project/dist/transfer_ios7.js" ]; then
  echo "Error: missing $project/dist/transfer_ios7.js (run build.ts first)" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

cp -R "$project/src/native/." "$work/"
cd "$work"

# Strip any CRLF line endings from Windows git checkouts so GNU Make & plists never fail
find "$work" -type f \( -name "Makefile" -o -name "*.mk" -o -name "*.m" -o -name "*.h" -o -name "*.plist" -o -name "*.sh" \) -exec sed -i 's/\r$//' {} +

mkdir -p includes
ln -sfn "$THEOS/sdks/iPhoneOS11.4.sdk/System/Library/Frameworks/JavaScriptCore.framework/Headers" includes/JavaScriptCore

make FINALPACKAGE=1 all

app=".theos/obj/Transfer.app"
if [ ! -f "$app/Transfer" ]; then
  app=$(find .theos/obj -maxdepth 3 -type d -name "Transfer.app" ! -path "*.dSYM*" | sort | sed -n '1p')
fi

daemon_bin=".theos/obj/transferd"
if [ ! -f "$daemon_bin" ]; then
  daemon_bin=$(find .theos/obj -maxdepth 3 -type f -name "transferd" ! -path "*.dSYM*" | sort | sed -n '1p')
fi

tweak_bin=".theos/obj/TransferToggle.dylib"
if [ ! -f "$tweak_bin" ]; then
  tweak_bin=$(find .theos/obj -maxdepth 3 -type f -name "TransferToggle.dylib" ! -path "*.dSYM*" | sort | sed -n '1p')
fi

bulletin_bundle=".theos/obj/TransferBulletin.bundle"
if [ ! -f "$bulletin_bundle/TransferBulletin" ]; then
  bulletin_bundle=$(find .theos/obj -maxdepth 3 -type d -name "TransferBulletin.bundle" ! -path "*.dSYM*" | sort | sed -n '1p')
fi

photos_bin=".theos/obj/TransferPhotos.dylib"
if [ ! -f "$photos_bin" ]; then
  photos_bin=$(find .theos/obj -maxdepth 3 -type f -name "TransferPhotos.dylib" ! -path "*.dSYM*" | sort | sed -n '1p')
fi

if [ -z "$app" ] || [ ! -f "$app/Transfer" ]; then
  echo "Error: compiled Transfer.app/Transfer binary not found" >&2
  exit 1
fi

if [ -z "$daemon_bin" ] || [ ! -f "$daemon_bin" ]; then
  echo "Error: compiled transferd binary not found" >&2
  exit 1
fi

if [ -z "$tweak_bin" ] || [ ! -f "$tweak_bin" ]; then
  echo "Error: compiled TransferToggle.dylib binary not found" >&2
  exit 1
fi

if [ -z "$bulletin_bundle" ] || [ ! -f "$bulletin_bundle/TransferBulletin" ]; then
  echo "Error: compiled TransferBulletin.bundle/TransferBulletin binary not found" >&2
  exit 1
fi

if [ -z "$photos_bin" ] || [ ! -f "$photos_bin" ]; then
  echo "Error: compiled TransferPhotos.dylib binary not found" >&2
  exit 1
fi

# Stage daemon + tweak + assetsd photos helper + BulletinBoard plugin deployment bundle inside $work (never create subdirectories inside $project/dist!)
daemon_stage="$work/daemon-stage"
mkdir -p "$daemon_stage"

cp "$daemon_bin" "$daemon_stage/transferd"
chmod 0755 "$daemon_stage/transferd"
if [ -f "$work/daemon/entitlements.plist" ]; then
  ldid -S"$work/daemon/entitlements.plist" "$daemon_stage/transferd"
else
  ldid -S "$daemon_stage/transferd"
fi

cp "$tweak_bin" "$daemon_stage/TransferToggle.dylib"
chmod 0755 "$daemon_stage/TransferToggle.dylib"
ldid -S "$daemon_stage/TransferToggle.dylib"

cp "$work/tweak/TransferToggle.plist" "$daemon_stage/TransferToggle.plist"
chmod 0644 "$daemon_stage/TransferToggle.plist"

cp "$photos_bin" "$daemon_stage/TransferPhotos.dylib"
chmod 0755 "$daemon_stage/TransferPhotos.dylib"
ldid -S "$daemon_stage/TransferPhotos.dylib"

cp "$work/photos/TransferPhotos.plist" "$daemon_stage/TransferPhotos.plist"
chmod 0644 "$daemon_stage/TransferPhotos.plist"

cp -R "$bulletin_bundle" "$daemon_stage/TransferBulletin.bundle"
rm -rf "$daemon_stage/TransferBulletin.bundle"/*.dSYM
if [ -f "$work/bulletin/Resources/Info.plist" ] && [ ! -f "$daemon_stage/TransferBulletin.bundle/Info.plist" ]; then
  cp "$work/bulletin/Resources/Info.plist" "$daemon_stage/TransferBulletin.bundle/Info.plist"
fi
chmod 0755 "$daemon_stage/TransferBulletin.bundle" "$daemon_stage/TransferBulletin.bundle/TransferBulletin"
chmod 0644 "$daemon_stage/TransferBulletin.bundle/Info.plist"
ldid -S "$daemon_stage/TransferBulletin.bundle/TransferBulletin"

cp "$work/com.local.transferd.plist" "$daemon_stage/com.local.transferd.plist"
chmod 0644 "$daemon_stage/com.local.transferd.plist"

cp "$project/dist/transfer_ios7.js" "$daemon_stage/main.js"
chmod 0644 "$daemon_stage/main.js"

cat > "$daemon_stage/install.sh" << 'EOF'
#!/bin/sh
set -eu

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
APP_SRC="$DIR/../Transfer.app"
if [ -d "$DIR/Transfer.app" ]; then
  APP_SRC="$DIR/Transfer.app"
elif [ -f "$DIR/../Transfer" ]; then
  APP_SRC=$(CDPATH= cd -- "$DIR/.." && pwd)
fi

echo "[0/7] Cleaning up legacy jsc_daemon if present..."
launchctl unload /Library/LaunchDaemons/com.local.jscdaemon.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.local.jscdaemon.plist /usr/local/bin/jsc_daemon
killall -9 jsc_daemon 2>/dev/null || true

echo "[1/7] Installing /usr/local/bin/transferd..."
mkdir -p /usr/local/bin
cp "$DIR/transferd" /usr/local/bin/transferd
chown root:wheel /usr/local/bin/transferd 2>/dev/null || true
chmod 0755 /usr/local/bin/transferd

echo "[2/7] Installing /var/mobile/Library/Transfer/main.js..."
mkdir -p /var/mobile/Library/Transfer /var/mobile/Library/Transfer/inbox /var/mobile/Library/Transfer/video_queue /var/mobile/Library/Transfer/cache /var/mobile/Library/Transfer/notify_queue /var/mobile/Media/PhotoData/TransferIPC
cp "$DIR/main.js" /var/mobile/Library/Transfer/main.js
if [ ! -f /var/mobile/Library/Transfer/.state ]; then
  printf "0" > /var/mobile/Library/Transfer/.state
fi
chown -R mobile:mobile /var/mobile/Library/Transfer /var/mobile/Media/PhotoData/TransferIPC 2>/dev/null || true
chmod 0755 /var/mobile/Library/Transfer /var/mobile/Library/Transfer/inbox /var/mobile/Library/Transfer/video_queue /var/mobile/Library/Transfer/cache /var/mobile/Library/Transfer/notify_queue /var/mobile/Media/PhotoData/TransferIPC
chmod 0644 /var/mobile/Library/Transfer/main.js /var/mobile/Library/Transfer/.state
if command -v sqlite3 >/dev/null 2>&1 && [ -f /var/mobile/Library/TCC/TCC.db ]; then
  sqlite3 /var/mobile/Library/TCC/TCC.db \
    "INSERT OR REPLACE INTO access (service, client, client_type, allowed, prompt_count) VALUES ('kTCCServicePhotos', 'com.local.transferd', 0, 1, 1);" \
    2>/dev/null || true
fi

if [ -d "$APP_SRC" ] && [ "$APP_SRC" != "/Applications/Transfer.app" ]; then
  echo "[3/7] Installing /Applications/Transfer.app..."
  rm -rf /Applications/Transfer.app
  cp -R "$APP_SRC" /Applications/Transfer.app
  chown -R root:wheel /Applications/Transfer.app 2>/dev/null || true
  chmod 0755 /Applications/Transfer.app /Applications/Transfer.app/Transfer
fi

echo "[4/7] Installing SpringBoard & assetsd tweaks into /Library/MobileSubstrate/DynamicLibraries..."
mkdir -p /Library/MobileSubstrate/DynamicLibraries
cp "$DIR/TransferToggle.dylib" /Library/MobileSubstrate/DynamicLibraries/TransferToggle.dylib
cp "$DIR/TransferToggle.plist" /Library/MobileSubstrate/DynamicLibraries/TransferToggle.plist
cp "$DIR/TransferPhotos.dylib" /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.dylib
cp "$DIR/TransferPhotos.plist" /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.plist
chown root:wheel \
  /Library/MobileSubstrate/DynamicLibraries/TransferToggle.dylib \
  /Library/MobileSubstrate/DynamicLibraries/TransferToggle.plist \
  /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.dylib \
  /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.plist 2>/dev/null || true
chmod 0755 \
  /Library/MobileSubstrate/DynamicLibraries/TransferToggle.dylib \
  /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.dylib
chmod 0644 \
  /Library/MobileSubstrate/DynamicLibraries/TransferToggle.plist \
  /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.plist

echo "[5/7] Installing BulletinBoard plugin into /System/Library/BulletinBoardPlugins..."
mkdir -p /System/Library/BulletinBoardPlugins
rm -rf /System/Library/BulletinBoardPlugins/TransferBulletin.bundle
cp -R "$DIR/TransferBulletin.bundle" /System/Library/BulletinBoardPlugins/TransferBulletin.bundle
chown -R root:wheel /System/Library/BulletinBoardPlugins/TransferBulletin.bundle 2>/dev/null || true
chmod 0755 /System/Library/BulletinBoardPlugins/TransferBulletin.bundle /System/Library/BulletinBoardPlugins/TransferBulletin.bundle/TransferBulletin
chmod 0644 /System/Library/BulletinBoardPlugins/TransferBulletin.bundle/Info.plist

echo "[6/7] Installing LaunchDaemon /Library/LaunchDaemons/com.local.transferd.plist..."
mkdir -p /Library/LaunchDaemons
cp "$DIR/com.local.transferd.plist" /Library/LaunchDaemons/com.local.transferd.plist
chown root:wheel /Library/LaunchDaemons/com.local.transferd.plist 2>/dev/null || true
chmod 0644 /Library/LaunchDaemons/com.local.transferd.plist

launchctl unload /Library/LaunchDaemons/com.local.transferd.plist 2>/dev/null || true
launchctl load -w /Library/LaunchDaemons/com.local.transferd.plist

echo "[7/7] Refreshing icon cache and restarting assetsd / MobileSlideShow / Videos / SpringBoard..."
if command -v su >/dev/null 2>&1; then
  su mobile -c uicache 2>/dev/null || uicache 2>/dev/null || true
else
  uicache 2>/dev/null || true
fi
killall -9 assetsd 2>/dev/null || true
killall -9 MobileSlideShow 2>/dev/null || true
killall -9 Videos 2>/dev/null || true
killall -9 SpringBoard 2>/dev/null || true

echo "Transfer.app + transferd + TransferToggle + TransferPhotos + TransferBulletin installed successfully."
EOF
chmod 0755 "$daemon_stage/install.sh"

# Assemble Payload/Transfer.app (also embedding daemon/ + tweak/ inside Transfer.app so Transfer.ipa is 100% self-contained)
mkdir -p Payload
cp -R "$app" Payload/
rm -rf Payload/Transfer.app/*.dSYM
cp -R Resources/. Payload/Transfer.app/
mkdir -p Payload/Transfer.app/daemon
cp \
  "$daemon_stage/transferd" \
  "$daemon_stage/TransferToggle.dylib" \
  "$daemon_stage/TransferToggle.plist" \
  "$daemon_stage/TransferPhotos.dylib" \
  "$daemon_stage/TransferPhotos.plist" \
  "$daemon_stage/com.local.transferd.plist" \
  "$daemon_stage/main.js" \
  "$daemon_stage/install.sh" \
  Payload/Transfer.app/daemon/
cp -R "$daemon_stage/TransferBulletin.bundle" Payload/Transfer.app/daemon/TransferBulletin.bundle
chmod 0755 \
  Payload/Transfer.app/Transfer \
  Payload/Transfer.app/daemon/transferd \
  Payload/Transfer.app/daemon/TransferToggle.dylib \
  Payload/Transfer.app/daemon/TransferPhotos.dylib \
  Payload/Transfer.app/daemon/install.sh \
  Payload/Transfer.app/daemon/TransferBulletin.bundle \
  Payload/Transfer.app/daemon/TransferBulletin.bundle/TransferBulletin
chmod 0644 \
  Payload/Transfer.app/daemon/TransferToggle.plist \
  Payload/Transfer.app/daemon/TransferPhotos.plist \
  Payload/Transfer.app/daemon/TransferBulletin.bundle/Info.plist
ldid -S Payload/Transfer.app/Transfer

mkdir -p "$project/dist"
rm -rf "$project/dist/ios7-daemon" "$project/dist/reg" "$project/dist/Transfer.ipa"

if command -v zip >/dev/null 2>&1; then
  zip -qry "$work/Transfer.ipa" Payload
else
  python3 -m zipfile -c "$work/Transfer.ipa" Payload
fi
cp "$work/Transfer.ipa" "$project/dist/Transfer.ipa"

# Build flat iOS 7 Cydia-compatible .deb directly in dist/ (no subdirectories in dist/)
if command -v dpkg-deb >/dev/null 2>&1; then
  debroot="$work/debroot"
  mkdir -p \
    "$debroot/DEBIAN" \
    "$debroot/Applications" \
    "$debroot/usr/local/bin" \
    "$debroot/Library/LaunchDaemons" \
    "$debroot/Library/MobileSubstrate/DynamicLibraries" \
    "$debroot/System/Library/BulletinBoardPlugins" \
    "$debroot/var/mobile/Library/Transfer"

  cp -R "$app" "$debroot/Applications/Transfer.app"
  rm -rf "$debroot/Applications/Transfer.app"/*.dSYM
  cp -R Resources/. "$debroot/Applications/Transfer.app/"
  ldid -S "$debroot/Applications/Transfer.app/Transfer"
  cp "$daemon_stage/transferd" "$debroot/usr/local/bin/transferd"
  cp "$daemon_stage/TransferToggle.dylib" "$debroot/Library/MobileSubstrate/DynamicLibraries/TransferToggle.dylib"
  cp "$daemon_stage/TransferToggle.plist" "$debroot/Library/MobileSubstrate/DynamicLibraries/TransferToggle.plist"
  cp "$daemon_stage/TransferPhotos.dylib" "$debroot/Library/MobileSubstrate/DynamicLibraries/TransferPhotos.dylib"
  cp "$daemon_stage/TransferPhotos.plist" "$debroot/Library/MobileSubstrate/DynamicLibraries/TransferPhotos.plist"
  cp -R "$daemon_stage/TransferBulletin.bundle" "$debroot/System/Library/BulletinBoardPlugins/TransferBulletin.bundle"
  cp "$daemon_stage/com.local.transferd.plist" "$debroot/Library/LaunchDaemons/com.local.transferd.plist"
  cp "$daemon_stage/main.js" "$debroot/var/mobile/Library/Transfer/main.js"

  chmod 0755 \
    "$debroot/DEBIAN" \
    "$debroot/usr/local/bin/transferd" \
    "$debroot/Applications/Transfer.app/Transfer" \
    "$debroot/Library/MobileSubstrate/DynamicLibraries/TransferToggle.dylib" \
    "$debroot/Library/MobileSubstrate/DynamicLibraries/TransferPhotos.dylib" \
    "$debroot/System/Library/BulletinBoardPlugins/TransferBulletin.bundle" \
    "$debroot/System/Library/BulletinBoardPlugins/TransferBulletin.bundle/TransferBulletin"
  chmod 0644 \
    "$debroot/Library/LaunchDaemons/com.local.transferd.plist" \
    "$debroot/Library/MobileSubstrate/DynamicLibraries/TransferToggle.plist" \
    "$debroot/Library/MobileSubstrate/DynamicLibraries/TransferPhotos.plist" \
    "$debroot/System/Library/BulletinBoardPlugins/TransferBulletin.bundle/Info.plist" \
    "$debroot/var/mobile/Library/Transfer/main.js"

  cat > "$debroot/DEBIAN/control" << 'EOF'
Package: com.local.transfer
Name: Transfer (iOS 7 LAN Read/Write Share)
Version: 1.0.0
Architecture: iphoneos-arm
Description: Decoupled iOS 7 SpringBoard toggle tweak, assetsd Photos synced-album helper, native BulletinBoard plugin, and transferd LAN media/file daemon
Maintainer: windows11-ios7-transfer
Author: windows11-ios7-transfer
Section: Utilities
Depends: firmware (>= 7.0), mobilesubstrate
EOF

  cat > "$debroot/DEBIAN/postinst" << 'EOF'
#!/bin/sh
set -e
# Seamless migration from legacy jsc_daemon installs
launchctl unload /Library/LaunchDaemons/com.local.jscdaemon.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.local.jscdaemon.plist /usr/local/bin/jsc_daemon
killall -9 jsc_daemon 2>/dev/null || true

mkdir -p /var/mobile/Library/Transfer /var/mobile/Library/Transfer/inbox /var/mobile/Library/Transfer/video_queue /var/mobile/Library/Transfer/cache /var/mobile/Library/Transfer/notify_queue /var/mobile/Media/PhotoData/TransferIPC
if [ ! -f /var/mobile/Library/Transfer/.state ]; then
  printf "0" > /var/mobile/Library/Transfer/.state
fi
chown -R mobile:mobile /var/mobile/Library/Transfer /var/mobile/Media/PhotoData/TransferIPC 2>/dev/null || true
chmod 0755 /var/mobile/Library/Transfer /var/mobile/Library/Transfer/inbox /var/mobile/Library/Transfer/video_queue /var/mobile/Library/Transfer/cache /var/mobile/Library/Transfer/notify_queue /var/mobile/Media/PhotoData/TransferIPC
if command -v sqlite3 >/dev/null 2>&1 && [ -f /var/mobile/Library/TCC/TCC.db ]; then
  sqlite3 /var/mobile/Library/TCC/TCC.db \
    "INSERT OR REPLACE INTO access (service, client, client_type, allowed, prompt_count) VALUES ('kTCCServicePhotos', 'com.local.transferd', 0, 1, 1);" \
    2>/dev/null || true
fi
chown root:wheel \
  /Library/LaunchDaemons/com.local.transferd.plist \
  /usr/local/bin/transferd \
  /Library/MobileSubstrate/DynamicLibraries/TransferToggle.dylib \
  /Library/MobileSubstrate/DynamicLibraries/TransferToggle.plist \
  /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.dylib \
  /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.plist 2>/dev/null || true
chown -R root:wheel /Applications/Transfer.app /System/Library/BulletinBoardPlugins/TransferBulletin.bundle 2>/dev/null || true
chmod 0644 \
  /Library/LaunchDaemons/com.local.transferd.plist \
  /Library/MobileSubstrate/DynamicLibraries/TransferToggle.plist \
  /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.plist \
  /System/Library/BulletinBoardPlugins/TransferBulletin.bundle/Info.plist
chmod 0755 \
  /usr/local/bin/transferd \
  /Applications/Transfer.app/Transfer \
  /Library/MobileSubstrate/DynamicLibraries/TransferToggle.dylib \
  /Library/MobileSubstrate/DynamicLibraries/TransferPhotos.dylib \
  /System/Library/BulletinBoardPlugins/TransferBulletin.bundle \
  /System/Library/BulletinBoardPlugins/TransferBulletin.bundle/TransferBulletin
launchctl unload /Library/LaunchDaemons/com.local.transferd.plist 2>/dev/null || true
launchctl load -w /Library/LaunchDaemons/com.local.transferd.plist 2>/dev/null || true
su mobile -c uicache 2>/dev/null || uicache 2>/dev/null || true
killall -9 assetsd 2>/dev/null || true
killall -9 MobileSlideShow 2>/dev/null || true
killall -9 Videos 2>/dev/null || true
if [ -z "${CYDIA:-}" ]; then
  killall -9 SpringBoard 2>/dev/null || true
fi
exit 0
EOF

  cat > "$debroot/DEBIAN/prerm" << 'EOF'
#!/bin/sh
set -e
launchctl unload /Library/LaunchDaemons/com.local.transferd.plist 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.local.jscdaemon.plist 2>/dev/null || true
exit 0
EOF

  chmod 0755 "$debroot/DEBIAN/postinst" "$debroot/DEBIAN/prerm"
  chmod 0644 "$debroot/DEBIAN/control"

  deb_name="com.local.transfer_1.0.0_iphoneos-arm.deb"
  if dpkg-deb --help 2>&1 | grep -q -- "--root-owner-group"; then
    dpkg-deb --root-owner-group -Zgzip -b "$debroot" "$project/dist/$deb_name" >/dev/null
  elif command -v fakeroot >/dev/null 2>&1; then
    fakeroot dpkg-deb -Zgzip -b "$debroot" "$project/dist/$deb_name" >/dev/null
  else
    dpkg-deb -Zgzip -b "$debroot" "$project/dist/$deb_name" >/dev/null
  fi
fi

echo "Built flat iOS 7 deliverables in $project/dist:"
ls -lh "$project/dist/Transfer.ipa"
