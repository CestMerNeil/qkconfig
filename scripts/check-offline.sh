#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
./scripts/fixtures/interaction/check.sh
swift test "$@"
./scripts/build-app.sh "$@"
app=".build/QK65 Config.app"
cmp AppBundle/QK65.icns "$app/Contents/Resources/logo.icns"
test ! -e "$app/Contents/Resources/FactoryTFT"
test -z "$(find "$app" -type f ! -name QK65Config ! -name Info.plist ! -name logo.icns ! -name Localizable.strings ! -path "*/_CodeSignature/CodeResources" ! -path "*/_CodeSignature/CodeDirectory" ! -path "*/_CodeSignature/CodeRequirements" ! -path "*/_CodeSignature/CodeSignature" -print)"
