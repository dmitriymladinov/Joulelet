#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
arch="${1:-${ARCH:-$(uname -m)}}"
case "$arch" in
    arm64) ;;
    x86_64|intel) arch="x86_64" ;;
    *) echo "Unsupported architecture: $arch (use arm64 or x86_64)" >&2; exit 1 ;;
esac
mkdir -p build
out="build/Checks-$arch.app/Contents"
rm -rf "build/Checks-$arch.app"
mkdir -p "$out/MacOS" "$out/Resources"
cp -R Resources/*.lproj "$out/Resources/"
cp Info.plist "$out/Info.plist"
plutil -replace CFBundleIdentifier -string io.github.dmitriymladinov.joulelet.tests "$out/Info.plist"
plutil -replace CFBundleExecutable -string Checks "$out/Info.plist"
plutil -replace CFBundleName -string Checks "$out/Info.plist"
plutil -replace CFBundleDisplayName -string Checks "$out/Info.plist"
sed '/^do {$/,$d' main.swift > build/main.swift
cat tests/ui/Checks.swift >> build/main.swift
cp Week.swift build/Fixture.swift
cat >> build/Fixture.swift <<'SWIFT'

extension WeekView {
    init(fixture: [UsageDay], detail: Bool) {
        self.init()
        isFixture = true
        _week = State(initialValue: fixture)
        _hourly = State(initialValue: detail)
    }
}
SWIFT
xcrun swiftc -target "$arch-apple-macosx14.0" -D UI_TESTS build/main.swift Presentation.swift build/Fixture.swift Hours.swift Localization.swift InstanceLock.swift -o "$out/MacOS/Checks"
test "$(xcrun lipo -archs "$out/MacOS/Checks")" = "$arch"
for lang in en ru zh-Hans ja ko hi de fr es pt-BR; do
    "$out/MacOS/Checks" "$lang" -AppleLanguages "($lang)"
done
"$out/MacOS/Checks" en -AppleLanguages '(xx-XX)'
if [[ "${CHECK_LEGACY:-0}" = 1 ]]; then
    # Exercise the pre-glass and pre-session APIs on a modern build host.
    sed -e 's/if #available(macOS 26.0, \*), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency/if #available(macOS 26.0, *), false/' \
        -e 's/#if compiler(>=6.4)/#if false/g' build/main.swift > build/legacy.swift
    mkdir -p build/legacy
    mv build/legacy.swift build/legacy/main.swift
    xcrun swiftc -target "$arch-apple-macosx14.0" -D UI_TESTS build/legacy/main.swift Presentation.swift build/Fixture.swift Hours.swift Localization.swift InstanceLock.swift -o "$out/MacOS/Checks"
    for lang in en ru zh-Hans ja ko hi de fr es pt-BR; do
        "$out/MacOS/Checks" "$lang" -AppleLanguages "($lang)"
    done
fi
xcrun swiftc -target "$arch-apple-macosx14.0" Week.swift Hours.swift Localization.swift tests/main.swift -o "$out/MacOS/Checks"
"$out/MacOS/Checks" -AppleLanguages '(ru)'
xcrun swiftc -target "$arch-apple-macosx14.0" Week.swift Hours.swift Localization.swift tests/force/main.swift -o "build/test-force-$arch"
"build/test-force-$arch"
xcrun swiftc -target "$arch-apple-macosx14.0" InstanceLock.swift tests/lock/main.swift -o "build/test-lock-$arch"
"build/test-lock-$arch"
