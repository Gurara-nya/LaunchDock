#!/bin/zsh
set -eu
cd "${0:A:h}"
out=dist/LaunchDock.app/Contents
mkdir -p "$out"/{MacOS,Resources}
cp .build/LaunchDock "$out/MacOS/LaunchDock"
cp Resources/Info.plist "$out"
rm -f "$out/Resources/MacEverything-LICENSE.txt"
if [[ ! -f .build/LaunchDock.icns || Resources/Icon.swift -nt .build/LaunchDock.icns ]]; then
    xcrun swift -module-cache-path .build/modules Resources/Icon.swift .build/LaunchDock.iconset
    iconutil -c icns .build/LaunchDock.iconset -o .build/LaunchDock.icns
fi
cp .build/LaunchDock.icns "$out/Resources/"
plutil -lint "$out/Info.plist"
codesign --force --sign - --timestamp=none dist/LaunchDock.app
Tests/Bundle.zsh
