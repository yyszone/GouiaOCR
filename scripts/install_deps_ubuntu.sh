#!/usr/bin/env bash
set -euo pipefail
if ! command -v apt-get >/dev/null 2>&1; then
  echo "This helper currently supports Debian/Ubuntu apt systems." >&2
  exit 1
fi
SUDO=()
if [[ "$(id -u)" -ne 0 ]]; then SUDO=(sudo); fi
"${SUDO[@]}" apt-get update
"${SUDO[@]}" apt-get install -y \
  build-essential cmake git curl ca-certificates pkg-config \
  libopencv-dev libomp-dev perl

echo "[GouiaOCR] Build tools and OpenCV installed. ncnn will be downloaded/built by make native."
