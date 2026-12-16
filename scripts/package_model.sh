#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODEL_DIR="${1:-$ROOT/models/ppocrv6-tiny}"
OUTPUT="${2:-$ROOT/bin/gouiaocr-models.tar.gz}"

required=(config.json det.param det.bin rec.param rec.bin dict.txt)
for file in "${required[@]}"; do
  if [[ ! -s "$MODEL_DIR/$file" ]]; then
    echo "[GouiaOCR] Required model file missing: $MODEL_DIR/$file" >&2
    echo "Run: make models MODEL=$(basename "$MODEL_DIR")" >&2
    exit 1
  fi
done

mkdir -p "$(dirname "$OUTPUT")"
case "$OUTPUT" in
  /*) ;;
  *) OUTPUT="$ROOT/$OUTPUT" ;;
esac
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
for file in "${required[@]}"; do cp "$MODEL_DIR/$file" "$TMP/$file"; done

# Include optional classifier assets when present; this also keeps future configs portable.
for file in cls.param cls.bin; do
  [[ ! -s "$MODEL_DIR/$file" ]] || cp "$MODEL_DIR/$file" "$TMP/$file"
done

(
  cd "$TMP"
  sha256sum "${required[@]}" $(for f in cls.param cls.bin; do [[ ! -f "$f" ]] || printf '%s ' "$f"; done) > manifest.sha256
  tar -cf - config.json det.param det.bin rec.param rec.bin dict.txt $(for f in cls.param cls.bin; do [[ ! -f "$f" ]] || printf '%s ' "$f"; done) manifest.sha256 | gzip -n > "$OUTPUT"
)

SIZE="$(du -h "$OUTPUT" | awk '{print $1}')"
echo "[GouiaOCR] Universal model bundle created: $OUTPUT ($SIZE)"
echo "[GouiaOCR] Same file can be copied to Linux/Windows amd64, arm64 and ARM32 packages."
