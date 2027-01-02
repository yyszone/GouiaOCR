
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

ROOT := $(CURDIR)
GO ?= go
GOFLAGS ?= -trimpath -ldflags='-s -w'
JOBS ?= 2

MODEL ?= ppocrv6-tiny
MODEL_DIR ?= models/$(MODEL)
MODEL_CONFIG ?= $(MODEL_DIR)/config.json

IMAGE_DIR ?= bench/images
THREADS ?= 1
ROUNDS ?= 3

BIN ?= dist/gouiaocr
PYTHON ?= $(if $(wildcard .venv/bin/python),.venv/bin/python,python3)

# ============================================================
# Gouia 组件上传配置
# ============================================================

GOUIA_DIR ?= $(HOME)/gouia
COMPONENT_UPLOADER ?= $(GOUIA_DIR)/bin/component-upload

# 对象存储配置优先级：
# 1. 手动指定 ENV_FILE
# 2. Gouia/.env.storage
# 3. 当前项目/.env.storage

GOUIA_STORAGE_ENV := $(wildcard $(GOUIA_DIR)/.env.storage)
PROJECT_STORAGE_ENV := $(wildcard $(ROOT)/.env.storage)

ifeq ($(strip $(ENV_FILE)),)
    ifneq ($(strip $(GOUIA_STORAGE_ENV)),)
        STORAGE_ENV := $(GOUIA_STORAGE_ENV)
    else ifneq ($(strip $(PROJECT_STORAGE_ENV)),)
        STORAGE_ENV := $(PROJECT_STORAGE_ENV)
    else
        STORAGE_ENV :=
    endif
else
    STORAGE_ENV := $(ENV_FILE)
endif

VERSION ?= $(shell date +%Y%m%d-%H%M%S)
# Runtime 版本：使用 Git 最后一次提交时间，跨架构保持一致
# Runtime 版本信息：所有架构使用同一 Git 提交信息
OCR_RUNTIME_VERSION := $(shell \
	ts=$$(git -C "$(ROOT)" log -1 --format=%ct 2>/dev/null); \
	if [ -n "$$ts" ]; then \
		date -u -d "@$$ts" '+%Y-%m-%d %H:%M:%S UTC'; \
	else \
		echo "unknown"; \
	fi)

OCR_GIT_VERSION := $(shell git -C "$(ROOT)" describe --tags --always --dirty 2>/dev/null || echo unknown)
OCR_GIT_COMMIT := $(shell git -C "$(ROOT)" rev-parse --short HEAD 2>/dev/null || echo unknown)
OCR_BUILD_TIME := $(shell date -u '+%Y-%m-%d %H:%M:%S UTC')

UPLOAD_STATE_DIR := .upload-state

# 默认上传平台
OCR_PLATFORM ?= linux-amd64

# 1 强制上传，0 根据 SHA256 记录跳过
OCR_FORCE_UPLOAD ?= 0

# ============================================================
# GouiaOCR 运行时包
#
# 注意：
# linux-arm32 对应 Gouia 平台标识 linux-arm
# 因为 runtime.GOARCH == arm
#
# 三个平台统一使用 runtime-packages 下的运行时包：
# gouiaocr-runtime-linux-<arch>.tar.gz
# 包内统一为 bin/worker、bin/lib、bin/models。
# ============================================================

RUNTIME_PACKAGE_DIR := $(ROOT)/dist/runtime-packages

OCR_PACKAGE_linux-amd64 := $(RUNTIME_PACKAGE_DIR)/gouiaocr-runtime-linux-amd64.tar.gz
OCR_PACKAGE_linux-arm := $(RUNTIME_PACKAGE_DIR)/gouiaocr-runtime-linux-arm32.tar.gz
OCR_PACKAGE_linux-arm64 := $(RUNTIME_PACKAGE_DIR)/gouiaocr-runtime-linux-arm64.tar.gz

# ============================================================
# 目标声明
# ============================================================

.PHONY: help deps models model-check model-info model-bundle
.PHONY: patch-memory native runtime-check build build-go test
.PHONY: run serve bench bench-memory bench-compare bench-single
.PHONY: bench-setup bench-bundle bench-model-bundle
.PHONY: runtime-linux-amd64 runtime-linux-arm64 runtime-linux-arm32
.PHONY: check-runtime-packages
.PHONY: build-go-linux-amd64 build-go-linux-arm64 build-go-linux-arm32
.PHONY: build-go-windows-amd64 build-go-windows-arm64 build-go-all
.PHONY: package-linux-amd64 package-linux-arm64 package-linux-arm32
.PHONY: package-windows-amd64 package-windows-arm64 package-all
.PHONY: upload-runtime upload-runtime-all uploader clean

# ============================================================
# 帮助
# ============================================================

help:
	@echo 'GouiaOCR Go + ncnn + PP-OCRv6 Tiny'
	@echo ''
	@echo 'Build:'
	@echo '  make deps'
	@echo '  make models [MODEL=name]'
	@echo '  make model-check [MODEL=name]'
	@echo '  make model-bundle [MODEL=name]'
	@echo '  make native'
	@echo '  make runtime-check'
	@echo '  make build-go'
	@echo '  make build'
	@echo '  make test'
	@echo ''
	@echo 'Run:'
	@echo '  make run IMAGE=screen.png'
	@echo '  make serve PORT=8088'
	@echo ''
	@echo 'Benchmark:'
	@echo '  make bench-setup'
	@echo '  make bench-compare IMAGE_DIR=bench/images THREADS=1'
	@echo '  make bench-single IMAGE=bench/images/one.jpg'
	@echo '  make bench-memory IMAGE_DIR=bench/images'
	@echo '  make bench-bundle IMAGE_DIR=bench/images'
	@echo '  make bench-model-bundle IMAGE_DIR=bench/images'
	@echo ''
	@echo 'Cross build:'
	@echo '  make build-go-all'
	@echo '  make package-linux-amd64'
	@echo '  make package-linux-arm64'
	@echo '  make package-linux-arm32'
	@echo '  make package-all'
	@echo ''
	@echo 'Runtime packages:'
	@echo '  make runtime-linux-amd64'
	@echo '  make runtime-linux-arm64 NATIVE_WORKER=... NATIVE_RUNTIME_DIR=...'
	@echo '  make runtime-linux-arm32'
	@echo '  make check-runtime-packages'
	@echo ''
	@echo 'Upload:'
	@echo '  make upload-runtime'
	@echo '  make upload-runtime OCR_PLATFORM=linux-arm'
	@echo '  make upload-runtime OCR_PLATFORM=linux-arm64'
	@echo '  make upload-runtime-all'
	@echo '  make upload-runtime OCR_FORCE_UPLOAD=1'
	@echo ''
	@echo 'Storage:'
	@echo '  GOUIA_DIR=$(GOUIA_DIR)'
	@echo '  STORAGE_ENV=$(if $(STORAGE_ENV),$(STORAGE_ENV),未找到)'
	@echo '  COMPONENT_UPLOADER=$(COMPONENT_UPLOADER)'

# ============================================================
# Ubuntu / WSL 依赖
# ============================================================

deps:
	GOUIAOCR_JOBS=$(JOBS) bash scripts/install_deps_ubuntu.sh

# ============================================================
# 模型
# ============================================================

models:
	GOUIAOCR_MODEL_NAME="$(MODEL)" bash scripts/download_models.sh
	bash scripts/check_model.sh "$(MODEL_CONFIG)"

model-check:
	bash scripts/check_model.sh "$(MODEL_CONFIG)"

model-bundle: models
	bash scripts/package_model.sh "$(ROOT)/$(MODEL_DIR)" "$(ROOT)/bin/gouiaocr-models.tar.gz"

model-info:
	@echo "MODEL=$(MODEL)"
	@echo "MODEL_DIR=$(MODEL_DIR)"
	@echo "MODEL_CONFIG=$(MODEL_CONFIG)"
	@cat "$(MODEL_CONFIG)"

# ============================================================
# Native
# ============================================================

patch-memory:
	GOUIAOCR_UPSTREAM_SRC=$(ROOT)/native/upstream/src bash scripts/patch_memory_mode.sh

native:
	GOUIAOCR_JOBS=$(JOBS) bash scripts/build_native.sh

runtime-check:
	bash scripts/check_linux_runtime.sh "$(ROOT)/bin/gouiaocr-ncnn-worker" "$(ROOT)/$(MODEL_CONFIG)"

# ============================================================
# Go 构建
# ============================================================

build-go:
	mkdir -p dist
	$(GO) build $(GOFLAGS) -o dist/gouiaocr ./cmd/gouiaocr

build: models native build-go

test:
	$(GO) test ./...

# ============================================================
# 运行
# ============================================================

run:
	@test -n "$(IMAGE)" || { echo 'Usage: make run IMAGE=path/to/image.png [MODEL=ppocrv6-tiny]'; exit 2; }
	GOUIAOCR_MODEL_CONFIG="$(MODEL_CONFIG)" "$(BIN)" -image "$(IMAGE)" -json

serve:
	GOUIAOCR_MODEL_CONFIG="$(MODEL_CONFIG)" "$(BIN)" -server -port "$(if $(PORT),$(PORT),8088)"

# ============================================================
# Benchmark
# ============================================================

bench:
	GOUIAOCR_MODEL_CONFIG="$(MODEL_CONFIG)" GOUIAOCR_IMAGE_DIR="$(IMAGE_DIR)" bash scripts/benchmark.sh

bench-memory:
	GOUIAOCR_MODEL_CONFIG="$(MODEL_CONFIG)" GOUIAOCR_IMAGE_DIR="$(IMAGE_DIR)" bash scripts/bench_memory.sh

bench-setup:
	python3 -m venv .venv
	.venv/bin/python -m pip install --upgrade pip -i https://mirrors.aliyun.com/pypi/simple
	.venv/bin/python -m pip install pytesseract pillow -i https://mirrors.aliyun.com/pypi/simple
	@command -v tesseract >/dev/null || { echo 'Tesseract CLI missing; install: sudo apt install tesseract-ocr tesseract-ocr-chi-sim' >&2; exit 1; }

bench-compare:
	GOUIAOCR_MODEL_CONFIG="$(MODEL_CONFIG)" $(PYTHON) scripts/bench_compare.py --bin "$(BIN)" --images "$(IMAGE_DIR)" --threads "$(THREADS)"

bench-single:
	@test -n "$(IMAGE)" || { echo "Usage: make bench-single IMAGE=one.jpg [TRUTH=one.txt] [THREADS=1] [ROUNDS=3]"; exit 2; }
	GOUIAOCR_MODEL_CONFIG="$(MODEL_CONFIG)" $(PYTHON) scripts/bench_single.py --bin "$(BIN)" --image "$(IMAGE)" --threads "$(THREADS)" --rounds "$(ROUNDS)" $(if $(TRUTH),--truth "$(TRUTH)",) $(if $(OUT),--out "$(OUT)",)

bench-bundle: build-go package-linux-amd64
	$(PYTHON) scripts/bench_bundle.py --bin "$(ROOT)/dist/gouiaocr" --system-worker "$(ROOT)/bin/gouiaocr-ncnn-worker" --bundled-worker "$(ROOT)/dist/packages/linux-amd64/bin/gouiaocr-ncnn-worker" --model-config "$(ROOT)/$(MODEL_CONFIG)" --images "$(ROOT)/$(IMAGE_DIR)" --threads "$(THREADS)" --rounds "$(ROUNDS)"

bench-model-bundle: build-go native model-bundle
	$(PYTHON) scripts/bench_model_bundle.py --bin "$(ROOT)/dist/gouiaocr" --worker "$(ROOT)/bin/gouiaocr-ncnn-worker" --model-config "$(ROOT)/$(MODEL_CONFIG)" --model-archive "$(ROOT)/bin/gouiaocr-models.tar.gz" --images "$(ROOT)/$(IMAGE_DIR)" --threads "$(THREADS)" --rounds "$(ROUNDS)"

# ============================================================
# Go 多平台交叉编译
# ============================================================

build-go-linux-amd64:
	mkdir -p dist/go/linux-amd64
	GOOS=linux GOARCH=amd64 $(GO) build $(GOFLAGS) -o dist/go/linux-amd64/gouiaocr ./cmd/gouiaocr

build-go-linux-arm64:
	mkdir -p dist/go/linux-arm64
	GOOS=linux GOARCH=arm64 $(GO) build $(GOFLAGS) -o dist/go/linux-arm64/gouiaocr ./cmd/gouiaocr

build-go-linux-arm32:
	mkdir -p dist/go/linux-arm32
	GOOS=linux GOARCH=arm GOARM=7 $(GO) build $(GOFLAGS) -o dist/go/linux-arm32/gouiaocr ./cmd/gouiaocr

build-go-windows-amd64:
	mkdir -p dist/go/windows-amd64
	GOOS=windows GOARCH=amd64 $(GO) build $(GOFLAGS) -o dist/go/windows-amd64/gouiaocr.exe ./cmd/gouiaocr

build-go-windows-arm64:
	mkdir -p dist/go/windows-arm64
	GOOS=windows GOARCH=arm64 $(GO) build $(GOFLAGS) -o dist/go/windows-arm64/gouiaocr.exe ./cmd/gouiaocr

build-go-all: build-go-linux-amd64 build-go-linux-arm64 build-go-linux-arm32 build-go-windows-amd64 build-go-windows-arm64

# ============================================================
# 完整平台包
# ============================================================

NATIVE_WORKER ?=
NATIVE_RUNTIME_DIR ?=

package-linux-amd64: build-go-linux-amd64 models native model-bundle
		GOUIAOCR_TARGET=linux-amd64 \
		GOUIAOCR_NATIVE_WORKER="$(ROOT)/bin/gouiaocr-ncnn-worker" \
		GOUIAOCR_NATIVE_RUNTIME_DIR="$(ROOT)/bin/lib" \
		GOUIAOCR_RUNTIME_VERSION="$(OCR_RUNTIME_VERSION)" \
		GOUIAOCR_GIT_VERSION="$(OCR_GIT_VERSION)" \
		GOUIAOCR_GIT_COMMIT="$(OCR_GIT_COMMIT)" \
		GOUIAOCR_BUILD_TIME="$(OCR_BUILD_TIME)" \
		bash scripts/package_runtime_assets.sh; \
package-linux-arm64: build-go-linux-arm64 models model-bundle
		GOUIAOCR_TARGET=linux-arm64 \
		GOUIAOCR_NATIVE_WORKER="$(NATIVE_WORKER)" \
		GOUIAOCR_NATIVE_RUNTIME_DIR="$(NATIVE_RUNTIME_DIR)" \
		GOUIAOCR_RUNTIME_VERSION="$(OCR_RUNTIME_VERSION)" \
		GOUIAOCR_GIT_VERSION="$(OCR_GIT_VERSION)" \
		GOUIAOCR_GIT_COMMIT="$(OCR_GIT_COMMIT)" \
		GOUIAOCR_BUILD_TIME="$(OCR_BUILD_TIME)" \
		bash scripts/package_runtime_assets.sh
package-linux-arm32: build-go-linux-arm32 models model-bundle
		GOUIAOCR_TARGET=linux-arm32 \
		GOUIAOCR_NATIVE_WORKER="$$WORKER_PATH" \
		GOUIAOCR_NATIVE_RUNTIME_DIR="$$RUNTIME_PATH" \
		GOUIAOCR_RUNTIME_VERSION="$(OCR_RUNTIME_VERSION)" \
		GOUIAOCR_GIT_VERSION="$(OCR_GIT_VERSION)" \
		GOUIAOCR_GIT_COMMIT="$(OCR_GIT_COMMIT)" \
		GOUIAOCR_BUILD_TIME="$(OCR_BUILD_TIME)" \
		bash scripts/package_runtime_assets.sh

package-windows-amd64: build-go-windows-amd64 models model-bundle
	GOUIAOCR_TARGET=windows-amd64 GOUIAOCR_GOOS=windows GOUIAOCR_GO_BINARY=$(ROOT)/dist/go/windows-amd64/gouiaocr.exe GOUIAOCR_NATIVE_WORKER="$(if $(NATIVE_WORKER),$(NATIVE_WORKER),$(ROOT)/native/out/windows-amd64/gouiaocr-ncnn-worker.exe)" GOUIAOCR_NATIVE_RUNTIME_DIR="$(NATIVE_RUNTIME_DIR)" GOUIAOCR_MODEL_DIR=$(ROOT)/$(MODEL_DIR) bash scripts/package_target.sh

package-windows-arm64: build-go-windows-arm64 models model-bundle
	GOUIAOCR_TARGET=windows-arm64 GOUIAOCR_GOOS=windows GOUIAOCR_GO_BINARY=$(ROOT)/dist/go/windows-arm64/gouiaocr.exe GOUIAOCR_NATIVE_WORKER="$(if $(NATIVE_WORKER),$(NATIVE_WORKER),$(ROOT)/native/out/windows-arm64/gouiaocr-ncnn-worker.exe)" GOUIAOCR_NATIVE_RUNTIME_DIR="$(NATIVE_RUNTIME_DIR)" GOUIAOCR_MODEL_DIR=$(ROOT)/$(MODEL_DIR) bash scripts/package_target.sh

package-all: package-linux-amd64 package-linux-arm64 package-linux-arm32 package-windows-amd64 package-windows-arm64

# ============================================================
# Gouia 运行时压缩包
# ============================================================

runtime-linux-amd64: models native model-bundle
	@set -eu; \
	GOUIAOCR_TARGET=linux-amd64 \
	GOUIAOCR_NATIVE_WORKER="$(ROOT)/bin/gouiaocr-ncnn-worker" \
	GOUIAOCR_NATIVE_RUNTIME_DIR="$(ROOT)/bin/lib" \
	GOUIAOCR_RUNTIME_VERSION="$(OCR_RUNTIME_VERSION)" \
	GOUIAOCR_GIT_VERSION="$(OCR_GIT_VERSION)" \
	GOUIAOCR_GIT_COMMIT="$(OCR_GIT_COMMIT)" \
	GOUIAOCR_BUILD_TIME="$(OCR_BUILD_TIME)" \
	bash scripts/package_runtime_assets.sh; \
	PACKAGE="$(RUNTIME_PACKAGE_DIR)/gouiaocr-runtime-linux-amd64.tar.gz"; \
	test -s "$$PACKAGE"; \
	tar -tzf "$$PACKAGE" >/dev/null; \
	cd "$(RUNTIME_PACKAGE_DIR)"; \
	sha256sum gouiaocr-runtime-linux-amd64.tar.gz > gouiaocr-runtime-linux-amd64.tar.gz.sha256; \
	sha256sum -c gouiaocr-runtime-linux-amd64.tar.gz.sha256; \
	echo "[GouiaOCR] Runtime package ready: $$PACKAGE"; \
	ls -lh gouiaocr-runtime-linux-amd64.tar.gz*

runtime-linux-arm64: models model-bundle
	@test -n "$(NATIVE_WORKER)" -a -n "$(NATIVE_RUNTIME_DIR)" || { echo 'ARM64 requires NATIVE_WORKER and NATIVE_RUNTIME_DIR for the ARM64 C++ worker/runtime.' >&2; exit 2; }
	GOUIAOCR_TARGET=linux-arm64 \
	GOUIAOCR_NATIVE_WORKER="$(NATIVE_WORKER)" \
	GOUIAOCR_NATIVE_RUNTIME_DIR="$(NATIVE_RUNTIME_DIR)" \
	GOUIAOCR_RUNTIME_VERSION="$(OCR_RUNTIME_VERSION)" \
	GOUIAOCR_GIT_VERSION="$(OCR_GIT_VERSION)" \
	GOUIAOCR_GIT_COMMIT="$(OCR_GIT_COMMIT)" \
	GOUIAOCR_BUILD_TIME="$(OCR_BUILD_TIME)" \
	bash scripts/package_runtime_assets.sh

runtime-linux-arm32: models model-bundle
	@if [[ -z "$(NATIVE_WORKER)" ]]; then \
		case "$$(uname -m)" in \
			armv7l|armv7*) \
				echo '[GouiaOCR] Native ARMv7 host detected; building ARM32 worker...'; \
				$(MAKE) --no-print-directory native; \
				;; \
			*) echo 'ARM32 Worker cannot be created by Go cross-compilation alone. Run this target on an ARMv7 Linux host, or provide NATIVE_WORKER and NATIVE_RUNTIME_DIR from an ARM32 cross-build.' >&2; exit 2 ;; \
		esac; \
		WORKER_PATH="$(ROOT)/bin/gouiaocr-ncnn-worker"; RUNTIME_PATH="$(ROOT)/bin/lib"; \
	else \
		test -n "$(NATIVE_RUNTIME_DIR)" || { echo 'When NATIVE_WORKER is supplied, NATIVE_RUNTIME_DIR must point to ARM32 shared libraries.' >&2; exit 2; }; \
		WORKER_PATH="$(NATIVE_WORKER)"; RUNTIME_PATH="$(NATIVE_RUNTIME_DIR)"; \
	fi; \
	GOUIAOCR_TARGET=linux-arm32 \
	GOUIAOCR_NATIVE_WORKER="$$WORKER_PATH" \
	GOUIAOCR_NATIVE_RUNTIME_DIR="$$RUNTIME_PATH" \
	GOUIAOCR_RUNTIME_VERSION="$(OCR_RUNTIME_VERSION)" \
	GOUIAOCR_GIT_VERSION="$(OCR_GIT_VERSION)" \
	GOUIAOCR_GIT_COMMIT="$(OCR_GIT_COMMIT)" \
	GOUIAOCR_BUILD_TIME="$(OCR_BUILD_TIME)" \
	bash scripts/package_runtime_assets.sh

# ============================================================
# 运行时包结构检查
#
# 兼容：
# AMD64: bin/...
# ARM64: bin/...
# ARM32: linux-arm32/bin/...
# ============================================================

check-runtime-packages:
	@set -eu; \
	check_one() { \
		platform="$$1"; \
		file="$$2"; \
		echo ""; \
		echo "========== 检查 $$platform =========="; \
		if [ ! -s "$$file" ]; then \
			echo "[ERROR] 文件不存在或为空: $$file" >&2; \
			return 1; \
		fi; \
		if ! tar -tzf "$$file" >/dev/null; then \
			echo "[ERROR] tar.gz 文件损坏: $$file" >&2; \
			return 1; \
		fi; \
		list=$$(tar -tzf "$$file"); \
		if ! printf '%s\n' "$$list" | grep -Eq '(^|/)bin/gouiaocr-ncnn-worker$$'; then \
			echo "[ERROR] 缺少 bin/gouiaocr-ncnn-worker" >&2; \
			return 1; \
		fi; \
		if ! printf '%s\n' "$$list" | grep -Eq '(^|/)bin/gouiaocr-models.tar.gz$$'; then \
			echo "[ERROR] 缺少 bin/gouiaocr-models.tar.gz" >&2; \
			return 1; \
		fi; \
		if ! printf '%s\n' "$$list" | grep -Eq '(^|/)bin/lib/'; then \
			echo "[ERROR] 缺少 bin/lib 动态库目录" >&2; \
			return 1; \
		fi; \
		echo "[OK] $$platform 包结构正确"; \
		echo "文件: $$file"; \
		du -h "$$file"; \
		sha256sum "$$file"; \
	}; \
	check_one linux-amd64 "$(OCR_PACKAGE_linux-amd64)"; \
	check_one linux-arm "$(OCR_PACKAGE_linux-arm)"; \
	check_one linux-arm64 "$(OCR_PACKAGE_linux-arm64)"

# ============================================================
# 编译 Gouia 组件上传器
# ============================================================

uploader:
	@test -d "$(GOUIA_DIR)" || { echo "找不到 Gouia 目录: $(GOUIA_DIR)" >&2; exit 1; }
	@mkdir -p "$(GOUIA_DIR)/bin"
	cd "$(GOUIA_DIR)" && $(GO) build -trimpath -o bin/component-upload ./tools/component-upload
	@test -x "$(COMPONENT_UPLOADER)" || { echo "上传器编译失败: $(COMPONENT_UPLOADER)" >&2; exit 1; }
	@echo "[GouiaOCR] Component uploader ready: $(COMPONENT_UPLOADER)"

# ============================================================
# 上传 OCR 运行包
#
# 只上传已存在且结构检查通过的压缩包。
# 不在 WSL 上编译 ARM32/ARM64 原生 Worker。
# ============================================================

upload-runtime:
	@set -eu; \
	REQUESTED_PLATFORM="$(OCR_PLATFORM)"; \
	case "$$REQUESTED_PLATFORM" in \
		linux-amd64) \
			PLATFORM="linux-amd64"; \
			FILE="$(OCR_PACKAGE_linux-amd64)"; \
			;; \
		linux-arm|linux-arm32) \
			PLATFORM="linux-arm"; \
			FILE="$(OCR_PACKAGE_linux-arm)"; \
			;; \
		linux-arm64) \
			PLATFORM="linux-arm64"; \
			FILE="$(OCR_PACKAGE_linux-arm64)"; \
			;; \
		*) \
			echo "不支持的平台: $$REQUESTED_PLATFORM" >&2; \
			echo "支持: linux-amd64 linux-arm linux-arm64" >&2; \
			exit 2 ;; \
	esac; \
	if [ ! -s "$$FILE" ]; then \
		echo "[GouiaOCR] 运行包不存在: $$FILE" >&2; \
		exit 1; \
	fi; \
	LIST=$$(tar -tzf "$$FILE") || { echo "[ERROR] 压缩包损坏" >&2; exit 1; }; \
	printf '%s\n' "$$LIST" | grep -Eq '(^|/)bin/gouiaocr-ncnn-worker$$' || { echo "[ERROR] 缺少 Worker" >&2; exit 1; }; \
	printf '%s\n' "$$LIST" | grep -Eq '(^|/)bin/gouiaocr-models.tar.gz$$' || { echo "[ERROR] 缺少模型包" >&2; exit 1; }; \
	if [ ! -x "$(COMPONENT_UPLOADER)" ]; then \
		echo "找不到上传器: $(COMPONENT_UPLOADER)" >&2; \
		echo "请先执行: make uploader" >&2; \
		exit 1; \
	fi; \
	if [ -z "$(STORAGE_ENV)" ] || [ ! -f "$(STORAGE_ENV)" ]; then \
		echo "找不到对象存储配置:" >&2; \
		echo "  Gouia: $(GOUIA_DIR)/.env.storage" >&2; \
		echo "  当前项目: $(ROOT)/.env.storage" >&2; \
		echo "  自定义: make upload-runtime ENV_FILE=/path/.env.storage" >&2; \
		exit 1; \
	fi; \
	mkdir -p "$(UPLOAD_STATE_DIR)"; \
	HASH=$$(sha256sum "$$FILE" | awk '{print $$1}'); \
	STATE="$(UPLOAD_STATE_DIR)/gouiaocr-$$PLATFORM.sha256"; \
	if [ "$(OCR_FORCE_UPLOAD)" != "1" ] && [ -f "$$STATE" ]; then \
		OLD_HASH=$$(cat "$$STATE"); \
		if [ "$$HASH" = "$$OLD_HASH" ]; then \
			echo "[GouiaOCR] $$PLATFORM 内容未变化，跳过上传"; \
			exit 0; \
		fi; \
	fi; \
	echo "=========================================="; \
	echo "[Upload] Component : gouiaocr"; \
	echo "[Upload] Platform  : $$PLATFORM"; \
	echo "[Upload] Version   : $(VERSION)"; \
	echo "[Upload] File      : $$FILE"; \
	echo "[Upload] SHA256    : $$HASH"; \
	echo "[Upload] Storage   : $(STORAGE_ENV)"; \
	echo "=========================================="; \
	"$(COMPONENT_UPLOADER)" \
		--env "$(STORAGE_ENV)" \
		--component gouiaocr \
		--platform "$$PLATFORM" \
		--kind tar.gz \
		--file "$$FILE" \
		--version "$(VERSION)"; \
	echo "$$HASH" > "$$STATE"; \
	echo "[GouiaOCR] $$PLATFORM 上传成功"

# 上传全部已准备好的平台包
upload-runtime-all:
	@set -eu; \
	for p in linux-amd64 linux-arm linux-arm64; do \
		case "$$p" in \
			linux-amd64) f="$(OCR_PACKAGE_linux-amd64)" ;; \
			linux-arm) f="$(OCR_PACKAGE_linux-arm)" ;; \
			linux-arm64) f="$(OCR_PACKAGE_linux-arm64)" ;; \
		esac; \
		if [ -s "$$f" ]; then \
			echo ""; \
			echo "========== GouiaOCR $$p =========="; \
			$(MAKE) --no-print-directory upload-runtime OCR_PLATFORM=$$p || exit $$?; \
		else \
			echo "[GouiaOCR] $$p 没有运行包，跳过: $$f"; \
		fi; \
	done

# ============================================================
# 清理
# ============================================================

clean:
	rm -rf dist bin/gouiaocr-ncnn-worker native/upstream/build-gouia native/ncnn/build-gouia
