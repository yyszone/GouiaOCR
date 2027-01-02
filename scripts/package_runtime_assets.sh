#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="${GOUIAOCR_TARGET:?GOUIAOCR_TARGET is required, e.g. linux-amd64 or linux-arm32}"
WORKER="${GOUIAOCR_NATIVE_WORKER:-$ROOT/bin/gouiaocr-ncnn-worker}"
RUNTIME_DIR="${GOUIAOCR_NATIVE_RUNTIME_DIR:-$ROOT/bin/lib}"
MODEL_BUNDLE="${GOUIAOCR_MODEL_BUNDLE:-$ROOT/bin/gouiaocr-models.tar.gz}"
OUT_ROOT="$ROOT/dist/runtime/$TARGET"
OUT_DIR="$OUT_ROOT/bin"

[[ -s "$WORKER" ]] || { echo "[GouiaOCR] Missing target Worker: $WORKER" >&2; exit 1; }
[[ -s "$MODEL_BUNDLE" ]] || { echo "[GouiaOCR] Missing model bundle: $MODEL_BUNDLE (run make model-bundle)" >&2; exit 1; }
if [[ "$TARGET" == linux-* && ! -d "$RUNTIME_DIR" ]]; then
  echo "[GouiaOCR] Linux runtime directory not found: $RUNTIME_DIR" >&2
  echo "Provide NATIVE_RUNTIME_DIR containing the target architecture's OpenCV/ncnn/OpenMP dependencies." >&2
  exit 1
fi

rm -rf "$OUT_ROOT"
mkdir -p "$OUT_DIR"
cp "$WORKER" "$OUT_DIR/gouiaocr-ncnn-worker"
cp "$MODEL_BUNDLE" "$OUT_DIR/gouiaocr-models.tar.gz"
chmod 0755 "$OUT_DIR/gouiaocr-ncnn-worker"
# Runtime 版本：由 Makefile 传入同一 Git 提交的 UTC 时间
# Runtime 版本信息
RUNTIME_VERSION="${GOUIAOCR_RUNTIME_VERSION:-unknown}"
GIT_VERSION="${GOUIAOCR_GIT_VERSION:-unknown}"
GIT_COMMIT="${GOUIAOCR_GIT_COMMIT:-unknown}"
BUILD_TIME="${GOUIAOCR_BUILD_TIME:-unknown}"

printf '%s\n' "$RUNTIME_VERSION" > "$OUT_DIR/VERSION"

cat > "$OUT_DIR/BUILD_INFO.txt" <<INFO
GouiaOCR Runtime Build Information
Runtime-Version: $RUNTIME_VERSION
Git-Version: $GIT_VERSION
Git-Commit: $GIT_COMMIT
Build-Time: $BUILD_TIME
Platform: $TARGET
INFO

if [[ "$TARGET" == linux-* ]]; then
  mkdir -p "$OUT_DIR/lib"
  find "$RUNTIME_DIR" -maxdepth 1 -type f \( -name '*.so' -o -name '*.so.*' \) -exec cp -L -f {} "$OUT_DIR/lib/" \;
  chmod 0644 "$OUT_DIR/lib"/* 2>/dev/null || true
fi

# If packaging on the same architecture, fail before producing an archive when
# any worker dependency is still unresolved. Cross-target packages are audited
# on their destination device after transfer.
if [[ "$TARGET" == linux-* ]] && command -v ldd >/dev/null 2>&1; then
  HOST_ARCH="$(uname -m)"
  MATCH=0
  case "$TARGET:$HOST_ARCH" in
    linux-amd64:x86_64|linux-amd64:amd64|linux-arm64:aarch64|linux-arm64:arm64|linux-arm32:armv7l|linux-arm32:armv7*) MATCH=1 ;;
  esac
  if [[ "$MATCH" -eq 1 ]]; then
    DEPS="$(LD_LIBRARY_PATH="$OUT_DIR/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ldd "$OUT_DIR/gouiaocr-ncnn-worker" 2>&1 || true)"
    if grep -q 'not found' <<<"$DEPS"; then
      echo "[GouiaOCR] Runtime archive still has unresolved dependencies:" >&2
      grep 'not found' <<<"$DEPS" >&2
      exit 1
    fi
  fi
fi

cat > "$OUT_ROOT/README-OCR-RUNTIME.txt" <<TXT
GouiaOCR native runtime for $TARGET

Runtime-Version: $RUNTIME_VERSION
Git-Version: $GIT_VERSION
Git-Commit: $GIT_COMMIT
Build-Time: $BUILD_TIME
Platform: $TARGET

Version information:
  bin/VERSION
  bin/BUILD_INFO.txt

Extract this archive at the Gouia application root. It installs:
  bin/VERSION
  bin/BUILD_INFO.txt
  bin/gouiaocr-ncnn-worker
  bin/gouiaocr-models.tar.gz
  bin/lib/* (Linux private runtime dependencies)

No separate model-file copying or chmod command is required. The Go adapter
also repairs the worker executable bit on first launch when the filesystem
allows chmod. Linux still requires a compatible glibc and ELF loader.
TXT

if [[ "$TARGET" == linux-* ]]; then
  file "$OUT_DIR/gouiaocr-ncnn-worker" || true
  # Catch wrong-architecture runtime inputs on the packaging host when file is available.
  case "$TARGET" in
    linux-amd64) EXPECT='x86-64|x86_64' ;;
    linux-arm64) EXPECT='aarch64|ARM aarch64' ;;
    linux-arm32) EXPECT='ARM|arm' ;;
    *) EXPECT='' ;;
  esac
  if command -v file >/dev/null 2>&1 && [[ -n "$EXPECT" ]]; then
    if ! file "$OUT_DIR/gouiaocr-ncnn-worker" | grep -Eiq "$EXPECT"; then
      echo "[GouiaOCR] Worker architecture does not appear to match $TARGET." >&2
      exit 1
    fi
  fi
fi

mkdir -p "$ROOT/dist/runtime-packages"
ARCHIVE="$ROOT/dist/runtime-packages/gouiaocr-runtime-$TARGET.tar.gz"
tar -C "$OUT_ROOT" -czf "$ARCHIVE" .
echo "[GouiaOCR] Single-file Gouia runtime package: $ARCHIVE"
echo "[GouiaOCR] Extract it at the Gouia application root; do not copy individual files."
