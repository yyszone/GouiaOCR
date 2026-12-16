package ocr

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
)

var (
	ErrClosed       = errors.New("gouiaocr: engine is closed")
	ErrImageTooBig  = errors.New("gouiaocr: image exceeds configured limit")
	ErrInvalidImage = errors.New("gouiaocr: unsupported or invalid image")
)

type Config struct {
	WorkerPath       string
	ModelConfigPath  string
	ModelArchivePath string
	Threads          int
	Workers          int
	MaxImageBytes    int64
	MaxImagePixels   int64
}

type Point struct {
	X float32 `json:"x"`
	Y float32 `json:"y"`
}

type Line struct {
	Text       string   `json:"text"`
	Confidence float32  `json:"confidence"`
	Points     [4]Point `json:"points"`
	Box        [4]int   `json:"box"`
}

// Region preserves the legacy GouiaOCR-compatible result format.
type Region struct {
	Text     string  `json:"text"`
	CenterX  float64 `json:"centerX"`
	CenterY  float64 `json:"centerY"`
	Accuracy float64 `json:"accuracy"`
	Box      [4]int  `json:"box"`
}

type Result struct {
	Text    string   `json:"text"`
	AllText string   `json:"allText"`
	Lines   []Line   `json:"lines"`
	Regions []Region `json:"regions"`
}

// OCRResult and OCRRegion are aliases for callers migrating from the old API.
type OCRResult = Result
type OCRRegion = Region

type workerReply struct {
	Ready   bool   `json:"ready"`
	Error   string `json:"error"`
	Backend string `json:"backend"`
	Result
}

type cappedLog struct {
	mu   sync.Mutex
	data []byte
}

func (b *cappedLog) Write(p []byte) (int, error) {
	const limit = 64 << 10
	n := len(p)
	b.mu.Lock()
	defer b.mu.Unlock()
	if n >= limit {
		b.data = append(b.data[:0], p[n-limit:]...)
		return n, nil
	}
	if excess := len(b.data) + n - limit; excess > 0 {
		copy(b.data, b.data[excess:])
		b.data = b.data[:len(b.data)-excess]
	}
	b.data = append(b.data, p...)
	return n, nil
}

func (b *cappedLog) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return string(append([]byte(nil), b.data...))
}

type Engine struct {
	cmd      *exec.Cmd
	stdin    io.WriteCloser
	stdout   *bufio.Reader
	ioMu     sync.Mutex
	workers  chan struct{}
	maxByte  int64
	maxPix   int64
	closed   bool
	tempCfg  string
	modelDir string
}

func DefaultConfig() Config {
	return Config{
		WorkerPath:       filepath.Join("bin", workerBinaryName()),
		ModelConfigPath:  filepath.Join("models", "ppocrv6-tiny", "config.json"),
		ModelArchivePath: filepath.Join("bin", "gouiaocr-models.tar.gz"),
		Threads:          1,
		Workers:          1,
		MaxImageBytes:    20 << 20,
		MaxImagePixels:   24_000_000,
	}
}

func workerBinaryName() string {
	if os.PathSeparator == '\\' {
		return "gouiaocr-ncnn-worker.exe"
	}
	return "gouiaocr-ncnn-worker"
}

// NewDefault creates an engine using ConfigFromEnv and the built-in defaults.
// Keep the returned Engine for the lifetime of the host application so the
// native ncnn process and model weights are initialized only once.
func NewDefault() (*Engine, error) {
	return New(ConfigFromEnv())
}

func New(cfg Config) (*Engine, error) {
	defaults := DefaultConfig()
	if cfg.WorkerPath == "" {
		cfg.WorkerPath = defaults.WorkerPath
	}
	if cfg.ModelConfigPath == "" {
		cfg.ModelConfigPath = defaults.ModelConfigPath
	}
	if cfg.ModelArchivePath == "" {
		cfg.ModelArchivePath = defaults.ModelArchivePath
	}
	if cfg.Threads < 1 {
		cfg.Threads = defaults.Threads
	}
	if cfg.Workers < 1 {
		cfg.Workers = defaults.Workers
	}
	if cfg.MaxImageBytes <= 0 {
		cfg.MaxImageBytes = defaults.MaxImageBytes
	}
	if cfg.MaxImagePixels <= 0 {
		cfg.MaxImagePixels = defaults.MaxImagePixels
	}

	workerPath := ResolvePath(cfg.WorkerPath)
	if st, err := os.Stat(workerPath); err != nil || st.IsDir() {
		return nil, fmt.Errorf("gouiaocr: ncnn worker not found: %s (install the platform-specific Worker under bin/)", workerPath)
	}
	if err := ensureWorkerExecutable(workerPath); err != nil {
		return nil, err
	}
	configPath, err := resolveModelConfigPath(cfg.ModelConfigPath, cfg.ModelArchivePath)
	if err != nil {
		return nil, err
	}

	modelDir, tempConfig, err := prepareRuntimeConfig(configPath, cfg.Threads)
	if err != nil {
		return nil, err
	}
	cleanup := func() { _ = os.Remove(tempConfig) }

	cmd := exec.Command(workerPath, tempConfig)
	cmd.Dir = modelDir
	// Keep ncnn compatibility suggestions out of normal task logs, but retain
	// stderr so a worker that exits before READY reports the real loader error.
	var stderrLog cappedLog
	if os.Getenv("GOUIAOCR_VERBOSE") == "1" {
		cmd.Stderr = io.MultiWriter(os.Stderr, &stderrLog)
	} else {
		cmd.Stderr = &stderrLog
	}
	if os.PathSeparator != '\\' {
		libDir := filepath.Join(filepath.Dir(workerPath), "lib")
		if st, statErr := os.Stat(libDir); statErr == nil && st.IsDir() {
			cmd.Env = append(os.Environ(), "LD_LIBRARY_PATH="+libDir+string(os.PathListSeparator)+os.Getenv("LD_LIBRARY_PATH"))
		}
	}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		cleanup()
		return nil, fmt.Errorf("gouiaocr: create worker stdin: %w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		cleanup()
		return nil, fmt.Errorf("gouiaocr: create worker stdout: %w", err)
	}
	if err := cmd.Start(); err != nil {
		cleanup()
		return nil, fmt.Errorf("gouiaocr: start ncnn worker: %w", err)
	}

	reader := bufio.NewReaderSize(stdout, 16<<10)
	readyLine, err := reader.ReadBytes('\n')
	if err != nil {
		_ = cmd.Process.Kill()
		waitErr := cmd.Wait()
		cleanup()
		detail := strings.TrimSpace(stderrLog.String())
		if detail == "" {
			detail = "worker exited before sending READY; check its CPU architecture, shared libraries, model files and memory"
		}
		return nil, fmt.Errorf("gouiaocr: ncnn worker did not become ready: %w (exit=%v); stderr: %s", err, waitErr, detail)
	}
	var ready workerReply
	if err := json.Unmarshal(bytes.TrimSpace(readyLine), &ready); err != nil || !ready.Ready {
		_ = cmd.Process.Kill()
		waitErr := cmd.Wait()
		cleanup()
		detail := strings.TrimSpace(stderrLog.String())
		if ready.Error != "" {
			if detail != "" {
				return nil, fmt.Errorf("gouiaocr: ncnn worker initialization: %s (exit=%v); stderr: %s", ready.Error, waitErr, detail)
			}
			return nil, fmt.Errorf("gouiaocr: ncnn worker initialization: %s (exit=%v)", ready.Error, waitErr)
		}
		if detail != "" {
			return nil, fmt.Errorf("gouiaocr: invalid ncnn worker handshake: %s (exit=%v); stderr: %s", strings.TrimSpace(string(readyLine)), waitErr, detail)
		}
		return nil, fmt.Errorf("gouiaocr: invalid ncnn worker handshake: %s (exit=%v)", strings.TrimSpace(string(readyLine)), waitErr)
	}

	return &Engine{
		cmd: cmd, stdin: stdin, stdout: reader,
		workers: make(chan struct{}, cfg.Workers),
		maxByte: cfg.MaxImageBytes, maxPix: cfg.MaxImagePixels,
		tempCfg: tempConfig, modelDir: modelDir,
	}, nil
}

// ensureWorkerExecutable repairs execute bits lost when a package was copied
// through filesystems or archive tools that do not preserve Unix permissions.
// Windows does not use Unix executable mode bits.
func ensureWorkerExecutable(path string) error {
	if os.PathSeparator == '\\' {
		return nil
	}
	st, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("gouiaocr: stat worker %s: %w", path, err)
	}
	if st.Mode().Perm()&0o111 != 0 {
		return nil
	}
	mode := st.Mode().Perm() | 0o111
	if err := os.Chmod(path, mode); err != nil {
		return fmt.Errorf("gouiaocr: worker is not executable and automatic chmod failed for %s: %w", path, err)
	}
	st, err = os.Stat(path)
	if err != nil || st.Mode().Perm()&0o111 == 0 {
		if err == nil {
			err = errors.New("execute permission is still missing")
		}
		return fmt.Errorf("gouiaocr: worker execute permission unavailable for %s: %w", path, err)
	}
	return nil
}

func prepareRuntimeConfig(path string, threads int) (string, string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", "", fmt.Errorf("gouiaocr: read model config: %w", err)
	}
	var root map[string]any
	if err := json.Unmarshal(data, &root); err != nil {
		return "", "", fmt.Errorf("gouiaocr: invalid model config JSON: %w", err)
	}
	sections := make(map[string]map[string]any, 3)
	for _, section := range []string{"det", "cls", "rec"} {
		value, ok := root[section].(map[string]any)
		if !ok {
			return "", "", fmt.Errorf("gouiaocr: model config missing object %q", section)
		}
		sections[section] = value
		value["infer_threads"] = threads
		if section == "cls" || section == "rec" {
			// Low-memory streaming recognizes one crop at a time. Keep the
			// outer crop-parallel loop single-threaded; ncnn infer_threads
			// controls the actual model parallelism.
			value["reco_threads"] = 1
		}
	}

	modelDir, err := filepath.Abs(filepath.Dir(path))
	if err != nil {
		return "", "", err
	}
	resolveModelPath := func(value any) string {
		prefix, _ := value.(string)
		if prefix == "" {
			return ""
		}
		if !filepath.IsAbs(prefix) {
			prefix = filepath.Join(modelDir, prefix)
		}
		return filepath.Clean(prefix)
	}
	checkModel := func(section string, required bool) error {
		prefix := resolveModelPath(sections[section]["model_path"])
		if prefix == "" {
			if required {
				return fmt.Errorf("gouiaocr: %s.model_path is empty in model config", section)
			}
			return nil
		}
		for _, ext := range []string{".param", ".bin"} {
			file := prefix + ext
			if st, statErr := os.Stat(file); statErr != nil || st.IsDir() {
				return fmt.Errorf("gouiaocr: missing ncnn model file: %s", file)
			}
		}
		return nil
	}
	if err := checkModel("det", true); err != nil {
		return "", "", err
	}
	if err := checkModel("rec", true); err != nil {
		return "", "", err
	}
	if enabled, _ := sections["cls"]["enable"].(bool); enabled {
		if err := checkModel("cls", true); err != nil {
			return "", "", err
		}
	}
	dictPath := resolveModelPath(sections["rec"]["keys_path"])
	if dictPath == "" {
		return "", "", errors.New("gouiaocr: rec.keys_path is empty in model config")
	}
	if st, statErr := os.Stat(dictPath); statErr != nil || st.IsDir() {
		return "", "", fmt.Errorf("gouiaocr: missing character dictionary: %s", dictPath)
	}

	payload, err := json.Marshal(root)
	if err != nil {
		return "", "", err
	}
	// Runtime config stores absolute model paths, so it can live in the system
	// temp directory. This also supports read-only application install folders.
	f, err := os.CreateTemp("", ".gouiaocr-runtime-*.json")
	if err != nil {
		return "", "", fmt.Errorf("gouiaocr: create runtime config: %w", err)
	}
	if _, err := f.Write(payload); err != nil {
		_ = f.Close()
		_ = os.Remove(f.Name())
		return "", "", err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(f.Name())
		return "", "", err
	}
	return modelDir, f.Name(), nil
}

func (e *Engine) RecognizeBytes(ctx context.Context, data []byte) (Result, error) {
	if e == nil {
		return Result{}, ErrClosed
	}
	if len(data) == 0 {
		return Result{}, ErrInvalidImage
	}
	if int64(len(data)) > e.maxByte {
		return Result{}, ErrImageTooBig
	}
	return e.RecognizeReader(ctx, bytes.NewReader(data))
}

// RecognizeText returns only the joined text. Use RecognizeBytes when the host
// application also needs boxes, confidence values, or click coordinates.
func (e *Engine) RecognizeText(ctx context.Context, data []byte) (string, error) {
	result, err := e.RecognizeBytes(ctx, data)
	if err != nil {
		return "", err
	}
	return result.AllText, nil
}

// RecognizeFile streams a compressed image file to the native worker without
// reading the complete file into a Go byte slice.
func (e *Engine) RecognizeFile(ctx context.Context, path string) (Result, error) {
	if e == nil {
		return Result{}, ErrClosed
	}
	f, err := os.Open(path)
	if err != nil {
		return Result{}, fmt.Errorf("gouiaocr: open image %s: %w", path, err)
	}
	defer f.Close()
	return e.RecognizeReader(ctx, f)
}

// RecognizeFileText is the file-path counterpart of RecognizeText.
func (e *Engine) RecognizeFileText(ctx context.Context, path string) (string, error) {
	result, err := e.RecognizeFile(ctx, path)
	if err != nil {
		return "", err
	}
	return result.AllText, nil
}

// RecognizeReader accepts any seekable image source, including multipart files
// and temporary files. It checks image size/dimensions, rewinds the reader and
// streams the compressed bytes to ncnn. The reader is left at EOF after use.
func (e *Engine) RecognizeReader(ctx context.Context, src io.ReadSeeker) (Result, error) {
	if e == nil {
		return Result{}, ErrClosed
	}
	if ctx == nil {
		return Result{}, errors.New("gouiaocr: context must not be nil")
	}
	if err := ctx.Err(); err != nil {
		return Result{}, err
	}
	if src == nil {
		return Result{}, ErrInvalidImage
	}
	size, err := src.Seek(0, io.SeekEnd)
	if err != nil || size <= 0 {
		return Result{}, ErrInvalidImage
	}
	if size > e.maxByte {
		return Result{}, ErrImageTooBig
	}
	if _, err := src.Seek(0, io.SeekStart); err != nil {
		return Result{}, fmt.Errorf("gouiaocr: rewind image: %w", err)
	}
	cfg, format, err := image.DecodeConfig(src)
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 {
		return Result{}, ErrInvalidImage
	}
	if _, err := src.Seek(0, io.SeekStart); err != nil {
		return Result{}, fmt.Errorf("gouiaocr: rewind image after header: %w", err)
	}
	return e.recognizeReader(ctx, src, size, cfg.Width, cfg.Height, format)
}

func (e *Engine) recognizeReader(ctx context.Context, src io.Reader, size int64, width, height int, format string) (Result, error) {
	if size <= 0 {
		return Result{}, ErrInvalidImage
	}
	if size > e.maxByte || width <= 0 || height <= 0 || int64(width)*int64(height) > e.maxPix {
		return Result{}, ErrImageTooBig
	}

	select {
	case e.workers <- struct{}{}:
	case <-ctx.Done():
		return Result{}, ctx.Err()
	}
	defer func() { <-e.workers }()

	if err := ctx.Err(); err != nil {
		return Result{}, err
	}
	e.ioMu.Lock()
	defer e.ioMu.Unlock()
	if e.closed || e.cmd == nil || e.cmd.Process == nil {
		return Result{}, ErrClosed
	}

	// Include original dimensions so the native JPEG reduced decoder can map
	// recognized boxes back to original-image coordinates.
	header, err := json.Marshal(struct {
		Size   int64  `json:"size"`
		Width  int    `json:"width"`
		Height int    `json:"height"`
		Format string `json:"format"`
	}{Size: size, Width: width, Height: height, Format: format})
	if err != nil {
		return Result{}, fmt.Errorf("gouiaocr: encode worker header: %w", err)
	}
	header = append(header, '\n')
	if _, err := e.stdin.Write(header); err != nil {
		return Result{}, fmt.Errorf("gouiaocr: write worker header: %w", err)
	}
	if copied, err := io.CopyN(e.stdin, src, size); err != nil {
		return Result{}, fmt.Errorf("gouiaocr: stream image bytes (%d/%d): %w", copied, size, err)
	} else if copied != size {
		return Result{}, io.ErrUnexpectedEOF
	}
	if _, err := e.stdin.Write([]byte{'\n'}); err != nil {
		return Result{}, fmt.Errorf("gouiaocr: finish image frame: %w", err)
	}

	line, err := e.stdout.ReadBytes('\n')
	if err != nil {
		return Result{}, fmt.Errorf("gouiaocr: read ncnn worker response: %w", err)
	}
	var reply workerReply
	if err := json.Unmarshal(bytes.TrimSpace(line), &reply); err != nil {
		return Result{}, fmt.Errorf("gouiaocr: invalid worker response: %w", err)
	}
	if reply.Error != "" {
		return Result{}, errors.New(reply.Error)
	}
	result := reply.Result
	if result.Text == "" {
		parts := make([]string, 0, len(result.Lines))
		for _, item := range result.Lines {
			if strings.TrimSpace(item.Text) != "" {
				parts = append(parts, item.Text)
			}
		}
		result.Text = strings.Join(parts, "\n")
	}
	if result.AllText == "" {
		result.AllText = result.Text
	}
	if len(result.Regions) == 0 && len(result.Lines) > 0 {
		for _, item := range result.Lines {
			result.Regions = append(result.Regions, Region{
				Text: item.Text, CenterX: float64(item.Box[0]+item.Box[2]) / 2,
				CenterY:  float64(item.Box[1]+item.Box[3]) / 2,
				Accuracy: float64(item.Confidence), Box: item.Box,
			})
		}
	}
	return result, nil
}

func (e *Engine) Close() error {
	if e == nil {
		return nil
	}
	e.ioMu.Lock()
	defer e.ioMu.Unlock()
	if e.closed {
		return nil
	}
	e.closed = true
	if e.stdin != nil {
		_ = e.stdin.Close()
	}
	var err error
	if e.cmd != nil {
		err = e.cmd.Wait()
	}
	if e.tempCfg != "" {
		_ = os.Remove(e.tempCfg)
	}
	if err != nil {
		return fmt.Errorf("gouiaocr: stop ncnn worker: %w", err)
	}
	return nil
}
