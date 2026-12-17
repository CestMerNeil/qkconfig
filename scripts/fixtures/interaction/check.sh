#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/qk-compare.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
swiftc compare-interaction.swift -o "$work/compare"
swiftc check-interaction.swift -o "$work/probe"
"$work/probe" --fixture > "$work/frames"
sed -n '1p' "$work/frames" | grep -q '"firstMatchMs":20,.*"lowerMs":20,"maxFrameGapMs":40,.*"phase":"first",.*"upperMs":60}'
sed -n '2p' "$work/frames" | grep -q '"lowerMs":60,.*"phase":"hot",.*"upperMs":90}'
sed -n '3p' "$work/frames" | grep -q '"status":"missing"'
sed -n '4p' "$work/frames" | grep -q '"status":"wrong"'

generate() {
    awk -v variant="$1" 'BEGIN {
        for (r = 1; r <= 3; r++) for (i = 1; i <= 100; i++) {
            metric = "feedback"
            status = "ok"
            lo = hi = 30
            if (variant == "content") { metric = "content"; lo = hi = 100 }
            if (variant == "before") { metric = "content"; lo = hi = 80 }
            if (variant == "relative") { metric = "content"; lo = hi = 96 }
            if (variant == "absolute") lo = hi = 40
            if (variant == "short" && r == 3) continue
            if (variant == "invalid") lo = 35
            if (variant == "edge") lo = hi = i <= 95 ? 50 : 100
            if (variant == "slow" && i > 94) lo = hi = 51
            if (variant == "uncertain" && i > 94) { lo = 49; hi = 51 }
            if (variant == "two" && r <= 2) lo = hi = 41
            if (variant == "one" && r == 1) lo = hi = 41
            if (variant == "ambiguous" && r <= 2) { lo = 40; hi = 41 }
            if (r == 3 && i == 100) {
                if (variant == "lost") continue
                if (variant == "spike") lo = hi = 101
                if (variant == "wrong" || variant == "missing" || variant == "timeout") status = variant
            }
            printf "{\"scenario\":\"keys\",\"metric\":\"%s\",\"round\":%d,\"lowerMs\":%d,\"upperMs\":%d,\"status\":\"%s\"}\n", metric, r, lo, hi, status
        }
    }' > "$work/$1"
}
check() {
    code=0
    "$work/compare" "${5:---compare}" "$work/$1" "$work/$2" > "$work/result" 2>&1 || code=$?
    if [ "$code" -ne "$3" ] || ! grep -Fq "$4" "$work/result"; then
        cat "$work/result" >&2
        echo "Unexpected $1 vs $2 exit $code, expected $3 and $4" >&2
        exit 1
    fi
}

for variant in base edge content before relative absolute short invalid one two ambiguous slow spike wrong missing timeout lost uncertain; do
    generate "$variant"
done
awk 'BEGIN {
    split("screen keys test macros lighting settings Fn_1 Fn_2 Fn_3 主层", names)
    for (r = 1; r <= 3; r++) for (i = 1; i <= 100; i++) for (j = 1; j <= 10; j++) {
        gsub(/_/, " ", names[j])
        t++
        for (m = 1; m <= (j <= 6 ? 2 : 1); m++)
            printf "{\"scenario\":\"%s\",\"metric\":\"%s\",\"round\":%d,\"lowerMs\":20,\"upperMs\":25,\"status\":\"ok\",\"phase\":\"hot\",\"eventMs\":%d}\n", names[j], (m == 1 ? "feedback" : "content"), r, t
    }
}' > "$work/navigation"
grep -v '"screen"' "$work/navigation" > "$work/no-screen"
grep -v '"screen","metric":"content"' "$work/navigation" > "$work/no-content"
grep -v '"Fn 2"' "$work/navigation" > "$work/no-layer"
sed '17s/"eventMs":11}/"eventMs":1}/' "$work/navigation" > "$work/duplicate"
sed '1601s/"eventMs":1001}/"eventMs":1}/' "$work/navigation" > "$work/repeat-round"
sed '1s/,"eventMs":1//' "$work/navigation" > "$work/no-time"
sed '1s/"eventMs":1}/"eventMs":-1}/' "$work/navigation" > "$work/bad-time"
sed '2s/"eventMs":1}/"eventMs":0.5}/' "$work/navigation" > "$work/unpaired"
check navigation navigation 0 "PASS" --navigation
for status in wrong timeout; do
    sed -n "1s/\"ok\"/\"$status\"/p" "$work/navigation" > "$work/partial"
    check navigation partial 1 "FAIL screen feedback $status" --navigation
    check partial partial 1 "FAIL screen feedback $status" --navigation
done
sed '1s/,"phase":"hot"//' "$work/navigation" > "$work/no-phase"
sed '2s/"hot"/"first"/' "$work/navigation" > "$work/first"
check no-phase navigation 2 "expected hot phase" --navigation
check navigation first 2 "expected hot phase" --navigation
check no-screen no-screen 2 "missing screen" --navigation
check no-content no-content 2 "missing screen content" --navigation
check no-layer no-layer 2 "missing Fn 2" --navigation
check navigation duplicate 2 "duplicate eventMs" --navigation
check navigation repeat-round 2 "duplicate eventMs" --navigation
check no-time navigation 2 "invalid eventMs" --navigation
check navigation bad-time 2 "invalid eventMs" --navigation
check navigation unpaired 2 "unpaired" --navigation
check edge edge 0 "p95=50.0...50.0 max=100.0...100.0 WITHIN"
check content content 0 "PASS"
check before relative 0 "PASS"
check base absolute 0 "PASS"
check base short 2 "requires rounds"
check base invalid 2 "line 1"
check base content 2 "metric mismatch"
check base one 0 "PASS"
check base two 1 "REGRESSION"
check base ambiguous 2 "possible regression"
check base slow 1 "p95=51.0...51.0"
check base spike 1 "max=101.0...101.0 OVER"
check base wrong 1 "wrong=1"
check base timeout 1 "timeout=1"
check base missing 2 "missing=1"
check base lost 2 "expected 100 samples"
check edge uncertain 2 "UNCERTAIN"
check base uncertain 1 "REGRESSION"
check missing base 2 "INCONCLUSIVE"
check slow base 0 "PASS"
: > "$work/empty"
check empty base 2 "empty"
echo "bad" > "$work/bad"
check base bad 2 "line 1"
"$work/compare" --summary "$work/slow" > "$work/a"
"$work/compare" --summary "$work/slow" > "$work/b"
grep -Fq "EXPLORATORY ONLY" "$work/a"
cmp "$work/a" "$work/b"
echo "Interaction comparison controls passed"
