#!/bin/bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
    echo "Usage: $0 [PATH | --million]" >&2
    exit 2
fi

scan_root=${1:-$HOME}
repo=$(cd "$(dirname "$0")/.." && pwd -P)
cargo build --manifest-path "$repo/Cargo.toml" --release -p heft-cli
scratch=$(mktemp -d -t heft-benchmark)
trap 'chmod 700 "$scratch/tree/unreadable" 2>/dev/null || true; rm -rf "$scratch"' EXIT

runs=1
if [[ "$scan_root" == --million ]]; then
    scan_root="$scratch/tree"
    mkdir "$scan_root"
    "$repo/scripts/make-fixture.sh" "$scan_root" 1000000
    runs=2
fi

for ((run=1; run<=runs; run++)); do
    /usr/bin/time -l "$repo/target/release/heft-cli" scan "$scan_root" --json \
        > "$scratch/report.json" 2> "$scratch/time.txt"
    python3 - "$scratch/report.json" "$scratch/time.txt" "$run" <<'PY'
import json
import sys

with open(sys.argv[1]) as report:
    result = json.load(report)
with open(sys.argv[2]) as time:
    measurements = time.readlines()

wall = float(next(line for line in measurements if " real " in line).split()[0])
rss = int(next(line for line in measurements if "maximum resident set size" in line).split()[0])
print(f"Run {sys.argv[3]}: {result['files']:,} files, {result['entries']:,} entries, "
      f"{wall:.2f} s wall, {rss / 1024**2:.1f} MiB peak RSS, "
      f"{result['files_per_second']:,.0f} files/s during scan, "
      f"{result['unreadable_directories']:,} unreadable directories, "
      f"{len(result['issues']):,} total issues")
PY
done

if [[ -n ${HEFT_BENCHMARK_PROGRAM:-} ]]; then
    python3 "$repo/scripts/measure-app.py" "$HEFT_BENCHMARK_PROGRAM" "$scan_root" 1000000
fi
