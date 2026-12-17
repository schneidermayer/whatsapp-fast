#!/bin/bash
set -euo pipefail
app=whatsapp-fast
destination="$HOME/Applications/$app.app"
mkdir -p "$HOME/Applications"
for proc in wahtsapp-lite wahtsapp-fast "$app"; do
    if pgrep -x "$proc" >/dev/null; then
        /usr/bin/swift - "$proc" <<'SWIFT'
import AppKit
let target = CommandLine.arguments[1]
for app in NSWorkspace.shared.runningApplications where app.executableURL?.lastPathComponent == target {
    app.terminate()
}
SWIFT
        for i in {1..30}; do pgrep -x "$proc" >/dev/null || break; sleep 0.2; done
    fi
    if pgrep -x "$proc" >/dev/null; then echo "Could not quit $proc. Installation stopped."; exit 1; fi
done
stage="$(mktemp -d "$HOME/Applications/.$app.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto ".build/$app.app" "$stage/$app.app"
codesign --verify --deep --strict "$stage/$app.app"
rm -rf "$HOME/Applications/wahtsapp-lite.app" "$HOME/Applications/wahtsapp-fast.app"
if [ -e "$destination" ]; then mv "$destination" "$stage/previous.app"; fi
if ! mv "$stage/$app.app" "$destination"; then
    if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" "$destination"; fi
    exit 1
fi
open -g "$destination"
