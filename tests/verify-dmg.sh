#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
dmg="Joulelet-$version.dmg"
hdiutil verify "$dmg" >/dev/null
root=$(mktemp -d)
trap 'hdiutil detach "$root" >/dev/null 2>&1 || true; rmdir "$root"' EXIT
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$root" "$dmg" >/dev/null
test "$(readlink "$root/Applications")" = "/Applications"
test -s "$root/.background/background.tiff"
test -s "$root/.DS_Store"
app="$root/Joulelet.app"
bin="$app/Contents/MacOS/Joulelet"
test -x "$bin"
codesign --verify --strict --all-architectures "$app"
diff -qr "$app" dist/Joulelet.app
test "$(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist")" = "Joulelet"
test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version"
test "$(xcrun lipo -archs "$bin")" = arm64
test "$(xcrun vtool -show-build "$bin" | awk '/minos/ {print $2}')" = 14.0
otool -L "$bin" | awk 'NR > 1 && $1 !~ /^\/(System\/Library|usr\/lib)\// {print "Unexpected dependency", $1; exit 1}'
while IFS= read -r -d '' file; do
    if file -b "$file" | grep -q 'Mach-O'; then
        test "$(xcrun lipo -archs "$file")" = arm64 || { echo "Unexpected CPU architecture in $file"; exit 1; }
    fi
done < <(find "$root" -type f -print0)
for lang in en ru zh-Hans ja ko hi de fr es pt-BR; do
    file="$lang.lproj/Localizable.strings"
    plutil -lint "$app/Contents/Resources/$file" >/dev/null
    cmp "Resources/$file" "$app/Contents/Resources/$file"
done
echo "Verified Joulelet $version disk image, app, Apple silicon only and translations"
