#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
Tests/Bundle.zsh
target=/Applications/LaunchDock.app
stage="$(mktemp -d /Applications/.launchdock-staging.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT
ditto dist/LaunchDock.app "$stage/LaunchDock.app"
Tests/Bundle.zsh "$stage/LaunchDock.app"
if [[ -e "$target" ]]; then
  [[ ! -L "$target" && "$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist")" == local.launchdock.desktop ]]
  mkdir -p Backups
  version="$(plutil -extract CFBundleShortVersionString raw "$target/Contents/Info.plist")"
  backup="Backups/LaunchDock-$version-$(date +%Y%m%d-%H%M%S).zip"
  ditto -c -k --keepParent "$target" "$backup"
  unzip -tq "$backup"
  unzip -p "$backup" LaunchDock.app/Contents/MacOS/LaunchDock | cmp "$target/Contents/MacOS/LaunchDock" -
  print "Backup $backup"
  xcrun swift -module-cache-path .build/modules -e '
    import AppKit
    let running=NSRunningApplication.runningApplications(withBundleIdentifier:"local.launchdock.desktop")
    for app in running where app.bundleURL?.path == "/Applications/LaunchDock.app" {
        if !app.terminate() { exit(1) }
    }'
  for n in {1..100}; do
    if ! pgrep -f '^/Applications/LaunchDock.app/Contents/MacOS/LaunchDock( |$)' >/dev/null; then break; fi
    sleep 0.1
  done
  if pgrep -f '^/Applications/LaunchDock.app/Contents/MacOS/LaunchDock( |$)' >/dev/null; then
    print "LaunchDock still running. Check for unsaved changes."
    exit 1
  fi
  mv "$target" "$stage/old.bundle"
fi
restore_previous() {
  if [[ -d "$stage/old.bundle" ]]; then
    if [[ -d "$target" ]]; then mv "$target" "$stage/failed.bundle"; fi
    mv "$stage/old.bundle" "$target"
  fi
}
if ! mv "$stage/LaunchDock.app" "$target" || ! Tests/Bundle.zsh "$target" || ! open "$target"; then
  restore_previous
  exit 1
fi
sleep 3
if ! pgrep -lf '^/Applications/LaunchDock.app/Contents/MacOS/LaunchDock( |$)'; then
  restore_previous
  exit 1
fi
echo "Installed $target"
