#!/bin/sh
set -eu
if [ "$#" -ne 3 ]; then
    echo "Usage: $0 BASE.app CANDIDATE.app OUTPUT_DIRECTORY" >&2
    exit 2
fi
scripts=$(cd "$(dirname "$0")" && pwd)
base=$1
candidate=$2
out=$3
mkdir -p "$out"
for app in "$base" "$candidate"; do
    codesign --verify --strict "$app"
done
manifest=$(shasum -a 256 "$base/Contents/MacOS/QK65Config" "$candidate/Contents/MacOS/QK65Config" \
    "$scripts/check-interaction.swift" "$scripts/compare-interaction.swift")
if test -e "$out/manifest"; then
    test "$manifest" = "$(cat "$out/manifest")" || { echo "Input changed. Choose a fresh directory." >&2; exit 2; }
else
    printf '%s\n' "$manifest" > "$out/manifest"
fi
for round in 1 2 3; do
    for side in base candidate; do
        app="$base"
        if test "$side" = candidate; then app="$candidate"; fi
        tag="$out/$side-$round"
        if test -f "$tag.sha256"; then
            shasum -a 256 -c "$tag.sha256"
            continue
        fi
        if test -e "$tag.jsonl"; then
            echo "Inspect incomplete run $tag.jsonl before resuming." >&2
            exit 2
        fi
        date -u >> "$out/times"
        uptime >> "$out/times"
        "$scripts/check-interaction.sh" "$app" "$round" 101 > "$tag.jsonl" 2> "$tag.log" || {
            tail -5 "$tag.log" >&2
            exit 1
        }
        grep '"phase":"first"' "$tag.jsonl" > "$tag.first"
        grep '"phase":"hot"' "$tag.jsonl" > "$tag.hot"
        test "$(wc -l < "$tag.first")" -eq 16
        test "$(wc -l < "$tag.hot")" -eq 1600
        shasum -a 256 "$tag.jsonl" "$tag.first" "$tag.hot" > "$tag.sha256"
        echo "$side round $round complete" >> "$out/times"
    done
done
for side in base candidate; do
    cat "$out/$side-1.hot" "$out/$side-2.hot" "$out/$side-3.hot" > "$out/$side.jsonl"
done
exec swift "$scripts/compare-interaction.swift" --navigation "$out/base.jsonl" "$out/candidate.jsonl"
