#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${GOUIAOCR_BIN:-$ROOT/dist/gouiaocr}"
IMAGE_DIR="${GOUIAOCR_IMAGE_DIR:-$ROOT/bench/images}"
THREADS="${GOUIAOCR_THREADS:-1}"
RESULTS="$ROOT/bench/results"
mkdir -p "$RESULTS"

if [[ ! -x "$BIN" ]]; then
  echo "[GouiaOCR] Executable not found: $BIN (run make build first)." >&2
  exit 1
fi
if [[ ! -d "$IMAGE_DIR" ]]; then
  echo "[GouiaOCR] Image directory not found: $IMAGE_DIR" >&2
  exit 1
fi
if ! command -v /usr/bin/time >/dev/null 2>&1; then
  echo "[GouiaOCR] GNU time is required: sudo apt install time" >&2
  exit 1
fi

count="$(find "$IMAGE_DIR" -maxdepth 1 -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' \) | wc -l | tr -d ' ')"
if [[ "$count" -eq 0 ]]; then
  echo "[GouiaOCR] No png/jpg/jpeg files found in $IMAGE_DIR" >&2
  exit 1
fi

echo "[GouiaOCR] Images: $count | Threads: $THREADS | Warm-up: 1 | Measured: 3"
"$BIN" -dir "$IMAGE_DIR" -threads "$THREADS" -workers 1 -compat \
  > "$RESULTS/warmup.jsonl" 2> "$RESULTS/warmup.log"

for run in 1 2 3; do
  echo "[GouiaOCR] Benchmark run $run/3"
  /usr/bin/time -f 'elapsed_sec=%e\ncpu_percent=%P\nmax_rss_kb=%M\nuser_sec=%U\nsystem_sec=%S' \
    "$BIN" -dir "$IMAGE_DIR" -threads "$THREADS" -workers 1 -compat \
    > "$RESULTS/run-${run}.jsonl" \
    2> "$RESULTS/run-${run}.time.txt"
  cat "$RESULTS/run-${run}.time.txt"
done

echo "[GouiaOCR] Results written to: $RESULTS"
echo "[GouiaOCR] Compare elapsed_sec and max_rss_kb; count the worker process as part of GouiaOCR."
