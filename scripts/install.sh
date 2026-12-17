#!/bin/bash
set -euo pipefail
app=wahtsapp-lite
destination="$HOME/Applications/$app.app"
mkdir -p "$HOME/Applications"
if pgrep -x "$app" >/dev/null; then
    /usr/bin/swift - <<'SWIFT'
import AppKit
for app in NSWorkspace.shared.runningApplications where app.executableURL?.lastPathComponent == "wahtsapp-lite" {
    app.terminate()
}
SWIFT
    for i in {1..30}; do pgrep -x "$app" >/dev/null || break; sleep 0.2; done
fi
if pgrep -x "$app" >/dev/null; then echo "Could not quit $app. Installation stopped."; exit 1; fi
stage="$(mktemp -d "$HOME/Applications/.$app.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto ".build/$app.app" "$stage/$app.app"
codesign --verify --deep --strict "$stage/$app.app"
if [ -e "$destination" ]; then mv "$destination" "$stage/previous.app"; fi
if ! mv "$stage/$app.app" "$destination"; then
    if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" "$destination"; fi
    exit 1
fi
open "$destination"
