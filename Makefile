SHELL := /usr/bin/env bash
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

.PHONY: help deps models model-check model-info model-bundle patch-memory native runtime-check build build-go test run serve bench bench-memory bench-compare bench-single bench-setup bench-bundle bench-model-bundle runtime-linux-amd64 runtime-linux-arm64 runtime-linux-arm32 clean

help:
	@echo 'GouiaOCR Go + ncnn + PP-OCRv6 Tiny'
	@echo ''
	@echo 'Build:'
	@echo '  make deps                         Install Ubuntu build dependencies'
	@echo '  make models [MODEL=name]          Download model into models/<name>/'
	@echo '  make model-check [MODEL=name]     Validate model config/assets'
	@echo '  make model-bundle [MODEL=name]    Pack all platform-independent model files into bin/gouiaocr-models.tar.gz'
	@echo '  make native                       Build worker and bundle Linux shared libraries into bin/lib'
	@echo '  make runtime-check                Check local worker/model/runtime startup'
	@echo '  make build-go                     Build Go CLI/API'
	@echo '  make build [MODEL=name]           Download model + build native + Go'
	@echo ''
	@echo 'Run:'
	@echo '  make run IMAGE=screen.png [MODEL=name]'
	@echo '  make serve PORT=8088 [MODEL=name]'
	@echo ''
	@echo 'Benchmark (requires optional pytesseract + Tesseract):'
	@echo '  make bench-setup                  Create .venv and install optional benchmark Python packages'
	@echo '  make bench-compare IMAGE_DIR=bench/images THREADS=1'
	@echo '  make bench-single IMAGE=bench/images/one.jpg [TRUTH=bench/ground-truth/one.txt]'
	@echo '  make bench-memory IMAGE_DIR=bench/images'
	@echo '  make bench-bundle IMAGE_DIR=bench/images  Compare system vs bundled runtime performance'
	@echo '  make bench-model-bundle IMAGE_DIR=bench/images Compare unpacked model vs one-file model bundle'
	@echo ''
	@echo 'Other:'
	@echo '  make test | make clean'
	@echo '  make build-go-all'
	@echo '  make runtime-linux-amd64         Build one Gouia runtime archive (worker + libs + model)'
	@echo '  make runtime-linux-arm64         Package a prebuilt ARM64 worker/runtime'
	@echo '  make runtime-linux-arm32         Build/package on ARMv7 host, or provide NATIVE_WORKER + NATIVE_RUNTIME_DIR'

# Ubuntu/WSL helper. Native ncnn is built from source with Vulkan disabled.
deps:
	GOUIAOCR_JOBS=$(JOBS) bash scripts/install_deps_ubuntu.sh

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

patch-memory:
	GOUIAOCR_UPSTREAM_SRC=$(ROOT)/native/upstream/src bash scripts/patch_memory_mode.sh

native:
	GOUIAOCR_JOBS=$(JOBS) bash scripts/build_native.sh

runtime-check:
	bash scripts/check_linux_runtime.sh "$(ROOT)/bin/gouiaocr-ncnn-worker" "$(ROOT)/$(MODEL_CONFIG)"

build-go:
	mkdir -p dist
	$(GO) build $(GOFLAGS) -o dist/gouiaocr ./cmd/gouiaocr

build: models native build-go

test:
	$(GO) test ./...

run:
	@test -n "$(IMAGE)" || (echo 'Usage: make run IMAGE=path/to/image.png [MODEL=ppocrv6-tiny]' && exit 2)
	GOUIAOCR_MODEL_CONFIG="$(MODEL_CONFIG)" "$(BIN)" -image "$(IMAGE)" -json

serve:
	GOUIAOCR_MODEL_CONFIG="$(MODEL_CONFIG)" "$(BIN)" -server -port "$(if $(PORT),$(PORT),8088)"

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
	@test -n "$(IMAGE)" || (echo "Usage: make bench-single IMAGE=one.jpg [TRUTH=one.txt] [THREADS=1] [ROUNDS=3]" && exit 2)
	GOUIAOCR_MODEL_CONFIG="$(MODEL_CONFIG)" $(PYTHON) scripts/bench_single.py --bin "$(BIN)" --image "$(IMAGE)" --threads "$(THREADS)" --rounds "$(ROUNDS)" $(if $(TRUTH),--truth "$(TRUTH)",) $(if $(OUT),--out "$(OUT)",)

# Compare identical worker bytes using host libraries vs the private bin/lib bundle.
bench-bundle: build-go package-linux-amd64
	$(PYTHON) scripts/bench_bundle.py --bin "$(ROOT)/dist/gouiaocr" --system-worker "$(ROOT)/bin/gouiaocr-ncnn-worker" --bundled-worker "$(ROOT)/dist/packages/linux-amd64/bin/gouiaocr-ncnn-worker" --model-config "$(ROOT)/$(MODEL_CONFIG)" --images "$(ROOT)/$(IMAGE_DIR)" --threads "$(THREADS)" --rounds "$(ROUNDS)"

bench-model-bundle: build-go native model-bundle
	$(PYTHON) scripts/bench_model_bundle.py --bin "$(ROOT)/dist/gouiaocr" --worker "$(ROOT)/bin/gouiaocr-ncnn-worker" --model-config "$(ROOT)/$(MODEL_CONFIG)" --model-archive "$(ROOT)/bin/gouiaocr-models.tar.gz" --images "$(ROOT)/$(IMAGE_DIR)" --threads "$(THREADS)" --rounds "$(ROUNDS)"

clean:
	rm -rf dist bin/gouiaocr-ncnn-worker native/upstream/build-gouia native/ncnn/build-gouia

.PHONY: build-go-linux-amd64 build-go-linux-arm64 build-go-linux-arm32 build-go-windows-amd64 build-go-windows-arm64 build-go-all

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

NATIVE_WORKER ?=
NATIVE_RUNTIME_DIR ?=

.PHONY: package-linux-amd64 package-linux-arm64 package-linux-arm32 package-windows-amd64 package-windows-arm64 package-all

package-linux-amd64: build-go-linux-amd64 models native model-bundle
	GOUIAOCR_TARGET=linux-amd64 GOUIAOCR_GOOS=linux GOUIAOCR_GO_BINARY=$(ROOT)/dist/go/linux-amd64/gouiaocr GOUIAOCR_NATIVE_WORKER=$(ROOT)/bin/gouiaocr-ncnn-worker GOUIAOCR_NATIVE_RUNTIME_DIR=$(ROOT)/bin/lib GOUIAOCR_MODEL_DIR=$(ROOT)/$(MODEL_DIR) bash scripts/package_target.sh

package-linux-arm64: build-go-linux-arm64 models model-bundle
	GOUIAOCR_TARGET=linux-arm64 GOUIAOCR_GOOS=linux GOUIAOCR_GO_BINARY=$(ROOT)/dist/go/linux-arm64/gouiaocr GOUIAOCR_NATIVE_WORKER="$(if $(NATIVE_WORKER),$(NATIVE_WORKER),$(ROOT)/native/out/linux-arm64/gouiaocr-ncnn-worker)" GOUIAOCR_NATIVE_RUNTIME_DIR="$(NATIVE_RUNTIME_DIR)" GOUIAOCR_MODEL_DIR=$(ROOT)/$(MODEL_DIR) bash scripts/package_target.sh

package-linux-arm32: build-go-linux-arm32 models model-bundle
	GOUIAOCR_TARGET=linux-arm32 GOUIAOCR_GOOS=linux GOUIAOCR_GO_BINARY=$(ROOT)/dist/go/linux-arm32/gouiaocr GOUIAOCR_NATIVE_WORKER="$(if $(NATIVE_WORKER),$(NATIVE_WORKER),$(ROOT)/native/out/linux-arm32/gouiaocr-ncnn-worker)" GOUIAOCR_NATIVE_RUNTIME_DIR="$(NATIVE_RUNTIME_DIR)" GOUIAOCR_MODEL_DIR=$(ROOT)/$(MODEL_DIR) bash scripts/package_target.sh

package-windows-amd64: build-go-windows-amd64 models model-bundle
	GOUIAOCR_TARGET=windows-amd64 GOUIAOCR_GOOS=windows GOUIAOCR_GO_BINARY=$(ROOT)/dist/go/windows-amd64/gouiaocr.exe GOUIAOCR_NATIVE_WORKER="$(if $(NATIVE_WORKER),$(NATIVE_WORKER),$(ROOT)/native/out/windows-amd64/gouiaocr-ncnn-worker.exe)" GOUIAOCR_NATIVE_RUNTIME_DIR="$(NATIVE_RUNTIME_DIR)" GOUIAOCR_MODEL_DIR=$(ROOT)/$(MODEL_DIR) bash scripts/package_target.sh

package-windows-arm64: build-go-windows-arm64 models model-bundle
	GOUIAOCR_TARGET=windows-arm64 GOUIAOCR_GOOS=windows GOUIAOCR_GO_BINARY=$(ROOT)/dist/go/windows-arm64/gouiaocr.exe GOUIAOCR_NATIVE_WORKER="$(if $(NATIVE_WORKER),$(NATIVE_WORKER),$(ROOT)/native/out/windows-arm64/gouiaocr-ncnn-worker.exe)" GOUIAOCR_NATIVE_RUNTIME_DIR="$(NATIVE_RUNTIME_DIR)" GOUIAOCR_MODEL_DIR=$(ROOT)/$(MODEL_DIR) bash scripts/package_target.sh

package-all: package-linux-amd64 package-linux-arm64 package-linux-arm32 package-windows-amd64 package-windows-arm64


.PHONY: runtime-linux-amd64 runtime-linux-arm64 runtime-linux-arm32

# One archive for copying into Gouia. Its contents are rooted at bin/.
runtime-linux-amd64: models native model-bundle
	GOUIAOCR_TARGET=linux-amd64 GOUIAOCR_NATIVE_WORKER=$(ROOT)/bin/gouiaocr-ncnn-worker GOUIAOCR_NATIVE_RUNTIME_DIR=$(ROOT)/bin/lib bash scripts/package_runtime_assets.sh

runtime-linux-arm64: models model-bundle
	@test -n "$(NATIVE_WORKER)" -a -n "$(NATIVE_RUNTIME_DIR)" || { echo 'ARM64 requires NATIVE_WORKER and NATIVE_RUNTIME_DIR for the ARM64 C++ worker/runtime.' >&2; exit 2; }
	GOUIAOCR_TARGET=linux-arm64 GOUIAOCR_NATIVE_WORKER="$(NATIVE_WORKER)" GOUIAOCR_NATIVE_RUNTIME_DIR="$(NATIVE_RUNTIME_DIR)" bash scripts/package_runtime_assets.sh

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
	GOUIAOCR_TARGET=linux-arm32 GOUIAOCR_NATIVE_WORKER="$$WORKER_PATH" GOUIAOCR_NATIVE_RUNTIME_DIR="$$RUNTIME_PATH" bash scripts/package_runtime_assets.sh
