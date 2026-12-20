#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
target="${1:-$HOME/Applications}"
mkdir -p "$target"
staging="$(mktemp -d "$target/.aldi-build.XXXXXXXX")"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/ALDI TALK 流量.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp 'Sources/portal.js' "$bundle/Contents/Resources/"
cp 'Sources/Info.plist' "$bundle/Contents/"
xcrun swiftc -target "$(uname -m)-apple-macosx13.0" -O Sources/main.swift Tests/PortalTest.swift -o "$bundle/Contents/MacOS/ALDITalkMonitor"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
if [[ "${ALDI_SELF_TEST:-0}" == 1 ]]; then
  "$bundle/Contents/MacOS/ALDITalkMonitor" --self-test
  "$bundle/Contents/MacOS/ALDITalkMonitor" --self-test-automation
fi
destination="$target/ALDI TALK 流量.app"
if [[ -e "$destination" ]]; then
  mv "$destination" "$staging/previous.app"
fi
if ! mv "$bundle" "$destination"; then
  [[ ! -e "$staging/previous.app" ]] || mv "$staging/previous.app" "$destination"
  exit 1
fi
printf '%s\n' "$destination"
