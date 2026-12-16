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
