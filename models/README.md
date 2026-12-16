# 模型目录

每个模型独立一个目录，至少包含：

```text
models/<model-name>/
├── config.json       # 应提交到 Git：模型结构/路径/阈值配置
├── det.param         # 建议提交：体积小，记录网络结构
├── det.bin           # 不提交：模型权重，下载或用 Git LFS/Release 管理
├── rec.param         # 建议提交：体积小，记录网络结构
├── rec.bin           # 不提交：模型权重，下载或用 Git LFS/Release 管理
└── dict.txt          # 建议提交：必须与 rec 权重严格匹配
```

## 当前默认模型

- 名称：`ppocrv6-tiny`
- 后端：ncnn
- 检测模型：DBNet
- 识别模型：CRNN/CTC
- 字典：PP-OCRv6 Tiny 专用 6904 字符表；运行时 CTC 字典包含 blank 和 space，共 6906 行。

`config.json`、`.param`、`.bin` 和字典必须成套使用。不要只替换 `.bin`，也不要把 Paddle/ONNX 文件简单改名为 `.param/.bin`。

## 新增或升级模型

1. 新建独立目录，例如 `models/ppocrv6-tiny-r2/`。
2. 放入该模型配套的 det/rec `.param`、`.bin` 和字典。
3. 复制当前配置作为起点，然后按新模型导出的文件前缀、阈值和输入尺寸修改：

   ```bash
   cp models/ppocrv6-tiny/config.json models/ppocrv6-tiny-r2/config.json
   ```

4. 检查目录：

   ```bash
   make model-check MODEL=ppocrv6-tiny-r2
   ```

5. 测试该模型，不覆盖旧模型：

   ```bash
   MODEL=ppocrv6-tiny-r2 make run IMAGE=bench/images/sample.jpg
   MODEL=ppocrv6-tiny-r2 make bench-single IMAGE=bench/images/sample.jpg TRUTH=bench/ground-truth/sample.txt
   ```

只有网络结构与当前 C++ 解码器兼容的 ncnn 导出模型才可以直接替换。新架构如改变输入/输出 tensor 或后处理，需要同步更新 native worker。

## 默认下载器的可配置项

`make models MODEL=<name>` 会把当前 PP-OCRv6 Tiny 资产安装到 `models/<name>/`。下载来源/版本可通过环境变量调整：

- `GOUIAOCR_HF_REPO`、`GOUIAOCR_HF_REF`、`GOUIAOCR_HF_ENDPOINT`
- `GOUIAOCR_DET_BIN_FILE`、`GOUIAOCR_DET_PARAM_FILE`
- `GOUIAOCR_REC_BIN_FILE`、`GOUIAOCR_REC_PARAM_FILE`
- `GOUIAOCR_DET_BIN_SHA256`、`GOUIAOCR_REC_BIN_SHA256`
- 可选的 `GOUIAOCR_DET_PARAM_SHA256`、`GOUIAOCR_REC_PARAM_SHA256`
- `GOUIAOCR_TINY_DICT_URL`、`GOUIAOCR_DICT_SHA256`
- `GOUIAOCR_TINY_CHAR_LINES`、`GOUIAOCR_TINY_NCNN_KEYS`

下载器内置的哈希和 6904/6906 字典规则是当前 PP-OCRv6 Tiny 的默认值。换成不同模型时必须同步设置正确的校验值和字典长度；不要为了下载通过而关闭校验。

**Git 建议：** 提交 `config.json`、`.param`、`dict.txt`；默认忽略 `.bin` 权重。这样代码评审能看到模型结构/字典变更，大权重则由 `make models`、GitHub Release 或 Git LFS 管理。
