# Patch notes

## v1.3.0

- Added a checked-in default `models/ppocrv6-tiny/config.json`; model downloads no longer leave the source tree without its required runtime config.
- Model downloader supports independent version directories via `MODEL` / `GOUIAOCR_MODEL_NAME`, configurable HF filenames, SHA256 values and Tiny dictionary class counts.
- Added `make model-check`, `make model-info`, and model selection propagation to run/package/benchmark targets.
- Added Go `ocr.NewDefault`, `RecognizeText`, `RecognizeFileText`, and seekable `RecognizeReader` APIs.
- HTTP multipart upload now passes the seekable multipart file directly to the OCR engine instead of reading a second full image copy into Go memory.
- Added a public Gouia adapter package that owns one long-lived Engine, supports bytes/files/readers/text, and closes it at shutdown; adapter calls now return `ErrClosed` instead of panicking after nil/uninitialized use.
- Batch/single benchmark memory comparison now chooses PSS for all runs only when all process-tree samples support it; otherwise all comparisons use RSS. PSS/RSS raw sample values are both retained in the report.
- Reworked README into a Chinese quick-start, integration, model-versioning, benchmark, and Git commit guide.
- Expanded `.gitignore` for model weights, native dependencies/build outputs, Python venv/cache, private benchmark images/ground truth, and generated reports.
- Added `make bench-setup`; benchmark targets automatically use `.venv/bin/python` when available, so users do not need to activate the virtual environment manually.
- Simplified the Gouia integration guide to use the included `adapter` package and added `RecognizeReader`.
- Added nil-engine/context guards and reader validation tests to make embedding APIs fail predictably instead of panicking.
- Single-image benchmark report now records the one memory metric used for both engines; PSS/RSS fallback is selected consistently across all measured runs.
- Model downloader accepts optional SHA256 validation for `.param` files as well as the default weight/dictionary checks.

## Existing behavior retained

- PP-OCRv6 Tiny + ncnn CPU inference; no Tesseract/pytesseract/ONNX Runtime/Python dependency at runtime.
- One persistent native worker per Engine.
- Low-memory region-by-region recognition, mapped model weights, reduced JPEG decode, direct CRNN tensor decode, and zero-padding no-clone path.
- Legacy-compatible `regions` + `allText` output.

## v1.3.1 - portable Linux runtime bundle

- Linux native builds now collect the complete non-glibc `ldd` dependency closure into `bin/lib/`, including OpenCV codecs/transitive libraries, ncnn, OpenMP and C++ runtime libraries.
- The Worker is linked with `$ORIGIN/lib` RUNPATH; the Go launcher also sets `LD_LIBRARY_PATH` from the Worker-adjacent `lib` directory.
- Linux packages include the private runtime directory and run a dependency + model READY smoke test when the package target matches the build host architecture.
- glibc and the ELF loader are deliberately not bundled. The target must provide a compatible glibc; build on an older supported Linux baseline for wider compatibility.
- Worker stderr is retained in a bounded buffer: ncnn compatibility warnings stay out of normal logs, but startup failures include the actual loader/worker stderr and exit status.
- Added `make bench-bundle` to compare system-shared-library and private `bin/lib` execution with identical worker bytes, model and images, reporting median wall time, CPU, process-tree PSS/RSS and output equality.

## v1.3.2 — Universal model bundle

- Added `make model-bundle`, which packs PP-OCRv6 Tiny config, detector/recognizer weights, dictionary and SHA256 manifest into `bin/gouiaocr-models.tar.gz`.
- The model archive is architecture-independent and is copied unchanged into Linux/Windows amd64, arm64 and Linux ARM32 package layouts.
- Release packages now carry one model archive in `bin/` instead of six individual model files under `models/`.
- The Go engine automatically extracts the archive on first launch into the per-user cache, verifies SHA256 checksums and reuses the cache on later launches. The application install folder can remain read-only.
- Added safe extraction checks (flat allowlist, path traversal rejection, per-file/total size limits) and Go tests for extraction/cache reuse.
- Runtime config is written to the OS temporary directory so a read-only model/install directory is supported.
