# GouiaOCR

**Go + ncnn + PP-OCRv6 Tiny 的轻量中文 OCR。** 目标是替代 `pytesseract/Tesseract`，而不是封装或调用它。

运行时不依赖 Python、Tesseract、pytesseract 或 ONNX Runtime。Go SDK 启动一个常驻 C++ ncnn worker，模型只初始化一次；图片通过二进制 stdin/stdout 协议传输，不写临时图片文件，也不会每张图片重新启动推理进程。

当前默认配置面向 CPU 和小内存设备：单线程、单请求、关闭方向分类器、检测长边 512、逐个文字区域识别、低内存 ncnn 选项。实际参数可在各自模型目录的 `config.json` 中调整。

## 当前实测基线

以下数据来自本项目维护者在 WSL 上使用同一批 **100 张图片**测得，双方均预热后各执行 3 轮，取中位数；GouiaOCR 1 个 ncnn 线程，Tesseract 限制为 1 个 OpenMP 线程。它是这台测试机的实测，不代表所有 CPU/机顶盒，也不代表识别准确率：

| 指标 | GouiaOCR ncnn | pytesseract + Tesseract | GouiaOCR 相对表现 |
|---|---:|---:|---:|
| 100 张总耗时 | **6.566 s** | 12.863 s | **约 1.96 倍快** |
| CPU 总时间（采样） | **6.74 s** | 11.10 s | **约少 39%** |
| 进程树峰值 PSS（采样） | **90.27 MiB** | 94.39 MiB | **约少 4.4%** |

PSS 是 Linux `/proc` 采样值，不是硬件级瞬时峰值。单张 `gt_9908.jpg` 的一次对比为 GouiaOCR 112.8 ms、Tesseract 168 ms；但该轮次曾混用 RSS fallback/PSS，不能用来下内存结论。该图的人工答案是 `堂县唐中括诊所`，GouiaOCR 输出 `堂县唐中括诊所\nH\n封保威`，说明主体文字识别正确但还有额外误检。**速度领先不代表准确率已经全面领先；准确率请用自己的标准答案集测 CER。**

## 主要功能

- Go SDK：`New`、`NewDefault`、`RecognizeBytes`、`RecognizeFile`、`RecognizeReader`、`Close`。
- 简单文本接口：`RecognizeText`、`RecognizeFileText`。
- 结果同时包含 `Text/AllText`、`Lines`、`Regions`、置信度和坐标框。
- 原生 worker 常驻，det/rec 模型初始化一次并重复使用。
- CLI：单图、目录、JSON、兼容旧版 `regions + allText` 格式。
- HTTP：`GET /health`、`POST /ocr`；multipart 大文件可落盘后直接通过 `io.ReadSeeker` 识别，避免 Go 再复制完整图片。
- 模型按目录独立管理，可通过 `MODEL`/`GOUIAOCR_MODEL_CONFIG` 切换。
- 可选性能对比：批量、单图、标准答案 CER、CPU 和进程树内存采样。

底层 C++ 推理基于 [Avafly/PaddleOCR-ncnn-CPP](https://github.com/Avafly/PaddleOCR-ncnn-CPP)，本项目固定上游 v0.3.1 和 ncnn 版本，见 `THIRD_PARTY.md`。PP-OCRv6 Tiny 使用独立 Tiny CTC 字典：6904 个字符，加 blank 和 space，共 6906 行。

## 1. Ubuntu / WSL 构建

需要 Ubuntu/WSL、Go 1.22+、CMake、C++17 编译器、OpenCV 开发包和 OpenMP。构建脚本会下载并编译 ncnn（CPU/OpenMP，Vulkan 关闭），然后构建常驻 worker。

```bash
sudo apt update
sudo apt install -y \
  build-essential cmake git curl ca-certificates pkg-config \
  libopencv-dev libomp-dev perl python3

cd ~/GouiaOCR

# 一条命令完成：模型（只下载 Tiny 文件）、ncnn/C++ worker、Go CLI
make build
```

也可以分步骤执行：

```bash
make deps       # 安装构建依赖（已有依赖可跳过）
make models     # 下载约 3.1 MB Tiny 模型资产 + 字典
make model-bundle # 打包成 bin/gouiaocr-models.tar.gz（跨平台通用）
make native     # 编译 ncnn 和 C++ worker
make build-go   # 编译 Go CLI
make test       # Go 单元测试
make model-check
```

构建内存较小的机器建议限制并行任务：

```bash
GOUIAOCR_JOBS=2 make native
```

Ubuntu 22.04/24.04 的 OpenCV 4.6 可能没有单独的 `opencv2/core/matx.inl.hpp`，构建脚本会给上游可选 include 加兼容保护。该补丁解决头文件缺失，不代表所有 OpenCV 4.6 与上游 4.11 API 都完全等价。若后续遇到其他 OpenCV API 编译错误，应按实际报错处理。

### GitHub 源码下载

构建需要获取 ncnn 和 OCR 上游源码。默认下载脚本支持 HTTPS 镜像回退；如果 WSL 已配置 GitHub SSH Key，可以试：

```bash
ssh -T git@github.com
GOUIAOCR_GIT_TRANSPORT=ssh make native
```

SSH 不保证一定比 HTTPS 快；浅克隆、固定 tag 和本地源码缓存才是减少重复下载的主要手段。

## 2. 运行 OCR

```bash
# 单张图片
./dist/gouiaocr -image ./screen.png

# 输出完整 JSON（含文字框、坐标、置信度）
./dist/gouiaocr -image ./screen.png -json

# 兼容原 Gouia 结果结构：regions + allText
./dist/gouiaocr -image ./screen.png -compat

# 批量目录
./dist/gouiaocr -dir ./bench/images -threads 1 -workers 1 -compat
```

兼容 JSON 示例：

```json
{
  "regions": [
    {
      "text": "设置",
      "centerX": 120,
      "centerY": 50,
      "accuracy": 96.2,
      "box": [80, 30, 160, 70]
    }
  ],
  "allText": "设置"
}
```

`box` 顺序为 `[left, top, right, bottom]`，`accuracy` 为百分比（0–100）。坐标映射回原图坐标。

## 3. 集成到 Gouia（推荐方式）

**只初始化一次 OCR Service，长期复用；不要在每次截图时创建 `ocr.Engine`。** 一个 Engine 对应一个常驻 ncnn worker，模型只加载一次。Gouia 可以直接复用本仓库的 adapter 示例，避免重复写封装。

### 引入本地源码

在 Gouia 的 `go.mod` 所在目录执行（路径换成你的实际目录）：

```bash
go mod edit -require=github.com/yyszone/gouiaocr@v0.0.0
go mod edit -replace=github.com/yyszone/gouiaocr=/home/yys/GouiaOCR
go mod tidy
```

### 最简单的调用方式

```go
package utils

import (
    "context"

    "github.com/yyszone/gouiaocr/adapter"
    "github.com/yyszone/gouiaocr/ocr"
)

// 在 Gouia 启动时调用一次，并保存到应用级结构体/服务容器。
var OCR *adapter.Service

func InitOCR() error {
    service, err := adapter.New()
    if err != nil {
        return err
    }
    OCR = service
    return nil
}

// 设备截图已经在内存中：直接识别并返回文字、框坐标和置信度。
func RecognizeScreenshot(ctx context.Context, screenshot []byte) (string, error) {
    result, err := OCR.RecognizeBytes(ctx, screenshot)
    if err != nil {
        return "", err
    }
    return result.AllText, nil
}

// 如果后续要点击识别到的文字，使用完整结果获取区域坐标。
func RecognizeScreenshotRegions(ctx context.Context, screenshot []byte) ([]ocr.Region, error) {
    result, err := OCR.RecognizeBytes(ctx, screenshot)
    if err != nil {
        return nil, err
    }
    return result.Regions, nil
}

// Gouia 退出时调用一次，关闭 worker 并释放模型资源。
func CloseOCR() error {
    if OCR == nil {
        return nil
    }
    return OCR.Close()
}
```

如果只需要纯文本，也可以直接使用更短的底层接口：

```go
text, err := engine.RecognizeText(ctx, screenshotBytes)
```

截图保存为文件时用 `RecognizeFile`，multipart 上传文件用 `RecognizeReader`，都避免 Go 再复制整张压缩图片。`adapter/ocr.go` 提供 `RecognizeBytes`、`RecognizeFile`、`RecognizeReader`、`RecognizeText` 和 `Close`。

**路径配置：** Gouia 的工作目录可能与 OCR 文件目录不同，部署时建议使用绝对路径：

```bash
export GOUIAOCR_WORKER=/opt/gouia/ocr/bin/gouiaocr-ncnn-worker
export GOUIAOCR_MODEL_CONFIG=/opt/gouia/ocr/models/ppocrv6-tiny/config.json
export GOUIAOCR_THREADS=1
export GOUIAOCR_WORKERS=1
```

### Go API 速查

| 方法 | 用途 |
|---|---|
| `adapter.New()` | 创建常驻 Gouia OCR 服务 |
| `engine.RecognizeBytes(ctx, b)` | 内存截图，返回文字、坐标和置信度 |
| `engine.RecognizeFile(ctx, path)` | 文件截图，流式传输 |
| `engine.RecognizeReader(ctx, r)` | `io.ReadSeeker`，包括 multipart 文件 |
| `engine.RecognizeText(ctx, b)` | 只返回拼接文本 |
| `engine.RecognizeFileText(ctx, path)` | 文件形式，只返回文本 |
| `service.Close()` | 关闭常驻 worker，释放模型资源 |

## 4. HTTP API

启动：

```bash
./dist/gouiaocr -server -port 8088
```

请求：

```bash
curl -F 'image=@screen.png' http://127.0.0.1:8088/ocr
curl -F 'image=@screen.png' 'http://127.0.0.1:8088/ocr?format=compat'
curl http://127.0.0.1:8088/health
```

HTTP 上传使用 `multipart.File` 的 `io.ReadSeeker` 接口交给引擎。超过 multipart 内存阈值的文件由 Go 标准库暂存到临时文件，减少整张图片在 Go 堆中的额外副本。请求结束会清理 multipart 临时文件。

## 5. 模型升级与切换

模型文件必须和对应的 `config.json`、字典成套放置。开发目录仍使用普通模型目录：

```text
models/ppocrv6-tiny/
├── config.json
├── det.param
├── det.bin
├── rec.param
├── rec.bin
└── dict.txt
```

发布时运行 `make model-bundle`，将这六个文件及 SHA256 清单合并为一个跨平台通用文件：

```text
bin/gouiaocr-models.tar.gz
```

所有 Linux/Windows amd64、arm64、ARM32 发布包都复制这同一个模型包。模型是纯数据，与 CPU 架构无关；原生 Worker 和动态库仍需按平台分别构建。首次启动自动校验并解压到用户缓存目录，后续启动直接复用，不会在每次 OCR 时解压。

### 下载当前 PP-OCRv6 Tiny 到独立版本目录

```bash
make models MODEL=ppocrv6-tiny-r2
make model-check MODEL=ppocrv6-tiny-r2
```

默认下载器只下载当前 PP-OCRv6 Tiny 资产，支持 Hugging Face 镜像、官方源和代理回退，不下载 231 MB 的全量 Release 压缩包。`MODEL` 只是目标目录名称；若换了不同模型仓库/文件/字典，必须同步设置 `models/README.md` 中列出的文件名、SHA256、字典行数和模型配置。

### 运行时切换版本

```bash
MODEL=ppocrv6-tiny-r2 make run IMAGE=bench/images/sample.jpg
MODEL=ppocrv6-tiny-r2 make bench-single IMAGE=bench/images/sample.jpg
```

或直接指定：

```bash
./dist/gouiaocr \
  -model-config models/ppocrv6-tiny-r2/config.json \
  -image screen.png -json
```

也可以通过 `GOUIAOCR_MODEL_CONFIG` 设置默认模型路径。模型配置由 `ocr.New` 读取并生成临时运行配置，`infer_threads` 会按 `-threads`/环境变量覆盖。

**重要：** 新模型必须导出为当前 C++ worker 支持的 ncnn 网络结构和 tensor 名称。将 ONNX、Paddle `.pdmodel` 改名为 `.param/.bin` 不会完成转换；若新模型改变 DBNet/CRNN 架构或解码逻辑，需要同时更新 native worker。

## Linux 免安装运行包（自动收集原生动态库）

Linux `make native` 会将 Worker 依赖的非 glibc 动态库收集到 `bin/lib/`，包括 OpenCV、ncnn、OpenMP、C++ runtime 以及 OpenCV 编解码器的传递依赖。`make package-linux-amd64` 会把 Worker、`bin/lib/` 和模型一起打入发布包；目标电脑不需要另外安装 OpenCV、ncnn、OpenMP 或 Tesseract。

```bash
# 在 Linux/WSL 构建机上执行
make models
make native
make runtime-check
make package-linux-amd64
```

发布包目录为 `dist/packages/linux-amd64/`，运行：

```bash
cd dist/packages/linux-amd64
./run.sh -image /path/to/screen.png -json
```

也可以直接将整个目录复制到 NAS/其他电脑，不要只复制 `gouiaocr` 或 Worker。打包脚本会扫描 `ldd` 的完整依赖闭包，并跳过 glibc 和 ELF loader；**Linux 目标机仍然必须有兼容版本的 glibc/动态加载器**。为照顾较老的发行版，应在较老的基线系统（例如较老版本的 Ubuntu/Debian）构建，再到较新的 Arch/NAS 测试。打包时会打印依赖包体积和检测到的 GLIBC 符号版本。

构建后会执行 `ldd` 检查；打包目标与构建机架构相同时，还会真正启动 Worker 并验证模型 READY 握手。跨架构包无法在当前主机上执行握手，必须在对应目标设备上测试。

### 打包前后性能对照

```bash
make bench-bundle IMAGE_DIR=bench/images THREADS=1 ROUNDS=5
```

该测试使用相同 Go CLI、相同 Worker 二进制、相同模型和图片，交替比较“依赖宿主机安装的动态库”和“使用发布包 `bin/lib/` 中的私有动态库”，报告 5 轮中位数、CPU、进程树 PSS/RSS 和输出一致性。它衡量的是运行库打包带来的加载/启动开销，不是不同机器之间的绝对性能对比。NAS 上的真实速度仍建议使用 `make bench-memory IMAGE_DIR=bench/images`，并在同一台机器、同一批图片、同样线程数下记录结果。

## 6. 性能与精度测试

OCR 运行时完全不需要 Python/Tesseract。下面这些包只用于可选基准测试，把 pytesseract/Tesseract 当作外部对照组。

### 安装对照环境（只需一次）

```bash
sudo apt install -y tesseract-ocr tesseract-ocr-chi-sim python3-venv python3-full
make bench-setup
```

`make bench-setup` 会创建 `.venv` 并安装可选测试依赖。Makefile 会自动优先使用 `.venv/bin/python`，无需每次手动 `source .venv/bin/activate`。OCR 正常运行不需要这些 Python/Tesseract 测试依赖。

准备图片目录 `bench/images/`。建议使用真实手机/机顶盒截图；想测精度时，在 `bench/ground-truth/` 给图片创建同名 UTF-8 文本，例如 `screen01.jpg` 对应 `screen01.txt`。测试图片和人工答案通常不要提交到公共 Git 仓库。

### 批量公平对比（速度、CPU、进程树内存）

```bash
make bench-compare IMAGE_DIR=bench/images THREADS=1
```

双方使用相同图片集、预热后各测 3 轮、取中位数。GouiaOCR 包含 Go + ncnn worker 进程树；Tesseract 包含 Python + Tesseract CLI 子进程。内存会在所有轮次/两个引擎之间选用同一种指标：若所有采样都能读取 PSS，就统一用 PSS；否则统一回退 RSS，**不会把 PSS 和 RSS 混在一个中位数里**。

### 单张图片（文本、CER、速度、CPU、内存）

```bash
make bench-single \
  IMAGE=bench/images/gt_9908.jpg \
  TRUTH=bench/ground-truth/gt_9908.txt \
  THREADS=1 ROUNDS=5
```

不提供 `TRUTH` 时只计算两个 OCR 输出的一致度，不代表识别准确率。提供人工答案后计算 CER（字符错误率）和字符准确率。空格/换行会先做统一规范化；标点保留。置信度口径由各引擎自行定义，不能直接当作准确率比较。

### 单文件模型包启动开销

模型权重和字典与 CPU 架构无关。发布时 `make model-bundle` 会生成唯一的 `bin/gouiaocr-models.tar.gz`，Linux amd64/arm64/ARM32 与 Windows 包可以复制同一个文件。引擎首次启动时校验 SHA256 并解压到用户缓存；后续启动复用缓存，不会在每次 OCR 时解压。可测量首次解压和缓存命中的启动开销：

```bash
make bench-model-bundle IMAGE_DIR=bench/images THREADS=1 ROUNDS=5
```

测试会比较普通模型目录、首次使用单文件模型包、缓存命中三种模式，并检查 OCR 输出是否完全一致。

### 低内存配置测试

```bash
make bench-memory IMAGE_DIR=bench/images
```

脚本测 1/2/4 线程，记录 Go 父进程 + ncnn worker 的进程树内存和耗时。当前机顶盒方向推荐从 `THREADS=1` 开始；你之前的低内存测试显示 2/4 线程并没有带来更好的吞吐。

测试报告都会写入 `bench/` 下的 JSON/日志目录，已加入 `.gitignore`，不会污染源码提交。

## 7. 哪些文件应该提交到 Git？

**建议提交：**

- Go 源码：`ocr/`、`adapter/`、`cmd/`、`examples/`。
- 原生 worker 源码：`native/worker.cpp`。
- 构建、模型下载、模型校验、性能测试脚本：`scripts/`。
- `Makefile`、`go.mod`、存在时的 `go.sum`。
- `models/<model>/config.json`、小型 `.param`、`dict.txt` 和模型说明；它们用于记录模型结构和 CTC 字典版本。
- `README.md`、`LICENSE`、`NOTICE`、`THIRD_PARTY.md`。
- 安全、可公开且可复现的人工标准答案可以按需提交；默认 `.gitignore` 忽略它们，确认可公开后用 `git add -f bench/ground-truth/xxx.txt` 选择性提交。

**不要提交：**

- `models/*/*.bin` 等大模型权重（建议使用模型下载器、Release 附件或 Git LFS）。
- `native/ncnn/`、`native/upstream/`：第三方 Git clone，不是本项目源码。
- `native/deps/`、`native/**/build-*`、`bin/`、`dist/`：编译产物和本机运行库。
- `.cache/`、`.venv/`、`venv/`、`__pycache__/`。
- `bench/images/`：真实截图、私人或业务数据。
- `bench/ground-truth/*.txt`：默认忽略的测试答案，可按需选择性提交。
- `bench/*results*`、`*.log`、`*.tmp`：机器相关的性能报告和临时文件。

查看哪些文件会被忽略：

```bash
git status --short
git check-ignore -v native/ncnn models/ppocrv6-tiny/det.bin .venv bench/images/example.jpg
```

## 8. 线程、模型参数与性能建议

- 默认 `Threads=1`、`Workers=1`，适合内存小的机顶盒。
- `-threads 2` 可作为桌面设备的可选测试，不要假定线程越多越快；低内存模式下线程数增加可能导致调度开销和内存上升。
- `det.max_side_len=512` 是当前低内存默认值；调高到 640/736 可能保留更多小字，但增加检测张量和耗时。
- 方向分类 `cls.enable=false`，默认不加载 angle 模型。
- worker 的 `Convolution 1d input compatibility path is deprecated` 是 ncnn 对旧模型层表达的迁移建议，不是推理失败；模型目前可正常运行。后续若要消除，需要验证 `.param` 转换后输出完全一致，不能直接文本替换权重。

## 9. 平台说明

Go 前端可交叉编译 Linux amd64/arm64/ARMv7 和 Windows amd64/arm64；但 ncnn C++ worker、OpenCV 和动态库必须针对目标系统/架构单独构建。`make native` 只构建当前主机平台。不能只交叉编译 Go 文件就得到可运行的目标 OCR 完整包。

Linux 目标运行时由 `make native` 自动收集 ncnn/OpenCV 及其非 glibc 传递依赖到 `bin/lib/`。glibc 和 ELF loader 仍使用目标系统版本。`make package-linux-amd64` 会打包当前主机 Worker 和运行库；其他架构须先准备目标 Worker 和对应运行库，再设置 `NATIVE_WORKER`、`NATIVE_RUNTIME_DIR`。

```bash
make build-go-all
make package-linux-arm64 NATIVE_WORKER=/path/to/arm64/worker NATIVE_RUNTIME_DIR=/path/to/arm64/lib
```

## 10. Gouia 单文件运行时包

Gouia 本身只需要复制一个与目标平台匹配的运行时压缩包。压缩包解压到 Gouia 程序根目录，自动得到 `bin/gouiaocr-ncnn-worker`、`bin/lib/` 和 `bin/gouiaocr-models.tar.gz`；不需要逐个复制模型文件，也不需要用户手动 `chmod`。

Linux amd64（在当前 Linux amd64 构建机执行）：

```bash
make runtime-linux-amd64
```

输出：`dist/runtime-packages/gouiaocr-runtime-linux-amd64.tar.gz`。

ARM32/ARMv7：在 ARMv7 Linux 设备上可直接执行：

```bash
make runtime-linux-arm32
```

这会在该 ARMv7 设备上原生构建 ncnn Worker、收集同架构运行库并生成单文件包。若从 x86 主机交叉打包，必须先准备 ARM32 C++ Worker 和 ARM32 运行库：

```bash
make runtime-linux-arm32 NATIVE_WORKER=/path/to/armhf/gouiaocr-ncnn-worker NATIVE_RUNTIME_DIR=/path/to/armhf/lib
```

Go ARM32 可交叉编译，但 C++ Worker、OpenCV、ncnn 和动态库必须为 ARM32 目标构建。单文件包不包含 glibc/ELF loader；目标 Linux 必须提供兼容的 glibc。

解压到 Gouia 根目录：

```bash
tar -xzf gouiaocr-runtime-linux-amd64.tar.gz
```

首次启动会自动修复 Worker 的 Unix 执行权限（如果文件系统允许），并自动校验/解压模型包到用户缓存。

## 11. 版本与第三方说明

当前源码版本见 `VERSION`。上游来源、固定 tag、依赖许可和模型来源见 `THIRD_PARTY.md`。如果升级 ncnn 或 PaddleOCR-ncnn-CPP，请保留 tag、更新构建补丁，并重新运行：

```bash
make test
make native
make build-go
make bench-compare IMAGE_DIR=bench/images THREADS=1
make bench-single IMAGE=bench/images/gt_9908.jpg TRUTH=bench/ground-truth/gt_9908.txt
```

任何性能结果只对记录的硬件、系统、图片集和参数有效；请在最终目标机顶盒上重新跑基准。

## Gouia 组件运行包发布（B2 / R2）

GouiaOCR 支持将各平台运行时压缩包直接发布到 Gouia 使用的对象存储。

上传使用 Gouia 项目中的 `component-upload` 工具，与 Gouia 主程序共用对象存储配置和组件 Manifest 协议。

### 1. 运行包与平台对应关系

| Gouia 平台标识 | 运行包文件 | 说明 |
|---|---|---|
| `linux-amd64` | `gouiaocr-linux-amd64.tar.gz` | Linux x86-64 |
| `linux-arm` | `gouiaocr-linux-arm32.tar.gz` | Linux ARMv7 32 位 |
| `linux-arm64` | `gouiaocr-runtime-linux-arm64.tar.gz` | Linux ARM64 |

**注意：**

- `linux-arm32` 是压缩包文件名中的架构描述。
- Gouia 使用 Go 的 `runtime.GOARCH` 识别 ARM32，实际平台标识为 `linux-arm`。
- 上传 ARM32 时必须使用 `--platform linux-arm`，否则 Gouia 的自动更新程序无法按当前平台找到对应 Manifest。
- ARM64 的运行包文件名虽然带有 `runtime-`，平台标识仍然是 `linux-arm64`。

### 2. 对象存储配置

默认复用 Gouia 项目的配置文件：

```text
~/gouia/.env.storage
```

Makefile 按以下顺序查找：

1. 手动指定的 `ENV_FILE`
2. `$(GOUIA_DIR)/.env.storage`
3. 当前 GouiaOCR 项目目录下的 `.env.storage`

默认 Gouia 路径：

```makefile
GOUIA_DIR ?= $(HOME)/gouia
```

如果 Gouia 项目迁移到其他目录，可以执行：

```bash
make upload-runtime GOUIA_DIR=/opt/gouia
```

### 3. 编译上传工具

首次使用前，确保 Gouia 项目已经编译组件上传器：

```bash
cd ~/gouia
make
```

检查：

```bash
ls -lh ~/gouia/bin/component-upload
```

也可以在 GouiaOCR 项目中执行：

```bash
make uploader
```

### 4. 上传 AMD64 运行包

WSL 默认使用 AMD64：

```bash
cd ~/GouiaOCR
make runtime-linux-amd64
make upload-runtime
```

等价于：

```bash
make runtime-linux-amd64 
make upload-runtime OCR_PLATFORM=linux-amd64
```

上传文件：

```text
dist/packages/gouiaocr-linux-amd64.tar.gz
```

### 5. 上传 ARM32 / ARM64 运行包

上传 ARM32：

```bash
make upload-runtime OCR_PLATFORM=linux-arm
```

实际读取：

```text
dist/packages/gouiaocr-linux-arm32.tar.gz
```

上传 ARM64：

```bash
make upload-runtime OCR_PLATFORM=linux-arm64
```

实际读取：

```text
dist/packages/gouiaocr-runtime-linux-arm64.tar.gz
```

上传命令只读取已经生成的运行包，不会在 WSL 上重新构建 ARM32 或 ARM64 原生 Worker。

### 6. 上传所有已有平台包

```bash
make upload-runtime-all
```

该目标会依次检查 AMD64、ARM32、ARM64 运行包：

- 文件存在：检查 SHA256，必要时上传。
- 文件不存在：提示并跳过。
- 已有本地上传记录且 SHA256 未变化：跳过。
- SHA256 变化：重新上传并更新 Manifest。

### 7. 强制重新上传

正常情况下不需要强制上传。

如果需要重新发布同一份文件：

```bash
make upload-runtime OCR_PLATFORM=linux-amd64 OCR_FORCE_UPLOAD=1
```

ARM32：

```bash
make upload-runtime OCR_PLATFORM=linux-arm OCR_FORCE_UPLOAD=1
```

### 8. 上传记录

上传成功后，本地生成：

```text
.upload-state/
├── gouiaocr-linux-amd64.sha256
├── gouiaocr-linux-arm.sha256
└── gouiaocr-linux-arm64.sha256
```

该目录已加入 `.gitignore`，不会提交到 Git。

**去重说明：** 当前 SHA256 去重记录保存在本地。如果删除 `.upload-state/` 或换一台电脑，仍可能重新上传相同文件。它不是跨设备的远端去重机制。

### 9. 远端目录结构

组件上传器统一发布到：

```text
备份/components/gouiaocr/
├── linux-amd64/
│   ├── gouiaocr-linux-amd64.tar.gz
│   └── manifest.json
├── linux-arm/
│   ├── gouiaocr-linux-arm32.tar.gz
│   └── manifest.json
└── linux-arm64/
    ├── gouiaocr-runtime-linux-arm64.tar.gz
    └── manifest.json
```

Manifest 保存版本、平台、文件大小和 SHA256 等信息。

Gouia 更新程序根据当前设备平台读取对应 Manifest，下载压缩包，校验 SHA256，然后解压到 Gouia 根目录。

### 10. 更新生效

OCR 运行包更新后，Worker 文件和动态库会被替换。

如果 Gouia 已经启动了常驻 OCR Worker，需要重启 Gouia 服务，让新 Worker 进程生效。


### 11. 版本
- 如果你想把当前代码正式发布为 v1.3.4，建议这样操作：
```bash
cd ~/GouiaOCR

# 确认工作区干净
git status

# 创建新版本标签
git tag -a v1.3.4 -m "GouiaOCR v1.3.4"

# 查看版本
git describe --tags --always

# 推送提交和标签
git push origin HEAD
git push origin v1.3.4
```