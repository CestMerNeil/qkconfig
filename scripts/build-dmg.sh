#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

dmg="QK65-Config-$(uname -m).dmg"
stage="$(mktemp -d "${TMPDIR:-/tmp}/qk-dmg.XXXXXXXX")"
mount="$stage/mount"
mkdir "$mount"

uv run --script scripts/dmg.py build "$stage/$dmg"
hdiutil verify "$stage/$dmg"
hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$stage/$dmg"
trap 'hdiutil detach "$mount"' EXIT
codesign --verify --strict "$mount/QK65 Config.app"
test "$(readlink "$mount/Applications")" = /Applications
cmp LICENSE "$mount/LICENSE.txt"
test "$(GetFileInfo -aV "$mount/LICENSE.txt")" = 1
cmp AppBundle/Installer/background.tiff "$mount/.background.tiff"
uv run --script scripts/dmg.py verify "$mount"
hdiutil detach "$mount"
trap - EXIT

mv "$stage/$dmg" "$dmg"
if [[ -d "$mount" ]]; then rmdir "$mount"; fi
rmdir "$stage"
shasum -a 256 "$dmg" > "$dmg.sha256"
