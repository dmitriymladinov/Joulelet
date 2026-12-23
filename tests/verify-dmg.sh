#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)

verify_arch() {
    local arch="$1"
    local dmg dist_app label
    case "$arch" in
        arm64)
            dmg="Joulelet-$version-Apple-Silicon.dmg"
            dist_app="dist/Joulelet.app"
            label="Apple silicon (arm64)"
            ;;
        x86_64|intel)
            arch="x86_64"
            dmg="Joulelet-$version-Intel.dmg"
            dist_app="dist/intel/Joulelet.app"
            label="Intel (x86_64)"
            ;;
        *)
            echo "Unsupported architecture: $arch (use arm64, x86_64, or all)" >&2
            exit 1
            ;;
    esac

    hdiutil verify "$dmg" >/dev/null
    local root q_root
    root=$(mktemp -d)
    q_root=$(printf '%q' "$root")
    trap "hdiutil detach $q_root >/dev/null 2>&1 || true; rmdir $q_root 2>/dev/null || true" RETURN
    hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$root" "$dmg" >/dev/null
    test "$(readlink "$root/Applications")" = "/Applications"
    test -s "$root/.background/background.tiff"
    test -s "$root/.DS_Store"
    local app="$root/Joulelet.app"
    local bin="$app/Contents/MacOS/Joulelet"
    test -x "$bin"
    codesign --verify --strict --all-architectures "$app"
    diff -qr "$app" "$dist_app"
    test "$(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist")" = "Joulelet"
    test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version"
    test "$(xcrun lipo -archs "$bin")" = "$arch"
    test "$(xcrun vtool -show-build "$bin" | awk '/minos/ {print $2}')" = 14.0
    otool -L "$bin" | awk 'NR > 1 && $1 !~ /^\/(System\/Library|usr\/lib)\// {print "Unexpected dependency", $1; exit 1}'
    while IFS= read -r -d '' file; do
        if file -b "$file" | grep -q 'Mach-O'; then
            test "$(xcrun lipo -archs "$file")" = "$arch" || { echo "Unexpected CPU architecture in $file"; exit 1; }
        fi
    done < <(find "$root" -type f -print0)
    for lang in en ru zh-Hans ja ko hi de fr es pt-BR; do
        local file="$lang.lproj/Localizable.strings"
        plutil -lint "$app/Contents/Resources/$file" >/dev/null
        cmp "Resources/$file" "$app/Contents/Resources/$file"
    done
    echo "Verified Joulelet $version disk image, app, $label only and translations"
}

req="${1:-${ARCH:-$(uname -m)}}"
if [[ "$req" == "all" ]]; then
    verify_arch arm64
    verify_arch x86_64
else
    verify_arch "$req"
fi
