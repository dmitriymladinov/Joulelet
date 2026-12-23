#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
target=14.0
identity="${DEVELOPER_ID:--}"
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
mkdir -p build

# Render Retina DMG installer background (1x + 2x combined TIFF)
xcrun swiftc -O scripts/make-dmg-bg.swift -o build/make-dmg-bg
./build/make-dmg-bg "$version" "Joulelet" build
tiffutil -cathidpicheck build/dmg-bg-1x.png build/dmg-bg-2x.png -out build/dmg-bg.tiff

# Ensure local venv has ds-store & mac-alias for headless styled .DS_Store generation
if [ ! -x build/.venv/bin/python ]; then
    python3 -m venv build/.venv
    build/.venv/bin/pip install --quiet ds-store==1.3.1 mac-alias==2.2.2
fi

build_arch() {
    local arch="$1"
    local app dmg
    case "$arch" in
        arm64)
            app="dist/Joulelet.app"
            dmg="Joulelet-$version-Apple-Silicon.dmg"
            ;;
        x86_64|intel)
            arch="x86_64"
            app="dist/intel/Joulelet.app"
            dmg="Joulelet-$version-Intel.dmg"
            ;;
        *)
            echo "Unsupported architecture: $arch (use arm64, x86_64, or all)" >&2
            exit 1
            ;;
    esac

    local bin="$app/Contents/MacOS/Joulelet"
    local plist="$app/Contents/Info.plist"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp Resources/AppIcon.icns Resources/Assets.car "$app/Contents/Resources/"
    cp -R Resources/*.lproj "$app/Contents/Resources/"
    cp Info.plist "$app/Contents/"
    plutil -replace LSMinimumSystemVersion -string "$target" "$plist"

    xcrun swiftc -O -target "$arch-apple-macosx$target" -module-name Joulelet main.swift InstanceLock.swift Localization.swift Presentation.swift Week.swift Hours.swift -o "$bin"
    test "$(xcrun lipo -archs "$bin")" = "$arch"
    local min
    min=$(xcrun vtool -show-build "$bin" | awk '/minos/ {print $2}')
    echo "$arch macOS $min"
    test "$min" = "$(plutil -extract LSMinimumSystemVersion raw "$plist")"

    if [[ "$identity" == "-" ]]; then
        codesign --force --options runtime --sign - "$app"
    else
        codesign --force --options runtime --timestamp --sign "$identity" "$app"
    fi
    codesign --verify --strict --all-architectures "$app"
    ln -sfn /Applications "$(dirname "$app")/Applications"

    # Stage DMG contents
    local stage="build/dmg-stage-$arch"
    local rw="build/Joulelet-$arch-rw.dmg"
    rm -rf "$stage" "$rw" "$dmg"
    mkdir -p "$stage/.background"
    cp -R "$app" "$stage/Joulelet.app"
    ln -s /Applications "$stage/Applications"
    cp build/dmg-bg.tiff "$stage/.background/background.tiff"
    cp Resources/AppIcon.icns "$stage/.VolumeIcon.icns"

    hdiutil create -ov -fs HFS+ -format UDRW -volname Joulelet -srcfolder "$stage" -size 32m "$rw" >/dev/null
    local mount_dir
    mount_dir=$(hdiutil attach -readwrite -noverify -noautoopen "$rw" | awk '/\/Volumes\// {sub(/^.*\/Volumes\//, "/Volumes/"); print; exit}')

    test -n "$mount_dir"
    local q_mount
    q_mount=$(printf '%q' "$mount_dir")
    trap "hdiutil detach $q_mount >/dev/null 2>&1 || true" EXIT
    SetFile -a C "$mount_dir"
    SetFile -a V "$mount_dir/.background"
    chflags hidden "$mount_dir/.background" "$mount_dir/.VolumeIcon.icns" || true

    # Write Finder layout & background picture directly to .DS_Store (no Finder Automation needed)
    build/.venv/bin/python scripts/make-dmg-dsstore.py "$mount_dir" "Joulelet.app"
    chflags hidden "$mount_dir/.DS_Store" || true

    sync
    sleep 1
    hdiutil detach "$mount_dir" >/dev/null
    trap - EXIT
    hdiutil convert "$rw" -format UDZO -imagekey zlib-level=9 -ov -o "$dmg"
    if [[ "$identity" != "-" ]]; then
        codesign --force --timestamp --sign "$identity" "$dmg"
        if [[ -n "${NOTARY_PROFILE:-}" ]]; then
            xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
            xcrun stapler staple "$dmg"
            xcrun stapler validate "$dmg"
        fi
    fi
    hdiutil verify "$dmg"
    rm -rf "$stage" "$rw"
}

req="${1:-${ARCH:-$(uname -m)}}"
if [[ "$req" == "all" ]]; then
    build_arch arm64
    build_arch x86_64
else
    build_arch "$req"
fi
