# GouiaOCR v1.3.3

- `resolveModelConfigPath` now validates the whole model set before accepting a nearby config.json. A source-only/incomplete config no longer shadows `gouiaocr-models.tar.gz`.
- The native engine repairs Unix execute bits before starting the worker.
- `package_target.sh` explicitly marks Linux workers executable in the staged release.
- Added `scripts/package_runtime_assets.sh` to create one archive rooted at `bin/`, containing the platform-specific worker, its private runtime libraries, and the architecture-independent model bundle.
- Added `make runtime-linux-amd64`, `make runtime-linux-arm64`, and `make runtime-linux-arm32`. ARM32 auto-build runs on an actual ARMv7 Linux host; cross-package mode requires an ARM32 worker and runtime directory.
- Existing `make bench-model-bundle` and `make bench-bundle` remain available.

Important: this does not magically cross-compile OpenCV/ncnn for ARM32 from an amd64 host. ARM32 needs a matching C++ toolchain/sysroot or an actual ARMv7 build host.
