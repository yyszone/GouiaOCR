#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NATIVE="$ROOT/native"
DEPS="$NATIVE/deps/install"
NCNN_SRC="$NATIVE/ncnn"
UPSTREAM="$NATIVE/upstream"
JOBS="${GOUIAOCR_JOBS:-2}"
NCNN_TAG="${GOUIAOCR_NCNN_TAG:-20261020}"
UPSTREAM_TAG="${GOUIAOCR_NCNN_OCR_TAG:-v0.3.1}"

command -v cmake >/dev/null || { echo "cmake missing; run make deps" >&2; exit 1; }
command -v c++ >/dev/null || { echo "C++ compiler missing; run make deps" >&2; exit 1; }
if ! pkg-config --exists opencv4; then
  echo "OpenCV development package missing; run make deps (libopencv-dev)." >&2
  exit 1
fi
OPENCV_VERSION="$(pkg-config --modversion opencv4)"
echo "[GouiaOCR] OpenCV detected: ${OPENCV_VERSION}; enabling compatibility for distro OpenCV headers."

"$ROOT/scripts/clone_github.sh" https://github.com/Tencent/ncnn.git "$NCNN_SRC" "$NCNN_TAG"
"$ROOT/scripts/clone_github.sh" https://github.com/Avafly/PaddleOCR-ncnn-CPP.git "$UPSTREAM" "$UPSTREAM_TAG"

# Upstream v0.3.1 unconditionally includes matx.inl.hpp. Ubuntu 22.04/24.04
# OpenCV packages may keep Matx inline definitions inside matx.hpp and omit the
# separate header. Guard the optional include instead of forcing an OpenCV rebuild.
SRC="$UPSTREAM/src"
GOUIAOCR_UPSTREAM_SRC="$SRC" bash "$ROOT/scripts/patch_opencv_compat.sh"
GOUIAOCR_UPSTREAM_SRC="$SRC" bash "$ROOT/scripts/patch_memory_mode.sh"
GOUIAOCR_UPSTREAM_SRC="$SRC" bash "$ROOT/scripts/patch_performance_memory.sh"
GOUIAOCR_UPSTREAM_SRC="$SRC" bash "$ROOT/scripts/patch_dbnet.sh"

# Verify the expected DBNet implementation before starting compilation.
grep -q 'GOUIAOCR_DBNET_CROSS_ARCH_DIAG' "$SRC/db_net.cpp"
grep -q 'min_input_short_side_{128}' "$SRC/db_net.h"

if [[ ! -f "$DEPS/lib/cmake/ncnn/ncnnConfig.cmake" && ! -f "$DEPS/lib/cmake/ncnn/ncnn-config.cmake" ]]; then
  echo "[GouiaOCR] Building ncnn $NCNN_TAG (CPU + OpenMP, Vulkan disabled)..."
  cmake -S "$NCNN_SRC" -B "$NCNN_SRC/build-gouia" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$DEPS" \
    -DNCNN_VULKAN=OFF \
    -DNCNN_BUILD_TOOLS=OFF \
    -DNCNN_BUILD_EXAMPLES=OFF \
    -DNCNN_BUILD_BENCHMARK=OFF \
    -DNCNN_BUILD_TESTS=OFF \
    -DNCNN_OPENMP=ON
  cmake --build "$NCNN_SRC/build-gouia" --parallel "$JOBS"
  cmake --install "$NCNN_SRC/build-gouia"
fi

# The orientation classifier consumes RAM and is not required for the speed-first baseline.
# Skip loading its network entirely when cls.enable=false.
ANGLE_CPP="$UPSTREAM/src/angle_net.cpp"
if ! grep -q 'GOUIAOCR_DISABLE_CLS_FASTPATH' "$ANGLE_CPP"; then
  perl -0pi -e 's/config_ = config;\n/config_ = config;\n    \/\/ GOUIAOCR_DISABLE_CLS_FASTPATH\n    if (!config_.enable) { net_.reset(); return true; }\n/' "$ANGLE_CPP"
fi

WORKER="$ROOT/native/worker.cpp"
cat > "$UPSTREAM/CMakeLists.txt" <<CMAKE
cmake_minimum_required(VERSION 3.20)
project(GouiaOCRNcnnWorker LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
find_package(OpenCV REQUIRED COMPONENTS core imgproc imgcodecs)
find_package(OpenMP REQUIRED)
find_package(ncnn REQUIRED)
set(SOURCES
  ${SRC}/db_net.cpp
  ${SRC}/angle_net.cpp
  ${SRC}/crnn_net.cpp
  ${SRC}/ocr_engine.cpp
  ${SRC}/utils.cpp
  ${SRC}/3rdparty/clipper2/clipper.engine.cpp
  ${SRC}/3rdparty/clipper2/clipper.offset.cpp
  ${SRC}/3rdparty/clipper2/clipper.rectclip.cpp
  ${WORKER}
)
add_executable(gouiaocr-ncnn-worker \${SOURCES})
target_include_directories(gouiaocr-ncnn-worker PRIVATE
  ${SRC}
  ${SRC}/3rdparty
  \${OpenCV_INCLUDE_DIRS}
)
target_link_libraries(gouiaocr-ncnn-worker PRIVATE \${OpenCV_LIBS} ncnn OpenMP::OpenMP_CXX)
target_compile_options(gouiaocr-ncnn-worker PRIVATE -O3)
set_target_properties(gouiaocr-ncnn-worker PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${ROOT}/bin"
  BUILD_RPATH "\$ORIGIN/lib"
  INSTALL_RPATH "\$ORIGIN/lib"
  BUILD_WITH_INSTALL_RPATH TRUE
)
CMAKE

cmake -S "$UPSTREAM" -B "$UPSTREAM/build-gouia" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_PREFIX_PATH="$DEPS"
cmake --build "$UPSTREAM/build-gouia" --target gouiaocr-ncnn-worker --parallel "$JOBS"

# Ensure the diagnostic code was compiled into this architecture's worker.
if ! grep -aFq '[DBNET_DIAG]' "$ROOT/bin/gouiaocr-ncnn-worker"; then
  echo "[GouiaOCR] ERROR: DBNET_DIAG missing from compiled worker." >&2
  exit 1
fi
echo "[GouiaOCR] Worker DBNet diagnostic marker verified."

# Bundle the complete non-glibc shared-library dependency closure. This includes
# OpenCV and its codec/transitive libraries, ncnn, OpenMP, libstdc++ and libgcc.
# glibc and the ELF loader remain system requirements and are deliberately not copied.
mkdir -p "$ROOT/bin/lib"
LD_LIBRARY_PATH="$ROOT/bin/lib:$DEPS/lib:${LD_LIBRARY_PATH:-}" \
  bash "$ROOT/scripts/bundle_linux_runtime.sh" "$ROOT/bin/gouiaocr-ncnn-worker" "$ROOT/bin/lib"

echo "[GouiaOCR] Native worker built and runtime bundled: $ROOT/bin/gouiaocr-ncnn-worker"
