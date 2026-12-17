#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
dir=artifacts/interaction/probe
mkdir -p "$dir"
if [ ! -x "$dir/probe" ] || [ scripts/check-interaction.swift -nt "$dir/probe" ]; then
    swiftc -O scripts/check-interaction.swift -o "$dir/probe"
fi
exec "$dir/probe" "$@"
