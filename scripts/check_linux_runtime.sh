#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKER="${1:-$ROOT/bin/gouiaocr-ncnn-worker}"
MODEL_CONFIG="${2:-$ROOT/models/ppocrv6-tiny/config.json}"
LIB_DIR="$(cd "$(dirname "$WORKER")" && pwd)/lib"

[[ -x "$WORKER" ]] || { echo "[GouiaOCR] Worker missing or not executable: $WORKER" >&2; exit 1; }
[[ -s "$MODEL_CONFIG" ]] || { echo "[GouiaOCR] Model config missing: $MODEL_CONFIG" >&2; exit 1; }
command -v ldd >/dev/null 2>&1 || { echo "[GouiaOCR] ldd not available; cannot audit Linux runtime." >&2; exit 1; }

DEPS="$(LD_LIBRARY_PATH="$LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ldd "$WORKER" 2>&1)"
if grep -q 'not found' <<<"$DEPS"; then
  echo "[GouiaOCR] Missing runtime libraries:" >&2
  grep 'not found' <<<"$DEPS" >&2
  exit 1
fi

echo "[GouiaOCR] Dynamic dependencies resolved. Starting worker/model handshake..."
TMP_ERR="$(mktemp)"
trap 'rm -f "$TMP_ERR"' EXIT
set +e
MODEL_DIR="$(cd "$(dirname "$MODEL_CONFIG")" && pwd)"
MODEL_CONFIG_ABS="$(cd "$(dirname "$MODEL_CONFIG")" && pwd)/$(basename "$MODEL_CONFIG")"
OUTPUT="$(cd "$MODEL_DIR" && timeout 45s env LD_LIBRARY_PATH="$LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$WORKER" "$MODEL_CONFIG_ABS" </dev/null 2>"$TMP_ERR")"
RC=$?
set -e
FIRST_LINE="$(printf '%s\n' "$OUTPUT" | head -n 1)"
if [[ "$RC" -ne 0 ]] || ! grep -q '"ready"[[:space:]]*:[[:space:]]*true' <<<"$FIRST_LINE"; then
  echo "[GouiaOCR] Worker/model startup check failed (exit=$RC)." >&2
  [[ -n "$FIRST_LINE" ]] && echo "stdout: $FIRST_LINE" >&2
  [[ -s "$TMP_ERR" ]] && { echo "stderr:" >&2; tail -n 80 "$TMP_ERR" >&2; }
  exit 1
fi

echo "[GouiaOCR] Worker READY: $FIRST_LINE"
echo "[GouiaOCR] Portable runtime check passed (system glibc/loader still required)."
