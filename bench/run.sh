#!/bin/sh
# Usage: bench/run.sh [runs]   (builds ReleaseFast, prints best-of-N wall time per file)
cd "$(dirname "$0")/.." || exit 1
zig build -Doptimize=ReleaseFast || exit 1
runs=${1:-3}
for f in bench/*.pstc; do
    best=
    for _ in $(seq "$runs"); do
        s=$(date +%s.%N)
        out=$(./zig-out/bin/pastiche "$f" 2>&1) || { echo "$f: FAILED: $out"; continue 2; }
        t=$(echo "$(date +%s.%N) - $s" | bc)
        [ -z "$best" ] || [ "$(echo "$t < $best" | bc)" = 1 ] && best=$t
    done
    printf '%-16s %6.3fs  -> %s\n' "$(basename "$f")" "$best" "$out"
done
