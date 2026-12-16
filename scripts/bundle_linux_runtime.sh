#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKER="${1:-$ROOT/bin/gouiaocr-ncnn-worker}"
DEST="${2:-$ROOT/bin/lib}"

[[ -f "$WORKER" ]] || { echo "[GouiaOCR] Worker not found: $WORKER" >&2; exit 1; }
command -v ldd >/dev/null 2>&1 || { echo "[GouiaOCR] ldd is required on the build host." >&2; exit 1; }
command -v readlink >/dev/null 2>&1 || { echo "[GouiaOCR] readlink is required." >&2; exit 1; }

mkdir -p "$DEST"
# Include ncnn's build-tree libraries while scanning; previously copied files
# in DEST take precedence over distro locations.
SEARCH_PATH="$DEST:$ROOT/native/deps/install/lib:${LD_LIBRARY_PATH:-}"
DEPENDENCIES="$(LD_LIBRARY_PATH="$SEARCH_PATH" ldd "$WORKER" 2>&1)" || {
  printf '%s\n' "$DEPENDENCIES" >&2
  echo "[GouiaOCR] Failed to inspect worker dependencies." >&2
  exit 1
}

if grep -q 'not found' <<<"$DEPENDENCIES"; then
  echo "[GouiaOCR] Worker has unresolved dependencies before bundling:" >&2
  grep 'not found' <<<"$DEPENDENCIES" >&2
  echo "Check native/deps/install and the host OpenCV development/runtime packages." >&2
  exit 1
fi

is_glibc_runtime() {
  case "$1" in
    linux-vdso*|ld-linux*.so*|libc.so.*|libm.so.*|libpthread.so.*|libdl.so.*|librt.so.*|libresolv.so.*|libutil.so.*|libanl.so.*|libnss_*.so.*|libthread_db.so.*|libmvec.so.*|libBrokenLocale.so.*|libSegFault.so.*|libmemusage.so.*|libpcprofile.so.*)
      return 0 ;;
    *) return 1 ;;
  esac
}

copied=0
while IFS= read -r line; do
  # ldd dependency form: libfoo.so => /path/to/libfoo.so (0x...)
  if [[ "$line" =~ ^[[:space:]]*([^[:space:]]+)[[:space:]]+\=\>[[:space:]]+([^[:space:]]+) ]]; then
    soname="${BASH_REMATCH[1]}"
    resolved="${BASH_REMATCH[2]}"
  else
    # The ELF interpreter is reported without `=>`; it is intentionally not bundled.
    continue
  fi

  is_glibc_runtime "$soname" && continue
  [[ -f "$resolved" ]] || continue
  real="$(readlink -f "$resolved")"
  [[ -f "$real" ]] || { echo "[GouiaOCR] Cannot resolve $resolved" >&2; exit 1; }

  # Keep the exact SONAME expected by DT_NEEDED, even when the source is a symlink.
  # Avoid install's same-file error when this script is run repeatedly.
  target="$DEST/$soname"
  target_real="$(readlink -f "$target" 2>/dev/null || true)"
  if [[ "$real" != "$target_real" ]]; then
    install -m 755 "$real" "$target"
    copied=$((copied + 1))
  fi
done <<<"$DEPENDENCIES"

# Verify the worker resolves using only the private bundle plus the host's
# non-bundled base runtime (principally glibc and the ELF loader).
VERIFY="$(LD_LIBRARY_PATH="$DEST" ldd "$WORKER" 2>&1)" || {
  printf '%s\n' "$VERIFY" >&2
  exit 1
}
if grep -q 'not found' <<<"$VERIFY"; then
  echo "[GouiaOCR] Runtime bundle is incomplete:" >&2
  grep 'not found' <<<"$VERIFY" >&2
  exit 1
fi

size="$(du -sh "$DEST" | awk '{print $1}')"
echo "[GouiaOCR] Bundled $copied shared libraries into $DEST (total $size)."
echo "[GouiaOCR] glibc and the ELF loader remain system requirements; they are not copied."

if command -v strings >/dev/null 2>&1; then
  max_glibc=""
  for f in "$WORKER" "$DEST"/*; do
    [[ -f "$f" ]] || continue
    version="$(strings "$f" 2>/dev/null | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/^GLIBC_//' | sort -Vu | tail -n 1 || true)"
    if [[ -n "$version" ]] && { [[ -z "$max_glibc" ]] || [[ "$(printf '%s\n%s\n' "$max_glibc" "$version" | sort -V | tail -n 1)" == "$version" ]]; }; then
      max_glibc="$version"
    fi
  done
  [[ -n "$max_glibc" ]] && echo "[GouiaOCR] Approximate minimum GLIBC symbol version required: $max_glibc"
fi
