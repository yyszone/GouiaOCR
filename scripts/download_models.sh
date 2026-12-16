#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL_NAME="${GOUIAOCR_MODEL_NAME:-ppocrv6-tiny}"
[[ "$MODEL_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "[GouiaOCR] Invalid model name: $MODEL_NAME" >&2; exit 2; }
DEST="${GOUIAOCR_MODEL_DIR:-$ROOT/models/$MODEL_NAME}"
CACHE="$ROOT/.cache/models/$MODEL_NAME"
mkdir -p "$DEST" "$CACHE"

# Only download the PP-OCRv6 Tiny files required by GouiaOCR.
# The upstream C++ release archive is ~231 MB because it bundles every model tier,
# sample images and project resources. Tiny itself is only about 3.1 MB.
HF_REPO="${GOUIAOCR_HF_REPO:-qefro/pp-OCRv5-6-ncnn}"
HF_REF="${GOUIAOCR_HF_REF:-main}"
HF_ENDPOINT="${GOUIAOCR_HF_ENDPOINT:-${HF_ENDPOINT:-https://hf-mirror.com}}"
HF_ENDPOINT="${HF_ENDPOINT%/}"
TINY_DICT_URL="${GOUIAOCR_TINY_DICT_URL:-https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/master/paddle/PP-OCRv6/rec/PP-OCRv6_rec_tiny/ppocrv6_tiny_dict.txt}"

# Checksums are from the source file metadata / RapidOCR model registry.
DET_BIN_SHA256="${GOUIAOCR_DET_BIN_SHA256:-28103390d3e626b80d15778789163206db50cfac3e2dbed0426d7f133a89fd5e}"
REC_BIN_SHA256="${GOUIAOCR_REC_BIN_SHA256:-72cf0935134b3d9e75e9ad234b5bd2ec48f09a9ce4f9c84e50130db2edb2011d}"
DET_PARAM_SHA256="${GOUIAOCR_DET_PARAM_SHA256:-}"
REC_PARAM_SHA256="${GOUIAOCR_REC_PARAM_SHA256:-}"
DICT_SHA256="${GOUIAOCR_DICT_SHA256:-c5cbe34ef40c29c4df07ed012bf96569cb69a2d2a01a07027e9f13cb832bd9cd}"
TINY_CHAR_LINES="${GOUIAOCR_TINY_CHAR_LINES:-6904}"
TINY_NCNN_KEYS="${GOUIAOCR_TINY_NCNN_KEYS:-$((TINY_CHAR_LINES + 2))}"
DET_BIN_FILE="${GOUIAOCR_DET_BIN_FILE:-PP_OCRv6_tiny_det.bin}"
DET_PARAM_FILE="${GOUIAOCR_DET_PARAM_FILE:-PP_OCRv6_tiny_det.param}"
REC_BIN_FILE="${GOUIAOCR_REC_BIN_FILE:-PP_OCRv6_tiny_rec.bin}"
REC_PARAM_FILE="${GOUIAOCR_REC_PARAM_FILE:-PP_OCRv6_tiny_rec.param}"

log() { printf '[GouiaOCR] %s\n' "$*"; }
die() { printf '[GouiaOCR] ERROR: %s\n' "$*" >&2; exit 1; }

check_dictionary() {
  [[ -s "$DEST/dict.txt" ]] || return 1
  awk -v expected="$TINY_NCNN_KEYS" 'NR == 1 && length($0) != 0 { exit 1 } END { if (NR != expected || $0 != " ") exit 1 }' "$DEST/dict.txt"
}

models_ready() {
  [[ -s "$DEST/det.param" && -s "$DEST/det.bin" && \
     -s "$DEST/rec.param" && -s "$DEST/rec.bin" ]] || return 1
  check_dictionary
}

# Verify CTC bin weights against published SHA256; param files are validated by
# their ncnn magic header and minimum size. The tiny dictionary is SHA-verified.
validate_file() {
  local file="$1" kind="$2" expected="${3:-}"
  [[ -s "$file" ]] || return 1
  case "$kind" in
    ncnn-param)
      [[ "$(head -n 1 "$file" | tr -d '\r')" == "7767517" ]] && [[ $(wc -c < "$file") -ge 7000 ]] && \
        { [[ -z "$expected" ]] || echo "$expected  $file" | sha256sum -c - >/dev/null 2>&1; }
      ;;
    sha256)
      [[ -n "$expected" ]] || return 1
      echo "$expected  $file" | sha256sum -c - >/dev/null 2>&1
      ;;
    dict)
      [[ -n "$expected" ]] || return 1
      echo "$expected  $file" | sha256sum -c - >/dev/null 2>&1 && \
        [[ "$(awk 'END {print NR}' "$file")" == "$TINY_CHAR_LINES" ]]
      ;;
    *) return 1 ;;
  esac
}

# curl resumes a partial file across mirrors. If a completed file has a wrong
# checksum, discard it instead of passing bad weights to ncnn.
download_one() {
  local name="$1" target="$2" kind="$3" expected="${4:-}"
  shift 4
  local part="$CACHE/${name}.part" url ok=0

  if validate_file "$target" "$kind" "$expected"; then
    log "$name already verified; skip."
    return 0
  fi
  rm -f "$target"
  if validate_file "$part" "$kind" "$expected"; then
    mv -f "$part" "$target"
    log "$name recovered from a previously completed partial download."
    return 0
  fi

  for url in "$@"; do
    [[ -n "$url" ]] || continue
    log "Downloading $name from: $url"
    if curl --fail --location --show-error \
        --connect-timeout 15 --max-time 600 \
        --retry 2 --retry-delay 2 --retry-all-errors \
        --continue-at - --output "$part" "$url"; then
      if validate_file "$part" "$kind" "$expected"; then
        mv -f "$part" "$target"
        log "Verified: $target ($(du -h "$target" | awk '{print $1}'))"
        ok=1
        break
      fi
      log "$name downloaded but failed validation; removing invalid partial file and trying next source."
      rm -f "$part"
    else
      log "Download interrupted from this source; keeping partial data for next mirror."
    fi
  done

  [[ "$ok" -eq 1 ]] || die "Could not download/verify $name. You can set GOUIAOCR_HF_ENDPOINT or the corresponding *_URL override."
}

hf_urls() {
  local file="$1"
  local path="$HF_REPO/resolve/$HF_REF/$file"
  printf '%s\n' \
    "$HF_ENDPOINT/$path" \
    "https://huggingface.co/$path" \
    "https://ghproxy.net/https://huggingface.co/$path"
}

mapfile -t DET_BIN_URLS < <(hf_urls "$DET_BIN_FILE")
mapfile -t DET_PARAM_URLS < <(hf_urls "$DET_PARAM_FILE")
mapfile -t REC_BIN_URLS < <(hf_urls "$REC_BIN_FILE")
mapfile -t REC_PARAM_URLS < <(hf_urls "$REC_PARAM_FILE")

log "Downloading model assets into: $DEST"
log 'Only the configured ncnn detector/recognizer files are downloaded; no 231 MB release archive.'

download_one 'det.bin' "$DEST/det.bin" sha256 "$DET_BIN_SHA256" "${DET_BIN_URLS[@]}"
download_one 'det.param' "$DEST/det.param" ncnn-param "$DET_PARAM_SHA256" "${DET_PARAM_URLS[@]}"
download_one 'rec.bin' "$DEST/rec.bin" sha256 "$REC_BIN_SHA256" "${REC_BIN_URLS[@]}"
download_one 'rec.param' "$DEST/rec.param" ncnn-param "$REC_PARAM_SHA256" "${REC_PARAM_URLS[@]}"

# Tiny has its own 6904-character dictionary. ModelScope is the primary
# Chinese-hosted source; GitHub raw mirrors are fallback only.
DICT_PART="$CACHE/dict.txt.part"
RAW_DICT="$CACHE/dict.raw"
if check_dictionary; then
  log 'Tiny CTC dictionary already installed; skip.'
else
  if ! validate_file "$RAW_DICT" dict "$DICT_SHA256"; then
    DICT_URLS=(
      "$TINY_DICT_URL"
      "https://ghproxy.net/https://raw.githubusercontent.com/PaddlePaddle/PaddleOCR/main/ppocr/utils/dict/ppocrv6_tiny_dict.txt"
      "https://raw.githubusercontent.com/PaddlePaddle/PaddleOCR/main/ppocr/utils/dict/ppocrv6_tiny_dict.txt"
    )
    if ! validate_file "$DICT_PART" dict "$DICT_SHA256"; then
      dict_ok=0
      for url in "${DICT_URLS[@]}"; do
        log "Downloading Tiny character dictionary from: $url"
        if curl --fail --location --show-error \
            --connect-timeout 15 --max-time 180 \
            --retry 1 --retry-delay 2 --retry-all-errors \
            --continue-at - --output "$DICT_PART" "$url"; then
          if validate_file "$DICT_PART" dict "$DICT_SHA256"; then
            dict_ok=1
            break
          fi
          rm -f "$DICT_PART"
        else
          log 'Dictionary download interrupted; trying next source.'
        fi
      done
      [[ "$dict_ok" -eq 1 ]] || die 'Tiny dictionary download/checksum failed. Set GOUIAOCR_TINY_DICT_URL to a reachable copy.'
    fi
    mv -f "$DICT_PART" "$RAW_DICT"
  fi

  # Convert Paddle's character list into the CTC label order used by this ncnn
  # implementation: [blank] + 6904 chars + [space].
  if [[ "$(awk 'END {print NR}' "$RAW_DICT")" != "$TINY_CHAR_LINES" ]]; then
    die "Tiny dictionary has $(awk 'END {print NR}' "$RAW_DICT") lines; expected $TINY_CHAR_LINES."
  fi
  { printf '\n'; cat "$RAW_DICT"; printf ' \n'; } > "$DEST/dict.txt.tmp"
  if ! awk -v expected="$TINY_NCNN_KEYS" 'NR == 1 && length($0) != 0 { exit 1 } END { if (NR != expected || $0 != " ") exit 1 }' "$DEST/dict.txt.tmp"; then
    rm -f "$DEST/dict.txt.tmp"
    die 'Generated CTC dictionary does not contain 6906 entries.'
  fi
  mv -f "$DEST/dict.txt.tmp" "$DEST/dict.txt"
fi

models_ready || die 'Model verification failed.'

# Every model version carries its own config.json. The default template matches
# the PP-OCRv6 Tiny ncnn architecture; edit it when installing another export.
if [[ ! -s "$DEST/config.json" ]]; then
  TEMPLATE="$ROOT/models/ppocrv6-tiny/config.json"
  [[ -s "$TEMPLATE" ]] || die "Missing model config template: $TEMPLATE"
  cp "$TEMPLATE" "$DEST/config.json"
  log "Created model config: $DEST/config.json (review model paths/thresholds for this model)."
fi

# Remove the old, oversized archive partial created by earlier script versions.
# It is not needed by this file-by-file installer.
if [[ "$MODEL_NAME" == "ppocrv6-tiny" ]]; then
  rm -f "$ROOT/.cache/paddleocr-ncnn-v0.3.1-archive.tar.gz" \
        "$ROOT/.cache/paddleocr-ncnn-v0.3.1-archive.tar.gz.part"
fi

log "Model $MODEL_NAME installed: $DEST"
ls -lh "$DEST"/{det.param,det.bin,rec.param,rec.bin,dict.txt}
