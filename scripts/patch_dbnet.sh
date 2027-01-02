#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${GOUIAOCR_UPSTREAM_SRC:-$ROOT/native/upstream/src}"
UPSTREAM="$(dirname "$SRC")"
PATCH_DIR="$ROOT/scripts/patches"

[[ -d "$SRC" ]] || {
    echo "[GouiaOCR] DBNet source not found: $SRC" >&2
    exit 1
}

[[ -f "$PATCH_DIR/db_net.cpp.patch" ]] || {
    echo "[GouiaOCR] Missing db_net.cpp.patch" >&2
    exit 1
}

[[ -f "$PATCH_DIR/db_net.h.patch" ]] || {
    echo "[GouiaOCR] Missing db_net.h.patch" >&2
    exit 1
}

# Apply each patch independently. This also recovers safely if only one
# of the two files was patched before an interrupted build.
if ! grep -q 'GOUIAOCR_DBNET_CROSS_ARCH_DIAG' "$SRC/db_net.cpp"; then
    echo "[GouiaOCR] Applying DBNet implementation patch..."
    patch --batch --forward -p1 -d "$UPSTREAM" \
        < "$PATCH_DIR/db_net.cpp.patch"
else
    echo "[GouiaOCR] DBNet implementation patch already present"
fi

if ! grep -q 'min_input_short_side_{128}' "$SRC/db_net.h"; then
    echo "[GouiaOCR] Applying DBNet header patch..."
    patch --batch --forward -p1 -d "$UPSTREAM" \
        < "$PATCH_DIR/db_net.h.patch"
else
    echo "[GouiaOCR] DBNet header patch already present"
fi

# Fail early if the source is incomplete or an incompatible upstream
# version was checked out.
grep -q 'GOUIAOCR_DBNET_CROSS_ARCH_DIAG' "$SRC/db_net.cpp"
grep -q '\[DBNET_DIAG\]' "$SRC/db_net.cpp"
grep -q 'min_input_short_side_{128}' "$SRC/db_net.h"
grep -q 'float box_threshold' "$SRC/db_net.h"
grep -q 'bitmap_threshold' "$SRC/db_net.cpp"
grep -q 'resize_scale' "$SRC/db_net.cpp"

echo "[GouiaOCR] DBNet short-image adaptation and diagnostics verified."
