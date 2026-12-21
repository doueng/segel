#!/usr/bin/env bash
# Proves the compositor DST in src/sim_harness.zig catches real regressions:
# each test/sim_mutants/T*.diff is a landed fix, and with it reverted in a
# scratch copy the sim-test must fail on an invariant, not pass or break.
# Usage: test/sim_mutate.sh [ZIG]
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
zig=${1:-${ZIG:-zig}}
status=0
for m in "$root"/test/sim_mutants/T*.diff; do
    name=$(basename "$m" .diff)
    scratch=$(mktemp -d)
    (cd "$root" && tar --exclude=./.zig-cache --exclude=./zig-out --exclude=./.jj --exclude=./.git -cf - .) | tar -C "$scratch" -xf -
    patch -s -R -p1 -d "$scratch" < "$m"
    # The shared cache keeps each mutant to an incremental rebuild.
    if (cd "$scratch" && "$zig" build sim-test --cache-dir "$root/.zig-cache" > "$scratch/log" 2>&1); then
        echo "MISSED $name: sim-test passed with the fix reverted"
        status=1
    elif v=$(grep -o 'violated [a-z_]*' "$scratch/log" | head -1) && [ -n "$v" ]; then
        echo "caught $name: $v"
    else
        echo "BROKEN $name: sim-test failed without an invariant violation"
        tail -20 "$scratch/log"
        status=1
    fi
    rm -rf "$scratch"
done
exit $status
