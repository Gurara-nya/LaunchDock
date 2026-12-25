#!/bin/zsh
set -eu
cd "${0:A:h}/.."
app="${1:-dist/LaunchDock.app}"
binary="$app/Contents/MacOS/LaunchDock"
[[ -x "$binary" ]] || { echo "FAIL: standalone app not packaged"; exit 1; }
codesign --verify --deep --strict "$app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "local.launchdock.desktop"
if nm "$binary" | grep -E '(FSEventStream|DirectoryScanner|SearchEngine|NSOpenPanel|FSEvents|QLPreviewView|OBJC_CLASS_.+LDIndex|getattrlistbulk)' > /dev/null; then
    echo "FAIL: bundle includes the file crawler or filesystem watcher"
    exit 1
fi
test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "2.2.1"
test -s "$app/Contents/Resources/LaunchDock.icns"
test ! -f "$app/Contents/Resources/MacEverything-LICENSE.txt"
if otool -L "$binary" | tail -n+2 | grep -Ev '^[[:space:]]+/(usr/lib/|System/Library/)'; then
    echo "FAIL: external library dependency"
    exit 1
fi
echo "PASS: standalone signed bundle"
