#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${GOUIAOCR_UPSTREAM_SRC:-$ROOT/native/upstream/src}"

if [[ ! -d "$SRC" ]]; then
  echo "[GouiaOCR] Upstream source not found: $SRC" >&2
  exit 1
fi

patched=0
while IFS= read -r -d '' file; do
  if grep -qE '^[[:space:]]*#include[[:space:]]*[<"]opencv2/core/matx\.inl\.hpp[>"]' "$file"; then
    if ! grep -q 'GOUIAOCR_OPENCV_MATX_COMPAT' "$file"; then
      perl -0pi -e 's{^[\t ]*\#include[\t ]*[<"]opencv2/core/matx\.inl\.hpp[>"][\t ]*$}{#if defined(__has_include)\n#  if __has_include(<opencv2/core/matx.inl.hpp>)\n#    include <opencv2/core/matx.inl.hpp>\n#  endif\n#endif\n// GOUIAOCR_OPENCV_MATX_COMPAT}mg' "$file"
      patched=$((patched + 1))
    fi
  fi
done < <(find "$SRC" -type f \( -name '*.cpp' -o -name '*.h' -o -name '*.hpp' \) -print0)

if (( patched > 0 )); then
  echo "[GouiaOCR] Applied OpenCV matx compatibility patch to $patched source file(s)."
else
  echo "[GouiaOCR] OpenCV matx compatibility patch already applied or not required."
fi
