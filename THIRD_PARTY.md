# Third-party components and model provenance

- `Avafly/PaddleOCR-ncnn-CPP`: upstream C++ implementation for PP-OCRv3/v4/v5/v6 on ncnn; fetched at build time, pinned to tag `v0.3.1`. License: MIT. Project: https://github.com/Avafly/PaddleOCR-ncnn-CPP
- `Tencent/ncnn`: neural network inference framework; fetched and built at tag `20261020` (overridable with `GOUIAOCR_NCNN_TAG`). License: BSD-3-Clause. Project: https://github.com/Tencent/ncnn
- OpenCV: image decoding and image operations; supplied by the system package manager. License: Apache-2.0 (current OpenCV 4.x releases).
- PP-OCRv6 Tiny ncnn detector/recognizer assets: fetched file-by-file from the Hugging Face repository `qefro/pp-OCRv5-6-ncnn` (default ref `main`, configurable with `GOUIAOCR_HF_REPO` / `GOUIAOCR_HF_REF`). The PP-OCRv6 Tiny CTC dictionary is fetched from the RapidOCR ModelScope model repository. Default SHA256 and dictionary-length checks are defined in `scripts/download_models.sh`; retain the source notices and model terms when redistributing weights.

GouiaOCR's Go wrapper and `native/worker.cpp` are distributed under this repository's MIT license. Runtime does not call Tesseract, pytesseract, Python, or ONNX Runtime.
