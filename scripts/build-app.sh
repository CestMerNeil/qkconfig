#!/bin/sh
set -eu

repo="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo"
sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
if [ "${sdk_version%%.*}" -lt 26 ]; then
    printf '%s\n' 'QK65 Config requires the macOS 26 SDK or newer.' >&2
    exit 1
fi

# Swift Build can record the deployment target as the SDK, which opts AppKit into the old appearance.
swift build -c release --product QK65Config \
    -Xlinker -platform_version -Xlinker macos -Xlinker 13.0 -Xlinker "$sdk_version" "$@"
bin_dir="$(swift build -c release --show-bin-path "$@")"
app="$repo/.build/QK65 Config.app"

xcrun vtool -show-build "$bin_dir/QK65Config" | awk '
    $1 == "sdk" { found = 1; if ($2 + 0 < 26) legacy = 1 }
    END { if (!found || legacy) exit 1 }
' || {
    printf '%s\n' 'QK65 Config was linked without a Liquid Glass-capable SDK.' >&2
    exit 1
}

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin_dir/QK65Config" "$app/Contents/MacOS/QK65Config"
install -m 644 AppBundle/Info.plist "$app/Contents/Info.plist"
install -m 644 AppBundle/QK65.icns "$app/Contents/Resources/logo.icns"
ditto "$bin_dir/QK65Config_QKConfigApp.bundle" "$app/Contents/Resources/QK65Config_QKConfigApp.bundle"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
