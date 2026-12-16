#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${GOUIAOCR_UPSTREAM_SRC:-$ROOT/native/upstream/src}"
UPSTREAM="$(dirname "$SRC")"
[[ -d "$SRC" ]] || { echo "[GouiaOCR] Upstream source not found: $SRC" >&2; exit 1; }
python3 - "$SRC" "$UPSTREAM" <<'PYCODE'
from pathlib import Path
import sys
src = Path(sys.argv[1])
upstream = Path(sys.argv[2])

# CRNN: avoid duplicating the complete model output tensor into std::vector<float>.
h = src / 'crnn_net.h'
s = h.read_text(encoding='utf-8')
if 'TextLine RecOne(const cv::Mat &text_image) const;' not in s:
    s = s.replace('    std::vector<TextLine> Rec(const std::vector<cv::Mat> &text_images) const;\n',
                  '    std::vector<TextLine> Rec(const std::vector<cv::Mat> &text_images) const;\n    TextLine RecOne(const cv::Mat &text_image) const;\n', 1)
s = s.replace('TextLine Score2TextLine(const std::vector<float> &scores, const int rows, const int cols) const;',
              'TextLine Score2TextLine(const float *scores, const int rows, const int cols) const;')
h.write_text(s, encoding='utf-8')

p = src / 'crnn_net.cpp'
s = p.read_text(encoding='utf-8')
old = '''    float *arr = reinterpret_cast<float *>(out.data);
    std::vector<float> scores(arr, arr + out.h * out.w);

    return Score2TextLine(scores, out.h, out.w);
'''
new = '''    // GOUIAOCR_NO_SCORE_TENSOR_COPY: decode directly from ncnn output memory.
    const float *scores = reinterpret_cast<const float *>(out.data);
    return Score2TextLine(scores, out.h, out.w);
'''
if old in s:
    s = s.replace(old, new, 1)
if 'TextLine CRNNNet::RecOne(const cv::Mat &text_image) const' not in s:
    anchor = 'std::vector<TextLine> CRNNNet::Rec(const std::vector<cv::Mat> &text_images) const\n'
    pos = s.find(anchor)
    if pos < 0:
        raise SystemExit('cannot find CRNN Rec(vector) to insert RecOne')
    s = s[:pos] + '''TextLine CRNNNet::RecOne(const cv::Mat &text_image) const
{
    return Rec(text_image);
}

''' + s[pos:]
s = s.replace('TextLine CRNNNet::Score2TextLine(const std::vector<float> &scores, const int rows, const int cols) const',
              'TextLine CRNNNet::Score2TextLine(const float *scores, const int rows, const int cols) const')
s = s.replace('''    if (cols != static_cast<int>(keys_.size()))
''','''    if (!scores || rows <= 0 || cols <= 0 || cols != static_cast<int>(keys_.size()))
''',1)
s = s.replace('''        auto max_it = std::max_element(scores.begin() + i * cols, scores.begin() + (i + 1) * cols);
        int max_i = static_cast<int>(std::distance(scores.begin(), max_it));
        max_i %= cols;
''','''        const float *row = scores + static_cast<size_t>(i) * cols;
        auto max_it = std::max_element(row, row + cols);
        int max_i = static_cast<int>(std::distance(row, max_it));
''',1)
p.write_text(s, encoding='utf-8')

# DBNet: padding=0 is the default; avoid copyMakeBorder's full-frame clone.
p = src / 'db_net.cpp'
s = p.read_text(encoding='utf-8')
old = '''    cv::Mat pad_image;
    cv::copyMakeBorder(image, pad_image, padding, padding, padding, padding,
        cv::BORDER_CONSTANT | cv::BORDER_ISOLATED, cv::Scalar(255.0, 255.0, 255.0));

    // resize
    const int target_size = std::min(config_.max_side_len + 2 * padding,
        std::max(pad_image.rows, pad_image.cols));
    int img_rows = pad_image.rows, img_cols = pad_image.cols;
'''
new = '''    cv::Mat pad_image;
    const cv::Mat *source_image = &image;
    if (padding > 0)
    {
        cv::copyMakeBorder(image, pad_image, padding, padding, padding, padding,
            cv::BORDER_CONSTANT | cv::BORDER_ISOLATED, cv::Scalar(255.0, 255.0, 255.0));
        source_image = &pad_image;
    }
    const cv::Mat &input_image = *source_image; // GOUIAOCR_NO_ZERO_PADDING_CLONE

    // resize
    const int target_size = std::min(config_.max_side_len + 2 * padding,
        std::max(input_image.rows, input_image.cols));
    int img_rows = input_image.rows, img_cols = input_image.cols;
'''
if old in s:
    s = s.replace(old,new,1)
# Handle already-patched file, where early release lines may have been inserted.
s = s.replace('''        pad_image.data, ncnn::Mat::PIXEL_BGR, img_cols, img_rows, rsz_cols, rsz_rows);''',
              '''        input_image.data, ncnn::Mat::PIXEL_BGR, img_cols, img_rows, rsz_cols, rsz_rows);''',1)
# Ensure ncnn mapping option is enabled before model loading.
for name in ('db_net.cpp', 'crnn_net.cpp'):
    p2 = src / name
    t = p2.read_text(encoding='utf-8')
    marker = 'GOUIAOCR_MMAP_MODEL_WEIGHTS'
    if marker not in t:
        needle = '    net_->opt.num_threads = config_.infer_threads;'
        if needle not in t:
            raise SystemExit(f'cannot find ncnn option block in {name}')
        t = t.replace(needle, needle + '''
    // GOUIAOCR_MMAP_MODEL_WEIGHTS: let the OS page-cache reclaim cold model pages.
    net_->opt.use_mapped_model_loading = true;
''', 1)
        p2.write_text(t, encoding='utf-8')

# Update the streaming code already inserted by patch_memory_mode.sh to call RecOne.
p = src / 'ocr_engine.cpp'
s = p.read_text(encoding='utf-8')
old = '''                std::vector<cv::Mat> one_crop;
                one_crop.emplace_back(std::move(crop));
                const double one_start = static_cast<double>(cv::getTickCount());
                auto one_line = rec_net_->Rec(one_crop);
                rec_ms += (cv::getTickCount() - one_start) / cv::getTickFrequency() * 1000.0;
                if (!one_line.empty())
                    result.line = std::move(one_line.front());
                one_crop.clear();
'''
new = '''                const double one_start = static_cast<double>(cv::getTickCount());
                result.line = rec_net_->RecOne(crop);
                rec_ms += (cv::getTickCount() - one_start) / cv::getTickFrequency() * 1000.0;
                crop.release();
'''
if old in s:
    s = s.replace(old,new,1)
# release the box vector copy after results have captured each box
s = s.replace('''        return results;
    }

    if (!det_net_''','''        std::vector<TextBox>().swap(text_boxes);
        return results;
    }

    if (!det_net_''',1)
p.write_text(s, encoding='utf-8')

# CMake: only link the OpenCV modules actually used by this worker.
cmake = upstream / 'CMakeLists.txt'
if cmake.exists():
    t = cmake.read_text(encoding='utf-8')
    t = t.replace('find_package(OpenCV REQUIRED)\n',
                  'find_package(OpenCV REQUIRED COMPONENTS core imgproc imgcodecs)\n')
    cmake.write_text(t, encoding='utf-8')

print('[GouiaOCR] Applied bounded-input-memory optimizations: direct CRNN tensor decode, RecOne, zero-padding no-clone, mapped weights, minimal OpenCV components.')
PYCODE
