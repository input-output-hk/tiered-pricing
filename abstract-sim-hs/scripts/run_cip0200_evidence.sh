#!/usr/bin/env bash
# CIP-0200 evidence for the recommended construction.
#
# Two paired sets, 2,000 slots each, independent random streams:
#   headlines: seeds 0-9 at the five headline loads (flat fee, the
#              recommended construction, refund bridge, historical mempool checks)
#   thousand:  seeds 0-999 at low and severe-congestion load (the same arms
#              plus the 4-step buffer)
#
# Headline jobs are single seeds and are queued first; thousand-seed jobs are
# 10-seed batches. --jobs run at a time (default 30). Afterwards
# compare_cip0200_evidence.py writes the evidence record. Refuses to overwrite an
# existing output directory.
#
# usage: ./scripts/run_cip0200_evidence.sh [--out DIR] [--jobs N]
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd -- "$script_dir/.." && pwd)"
out_dir="sweep-results/cip-0200-evidence"
jobs=30

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out_dir="$2"; shift 2 ;;
    --jobs) jobs="$2"; shift 2 ;;
    *) echo "usage: $0 [--out DIR] [--jobs N]" >&2; exit 2 ;;
  esac
done

cd "$project_dir"
if [[ -e "$out_dir" ]]; then
  echo "error: refusing to overwrite existing output directory: $out_dir" >&2
  exit 2
fi

stack build
EXE="$(stack path --local-install-root)/bin/abstract-sim-hs-exe"
mkdir -p "$out_dir"

{
  for seed in $(seq 0 9); do
    for load in launch-day eb-capacity-stress severe-congestion mid-load low; do
      echo "headlines $load $seed 1"
    done
  done
  for start in $(seq 0 10 990); do
    for load in low severe-congestion; do
      echo "thousand $load $start 10"
    done
  done
} > "$out_dir/jobs.txt"

run_job() {
  local set=$1 load=$2 start=$3 seeds=$4 batch out
  batch=$(printf %04d "$start")
  out="$OUT_DIR/$set/$load/batch-$batch"
  mkdir -p "$OUT_DIR/$set/$load"
  if [[ $load == low ]]; then
    load_args=(--load low)
  else
    load_args=(--load-profile "config/loads/$load.json")
  fi
  "$EXE" sweep "config/sweeps/cip-0200-evidence-$set.json" --seed-start "$start" --seeds "$seeds" \
    --slots 2000 --summary-only "${load_args[@]}" --out "$out" > "$out.log" 2>&1 \
    || echo "FAILED $set $load $start"
}
export -f run_job
export EXE OUT_DIR="$out_dir"
xargs -P "$jobs" -L 1 bash -c 'run_job "$@"' _ < "$out_dir/jobs.txt"

python3 scripts/compare_cip0200_evidence.py --root "$out_dir" --simulator "$EXE"
