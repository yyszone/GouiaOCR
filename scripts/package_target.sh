#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="${GOUIAOCR_TARGET:?GOUIAOCR_TARGET is required (linux-amd64/linux-arm64/linux-arm32/windows-amd64/windows-arm64)}"
GOOS_NAME="${GOUIAOCR_GOOS:?GOUIAOCR_GOOS is required}"
GO_BINARY="${GOUIAOCR_GO_BINARY:-$ROOT/dist/go/$TARGET/gouiaocr}"
WORKER="${GOUIAOCR_NATIVE_WORKER:-$ROOT/native/out/$TARGET/gouiaocr-ncnn-worker}"
RUNTIME_DIR="${GOUIAOCR_NATIVE_RUNTIME_DIR:-}"
MODEL_DIR="${GOUIAOCR_MODEL_DIR:-$ROOT/models/ppocrv6-tiny}"
MODEL_BUNDLE="${GOUIAOCR_MODEL_BUNDLE:-$ROOT/bin/gouiaocr-models.tar.gz}"

case "$GOOS_NAME" in
  windows)
    [[ "$GO_BINARY" == *.exe ]] || GO_BINARY="${GO_BINARY}.exe"
    [[ "$WORKER" == *.exe ]] || WORKER="${WORKER}.exe"
    APP_NAME="gouiaocr.exe"
    WORKER_NAME="gouiaocr-ncnn-worker.exe"
    ARCHIVE_EXT="zip"
    ;;
  linux)
    APP_NAME="gouiaocr"
    WORKER_NAME="gouiaocr-ncnn-worker"
    ARCHIVE_EXT="tar.gz"
    ;;
  *) echo "Unsupported GOUIAOCR_GOOS: $GOOS_NAME" >&2; exit 2 ;;
esac

for f in "$GO_BINARY" "$WORKER"; do
  if [[ ! -f "$f" ]]; then
    echo "[GouiaOCR] Required target binary missing: $f" >&2
    echo "Build the Go binary with make build-go-$TARGET and build the C++ ncnn worker for $TARGET first." >&2
    echo "Set GOUIAOCR_NATIVE_WORKER=/path/to/target-worker when packaging." >&2
    exit 1
  fi
done

if [[ ! -s "$MODEL_DIR/config.json" ]]; then
  echo "[GouiaOCR] Model config missing: $MODEL_DIR/config.json (run make models MODEL=<name>)" >&2
  exit 1
fi
if [[ ! -s "$MODEL_BUNDLE" ]]; then
  echo "[GouiaOCR] Universal model bundle missing: $MODEL_BUNDLE (run make model-bundle MODEL=<name>)" >&2
  exit 1
fi
MODEL_NAME="$(basename "$MODEL_DIR")"
OUT="$ROOT/dist/packages/$TARGET"
rm -rf "$OUT"
mkdir -p "$OUT/bin"
cp "$GO_BINARY" "$OUT/$APP_NAME"
cp "$WORKER" "$OUT/bin/$WORKER_NAME"
if [[ "$GOUIAOCR_GOOS" == linux ]]; then
  # Some copy/zip tools drop the executable bit. Restore it in the release tree.
  chmod 0755 "$OUT/bin/$WORKER_NAME"
fi
# Model files are architecture-independent: ship one identical bundle for every target.
cp "$MODEL_BUNDLE" "$OUT/bin/gouiaocr-models.tar.gz"
cp "$ROOT/README.md" "$ROOT/LICENSE" "$ROOT/NOTICE" "$OUT/"

if [[ "$GOOS_NAME" == linux ]]; then
  cat > "$OUT/run.sh" <<'RUNSH'
#!/usr/bin/env sh
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
export GOUIAOCR_WORKER="$HERE/bin/gouiaocr-ncnn-worker"
export GOUIAOCR_MODEL_ARCHIVE="$HERE/bin/gouiaocr-models.tar.gz"
if [ -d "$HERE/bin/lib" ]; then
  export LD_LIBRARY_PATH="$HERE/bin/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
exec "$HERE/gouiaocr" "$@"
RUNSH
  chmod +x "$OUT/run.sh"
else
  cat > "$OUT/run.bat" <<'RUNBAT'
@echo off
set GOUIAOCR_WORKER=%~dp0bin\gouiaocr-ncnn-worker.exe
set GOUIAOCR_MODEL_ARCHIVE=%~dp0bin\gouiaocr-models.tar.gz
%~dp0gouiaocr.exe %*
RUNBAT
fi

if [[ -n "$RUNTIME_DIR" && -d "$RUNTIME_DIR" ]]; then
  if [[ "$GOOS_NAME" == windows ]]; then
    # Windows loader searches the worker executable directory for dependent DLLs.
    find "$RUNTIME_DIR" -maxdepth 1 -type f \( -iname '*.dll' \) -exec cp -f {} "$OUT/bin/" \;
  else
    mkdir -p "$OUT/bin/lib"
    find "$RUNTIME_DIR" -maxdepth 1 -type f \( -name '*.so' -o -name '*.so.*' \) -exec cp -L {} "$OUT/bin/lib/" \;
  fi
elif [[ "$GOOS_NAME" == linux && "$TARGET" == linux-amd64 && -d "$ROOT/bin/lib" ]]; then
  mkdir -p "$OUT/bin/lib"
  cp -a "$ROOT/bin/lib/." "$OUT/bin/lib/"
fi

# If the package target matches this build host, verify the bundled shared
# libraries and perform a real READY handshake with the packaged model.
if [[ "$GOOS_NAME" == linux ]]; then
  HOST_ARCH="$(uname -m)"
  MATCH=0
  case "$TARGET:$HOST_ARCH" in
    linux-amd64:x86_64|linux-amd64:amd64|linux-arm64:aarch64|linux-arm64:arm64|linux-arm32:armv7l|linux-arm32:armv7*) MATCH=1 ;;
  esac
  if [[ "$MATCH" -eq 1 ]]; then
    bash "$ROOT/scripts/check_linux_runtime.sh" "$OUT/bin/$WORKER_NAME" "$MODEL_DIR/config.json"
  else
    echo "[GouiaOCR] Cross-target Linux package: runtime handshake skipped on host ($HOST_ARCH)."
  fi
fi

mkdir -p "$ROOT/dist/packages"
if [[ "$GOOS_NAME" == windows ]]; then
  command -v zip >/dev/null || { echo 'zip command missing (sudo apt install zip)' >&2; exit 1; }
  (cd "$ROOT/dist/packages" && zip -qr "gouiaocr-$TARGET.zip" "$TARGET")
  echo "[GouiaOCR] Package: $ROOT/dist/packages/gouiaocr-$TARGET.zip"
else
  tar -C "$ROOT/dist/packages" -czf "$ROOT/dist/packages/gouiaocr-$TARGET.tar.gz" "$TARGET"
  echo "[GouiaOCR] Package: $ROOT/dist/packages/gouiaocr-$TARGET.tar.gz"
fi
