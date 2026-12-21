#!/usr/bin/env bash
set -euo pipefail
project=$1
export THEOS=${THEOS:-$HOME/theos}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cp -R "$project/native/." "$work/"
cd "$work"
mkdir includes
ln -s "$THEOS/sdks/iPhoneOS9.3.sdk/System/Library/Frameworks/JavaScriptCore.framework/Headers" includes/JavaScriptCore
cp "$project/dist/iPadGallery_ios7.js" Resources/
make FINALPACKAGE=1 all
app=$(find .theos -type d -name iPadGallery.app | head -1)
test -f "$app/iPadGallery"
mkdir Payload
cp -R "$app" Payload/
cp Resources/* Payload/iPadGallery.app/
python3 -m zipfile -c album.ipa Payload
cp album.ipa "$project/dist/iPadGallery.ipa"
