#!/usr/bin/env bash
set -euo pipefail

project=$1
export THEOS="${THEOS:-$HOME/theos}"
export PATH="$HOME/.local/bin:$THEOS/toolchain/linux/iphone/bin:$PATH"

if [ ! -d "$project/src/native" ]; then
  echo "Error: missing native source directory at $project/src/native" >&2
  exit 1
fi

if [ ! -f "$project/dist/transfer_ios7.js" ]; then
  echo "Error: missing $project/dist/transfer_ios7.js (run script/build.ts first)" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

cp -R "$project/src/native/." "$work/"
cd "$work"

mkdir -p includes
ln -sfn "$THEOS/sdks/iPhoneOS9.3.sdk/System/Library/Frameworks/JavaScriptCore.framework/Headers" includes/JavaScriptCore

make FINALPACKAGE=1 all

app=$(find .theos -type d -name "Transfer.app" | head -1)
daemon_bin=$(find .theos -type f -name "jsc_daemon" | head -1)

if [ -z "$app" ] || [ ! -f "$app/Transfer" ]; then
  echo "Error: compiled Transfer.app/Transfer binary not found" >&2
  exit 1
fi

if [ -z "$daemon_bin" ] || [ ! -f "$daemon_bin" ]; then
  echo "Error: compiled jsc_daemon binary not found" >&2
  exit 1
fi

mkdir -p Payload
cp -R "$app" Payload/
cp -R Resources/. Payload/Transfer.app/
chmod 0755 Payload/Transfer.app/Transfer
ldid -S Payload/Transfer.app/Transfer

mkdir -p "$project/dist"
rm -f "$project/dist/Transfer.ipa"

if command -v zip >/dev/null 2>&1; then
  zip -qry "$work/Transfer.ipa" Payload
else
  python3 -m zipfile -c "$work/Transfer.ipa" Payload
fi
cp "$work/Transfer.ipa" "$project/dist/Transfer.ipa"

# Assemble dist/ios7-daemon deployment bundle for jailbroken iOS 7 (SSH / dpkg)
daemon_out="$project/dist/ios7-daemon"
rm -rf "$daemon_out"
mkdir -p "$daemon_out"

cp "$daemon_bin" "$daemon_out/jsc_daemon"
chmod 0755 "$daemon_out/jsc_daemon"
ldid -S "$daemon_out/jsc_daemon"

cp "$work/com.local.jscdaemon.plist" "$daemon_out/com.local.jscdaemon.plist"
chmod 0644 "$daemon_out/com.local.jscdaemon.plist"

cp -R Payload/Transfer.app "$daemon_out/Transfer.app"
chmod 0755 "$daemon_out/Transfer.app/Transfer"

cp "$project/dist/transfer_ios7.js" "$daemon_out/main.js"
chmod 0644 "$daemon_out/main.js"

cat > "$daemon_out/install.sh" << 'EOF'
#!/bin/sh
set -eu

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

echo "[1/5] Installing /usr/local/bin/jsc_daemon..."
mkdir -p /usr/local/bin
cp "$DIR/jsc_daemon" /usr/local/bin/jsc_daemon
chown root:wheel /usr/local/bin/jsc_daemon 2>/dev/null || true
chmod 0755 /usr/local/bin/jsc_daemon

echo "[2/5] Installing /var/mobile/JSCTools/main.js..."
mkdir -p /var/mobile/JSCTools
cp "$DIR/main.js" /var/mobile/JSCTools/main.js
if [ ! -f /var/mobile/JSCTools/.state ]; then
  printf "0" > /var/mobile/JSCTools/.state
fi
chown -R mobile:mobile /var/mobile/JSCTools 2>/dev/null || true
chmod 0755 /var/mobile/JSCTools
chmod 0644 /var/mobile/JSCTools/main.js /var/mobile/JSCTools/.state

echo "[3/5] Installing /Applications/Transfer.app..."
rm -rf /Applications/Transfer.app
cp -R "$DIR/Transfer.app" /Applications/Transfer.app
chown -R root:wheel /Applications/Transfer.app 2>/dev/null || true
chmod 0755 /Applications/Transfer.app /Applications/Transfer.app/Transfer

echo "[4/5] Installing LaunchDaemon /Library/LaunchDaemons/com.local.jscdaemon.plist..."
mkdir -p /Library/LaunchDaemons
cp "$DIR/com.local.jscdaemon.plist" /Library/LaunchDaemons/com.local.jscdaemon.plist
chown root:wheel /Library/LaunchDaemons/com.local.jscdaemon.plist 2>/dev/null || true
chmod 0644 /Library/LaunchDaemons/com.local.jscdaemon.plist

launchctl unload /Library/LaunchDaemons/com.local.jscdaemon.plist 2>/dev/null || true
launchctl load -w /Library/LaunchDaemons/com.local.jscdaemon.plist

echo "[5/5] Refreshing SpringBoard icon cache..."
if command -v su >/dev/null 2>&1; then
  su mobile -c uicache 2>/dev/null || uicache 2>/dev/null || true
else
  uicache 2>/dev/null || true
fi

echo "Transfer.app + jsc_daemon installed successfully."
EOF
chmod 0755 "$daemon_out/install.sh"

# Build iOS 7 Cydia-compatible .deb (gzip compression for older iOS dpkg)
if command -v dpkg-deb >/dev/null 2>&1; then
  debroot="$work/debroot"
  mkdir -p \
    "$debroot/DEBIAN" \
    "$debroot/Applications" \
    "$debroot/usr/local/bin" \
    "$debroot/Library/LaunchDaemons" \
    "$debroot/var/mobile/JSCTools"

  cp -R "$daemon_out/Transfer.app" "$debroot/Applications/Transfer.app"
  cp "$daemon_out/jsc_daemon" "$debroot/usr/local/bin/jsc_daemon"
  cp "$daemon_out/com.local.jscdaemon.plist" "$debroot/Library/LaunchDaemons/com.local.jscdaemon.plist"
  cp "$daemon_out/main.js" "$debroot/var/mobile/JSCTools/main.js"

  chmod 0755 "$debroot/DEBIAN" "$debroot/usr/local/bin/jsc_daemon" "$debroot/Applications/Transfer.app/Transfer"
  chmod 0644 "$debroot/Library/LaunchDaemons/com.local.jscdaemon.plist" "$debroot/var/mobile/JSCTools/main.js"

  cat > "$debroot/DEBIAN/control" << 'EOF'
Package: com.local.transfer
Name: Transfer (iOS 7 LAN Share)
Version: 1.0.0
Architecture: iphoneos-arm
Description: Decoupled iOS 7 SpringBoard toggle and JavaScriptCore LAN photo sharing daemon
Maintainer: windows11-ios7-transfer
Author: windows11-ios7-transfer
Section: Utilities
Depends: firmware (>= 7.0)
EOF

  cat > "$debroot/DEBIAN/postinst" << 'EOF'
#!/bin/sh
set -e
mkdir -p /var/mobile/JSCTools
if [ ! -f /var/mobile/JSCTools/.state ]; then
  printf "0" > /var/mobile/JSCTools/.state
fi
chown -R mobile:mobile /var/mobile/JSCTools 2>/dev/null || true
chown root:wheel /Library/LaunchDaemons/com.local.jscdaemon.plist /usr/local/bin/jsc_daemon 2>/dev/null || true
chmod 0644 /Library/LaunchDaemons/com.local.jscdaemon.plist
chmod 0755 /usr/local/bin/jsc_daemon /Applications/Transfer.app/Transfer
launchctl unload /Library/LaunchDaemons/com.local.jscdaemon.plist 2>/dev/null || true
launchctl load -w /Library/LaunchDaemons/com.local.jscdaemon.plist 2>/dev/null || true
su mobile -c uicache 2>/dev/null || uicache 2>/dev/null || true
exit 0
EOF

  cat > "$debroot/DEBIAN/prerm" << 'EOF'
#!/bin/sh
set -e
launchctl unload /Library/LaunchDaemons/com.local.jscdaemon.plist 2>/dev/null || true
exit 0
EOF

  chmod 0755 "$debroot/DEBIAN/postinst" "$debroot/DEBIAN/prerm"
  chmod 0644 "$debroot/DEBIAN/control"

  deb_name="com.local.transfer_1.0.0_iphoneos-arm.deb"
  if command -v fakeroot >/dev/null 2>&1; then
    fakeroot dpkg-deb -Zgzip -b "$debroot" "$project/dist/$deb_name" >/dev/null
  else
    dpkg-deb -Zgzip -b "$debroot" "$project/dist/$deb_name" >/dev/null
  fi
  cp "$project/dist/$deb_name" "$daemon_out/$deb_name"
fi
