#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${GOUIAOCR_BIN:-$ROOT/dist/gouiaocr}"
IMAGE_DIR="${GOUIAOCR_IMAGE_DIR:-$ROOT/bench/images}"
THREADS_LIST="${GOUIAOCR_BENCH_THREADS:-1 2 4}"
OUT="${GOUIAOCR_BENCH_OUT:-$ROOT/bench/memory-results}"

[[ -x "$BIN" ]] || { echo "[GouiaOCR] Missing $BIN; run make build-go first." >&2; exit 1; }
[[ -d "$IMAGE_DIR" ]] || { echo "[GouiaOCR] Missing image directory: $IMAGE_DIR" >&2; exit 1; }
command -v ps >/dev/null || { echo "ps is required (procps)." >&2; exit 1; }
command -v pgrep >/dev/null || { echo "pgrep is required (procps)." >&2; exit 1; }
mkdir -p "$OUT"

count=$(find "$IMAGE_DIR" -maxdepth 1 -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' \) | wc -l | tr -d ' ')
(( count > 0 )) || { echo "No test images found." >&2; exit 1; }

for threads in $THREADS_LIST; do
  echo "========== memory benchmark: threads=$threads images=$count =========="
  log="$OUT/threads-${threads}.log"
  result="$OUT/threads-${threads}.jsonl"
  "$BIN" -dir "$IMAGE_DIR" -threads "$threads" -workers 1 -compat > /dev/null 2> "$OUT/warmup-${threads}.log"

  start=$(date +%s%N)
  "$BIN" -dir "$IMAGE_DIR" -threads "$threads" -workers 1 -compat > "$result" 2> "$log" &
  pid=$!
  peak_tree=0
  peak_one=0
  while kill -0 "$pid" 2>/dev/null; do
    # GouiaOCR is the Go parent and ncnn worker is its child. Sum both RSS
    # values at each sample so the report is not parent-only RSS.
    child_pids="$(pgrep -P "$pid" 2>/dev/null | paste -sd, - || true)"
    pids="$pid${child_pids:+,$child_pids}"
    read -r total largest < <(ps -o rss= -p "$pids" 2>/dev/null | awk '{s += $1; if ($1 > m) m = $1} END {print s+0, m+0}')
    (( total > peak_tree )) && peak_tree=$total
    (( largest > peak_one )) && peak_one=$largest
    sleep 0.02
  done
  if wait "$pid"; then status=0; else status=$?; fi
  end=$(date +%s%N)
  elapsed=$(awk -v s="$start" -v e="$end" 'BEGIN {printf "%.3f", (e-s)/1000000000}')
  summary=$(grep 'OCR summary:' "$log" | tail -1 || true)
  printf 'threads=%s images=%s elapsed_sec=%s sampled_peak_tree_rss_kb=%s sampled_largest_process_rss_kb=%s exit=%s\n' \
    "$threads" "$count" "$elapsed" "$peak_tree" "$peak_one" "$status"
  [[ -n "$summary" ]] && echo "$summary"
  [[ "$status" -eq 0 ]] || exit "$status"
done

echo "[GouiaOCR] Memory benchmark files: $OUT"
