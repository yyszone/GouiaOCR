#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${GOUIAOCR_UPSTREAM_SRC:-$ROOT/native/upstream/src}"
if [[ ! -d "$SRC" ]]; then
  echo "[GouiaOCR] Upstream source not found: $SRC" >&2
  exit 1
fi

python3 - "$SRC" <<'PYCODE'
from pathlib import Path
import sys
src = Path(sys.argv[1])

# Stream each detected crop through recognition instead of retaining every crop.
engine = src / 'ocr_engine.cpp'
s = engine.read_text(encoding='utf-8')
marker = 'GOUIAOCR_LOW_MEMORY_STREAMING'
if marker not in s:
    anchor = '    if (!det_net_ || !cls_net_ || !rec_net_)'
    run_pos = s.find('std::vector<OCRResult> OCREngine::Run(')
    pos = s.find(anchor, run_pos)
    if run_pos < 0 or pos < 0:
        raise SystemExit('[GouiaOCR] Cannot locate OCREngine::Run() insertion point')
    block = r'''    // GOUIAOCR_LOW_MEMORY_STREAMING
    // When angle classification is disabled (the PP-OCRv6 Tiny default),
    // process one crop at a time instead of retaining all crop cv::Mat objects.
    if (!config_.cls_config.enable)
    {
        if (!det_net_ || !rec_net_)
            return {};

        const double total_start = static_cast<double>(cv::getTickCount());
        const double det_start = static_cast<double>(cv::getTickCount());
        auto text_boxes = det_net_->Det(image);
        const double det_ms = (cv::getTickCount() - det_start) / cv::getTickFrequency() * 1000.0;

        std::vector<OCRResult> results;
        results.reserve(text_boxes.size());
        double rec_ms = 0.0;
        for (const auto &box : text_boxes)
        {
            cv::Mat crop = GetRotatedCropImage(image, box.points);
            OCRResult result{};
            result.box = box;
            result.angle = Angle{false, 0.0f};

            if (!crop.empty())
            {
                const double one_start = static_cast<double>(cv::getTickCount());
                result.line = rec_net_->RecOne(crop);
                rec_ms += (cv::getTickCount() - one_start) / cv::getTickFrequency() * 1000.0;
                crop.release();
            }
            results.emplace_back(std::move(result));
        }

        // Debug mode writes detection overlay only; retaining all crop images
        // for debug output would defeat the low-memory path.
        if (config_.is_save)
        {
            std::vector<cv::Mat> no_retained_crops;
            SaveResults(image, text_boxes, no_retained_crops, results);
        }
        const double total_ms = (cv::getTickCount() - total_start) / cv::getTickFrequency() * 1000.0;
        PLOGI.printf("det_time(%.2fms), rec_stream_time(%.2fms), total(%.2fms), crops(%zu), mode(low-memory)",
            det_ms, rec_ms, total_ms, text_boxes.size());
        return results;
    }

'''
    s = s[:pos] + block + s[pos:]
    engine.write_text(s, encoding='utf-8')
    print('[GouiaOCR] Patched OCREngine::Run for streaming crop recognition')
else:
    print('[GouiaOCR] Streaming crop patch already present')

# ncnn options: lower scratch memory and avoid retaining local inference pools.
for name in ('db_net.cpp', 'crnn_net.cpp', 'angle_net.cpp'):
    path = src / name
    s = path.read_text(encoding='utf-8')
    marker = 'GOUIAOCR_LOW_MEMORY_NCNN_OPTIONS'
    if marker not in s:
        needle = '    net_->opt.num_threads = config_.infer_threads;'
        if needle not in s:
            raise SystemExit(f'[GouiaOCR] Cannot find ncnn options anchor in {name}')
        replacement = needle + r'''
    // GOUIAOCR_LOW_MEMORY_NCNN_OPTIONS
    // These kernels/layouts can trade extra scratch memory for throughput.
    net_->opt.use_winograd_convolution = false;
    net_->opt.use_sgemm_convolution = false;
    net_->opt.use_packing_layout = false;
    net_->opt.use_local_pool_allocator = false;
    net_->opt.openmp_blocktime = 0;
'''
        s = s.replace(needle, replacement, 1)
        path.write_text(s, encoding='utf-8')
        print(f'[GouiaOCR] Applied low-memory ncnn options: {name}')
    else:
        print(f'[GouiaOCR] Low-memory ncnn options already present: {name}')

# Release the full-size padded image once it has been copied into an ncnn tensor.
path = src / 'db_net.cpp'
s = path.read_text(encoding='utf-8')

import re

# Locate DBNet preprocessing.
resize = re.search(
    r'ncnn::Mat\s+blob\s*=\s*ncnn::Mat::from_pixels_resize\s*\([\s\S]*?\);',
    s
)
if not resize:
    raise SystemExit('[GouiaOCR] Cannot find DBNet from_pixels_resize')

normalize = re.search(
    r'blob\.substract_mean_normalize\s*\(\s*mean_values_\s*,\s*norm_values_\s*\)\s*;',
    s[resize.end():]
)
if not normalize:
    raise SystemExit('[GouiaOCR] Cannot find DBNet normalization')

norm_pos = resize.end() + normalize.start()
region = s[resize.end():norm_pos]

if 'pad_image.release()' not in region:
    s = s[:norm_pos] + (
        '\n    pad_image.release(); // GOUIAOCR_RELEASE_PAD_IMAGE\n'
    ) + s[norm_pos:]
elif 'GOUIAOCR_RELEASE_PAD_IMAGE' not in s:
    s = s[:norm_pos] + (
        '    // GOUIAOCR_RELEASE_PAD_IMAGE: existing release verified.\n'
    ) + s[norm_pos:]

# Locate Extractor input.
extractor = re.search(
    r'ncnn::Extractor\s+ex\s*=\s*net_->create_extractor\s*\(\s*\)\s*;\s*'
    r'ex\.input\s*\(\s*"input"\s*,\s*blob\s*\)\s*;',
    s
)
if not extractor:
    raise SystemExit('[GouiaOCR] Cannot find DBNet extractor input')

out = re.search(r'ncnn::Mat\s+out\s*;', s[extractor.end():])
if not out:
    raise SystemExit('[GouiaOCR] Cannot find DBNet output tensor')

between = s[extractor.end():extractor.end() + out.start()]

if 'blob.release()' not in between:
    pos = extractor.end()
    s = s[:pos] + (
        '\n    blob.release(); // GOUIAOCR_RELEASE_BLOB\n'
    ) + s[pos:]
elif 'GOUIAOCR_RELEASE_BLOB' not in s:
    pos = extractor.end()
    s = s[:pos] + (
        '\n    // GOUIAOCR_RELEASE_BLOB: existing release verified.\n'
    ) + s[pos:]

path.write_text(s, encoding='utf-8')
print('[GouiaOCR] DBNet early-release operations verified')

# Same early input tensor release in recognizer.
path = src / 'crnn_net.cpp'
s = path.read_text(encoding='utf-8')
if 'GOUIAOCR_RELEASE_REC_BLOB' not in s:
    needle = '''    ncnn::Extractor ex = net_->create_extractor();
    ex.input("input", blob);
    ncnn::Mat out;'''
    repl = '''    ncnn::Extractor ex = net_->create_extractor();
    ex.input("input", blob);
    // GOUIAOCR_RELEASE_REC_BLOB: extractor keeps its reference.
    blob.release();
    ncnn::Mat out;'''
    if needle not in s:
        raise SystemExit('[GouiaOCR] Cannot find CRNN extractor anchor')
    s = s.replace(needle, repl, 1)
    path.write_text(s, encoding='utf-8')
    print('[GouiaOCR] Added early release of CRNN input tensor')
PYCODE

echo "[GouiaOCR] Low-memory native patches are ready. Rebuild with: make native && make build-go"
