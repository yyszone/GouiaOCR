package ocr

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestLegacyResultJSONShape(t *testing.T) {
	result := Result{
		Text:    "你好",
		AllText: "你好",
		Regions: []Region{{
			Text: "你好", CenterX: 12.5, CenterY: 8,
			Accuracy: 98.2, Box: [4]int{1, 2, 24, 14},
		}},
	}
	data, err := json.Marshal(result)
	if err != nil {
		t.Fatal(err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(data, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded["allText"] != "你好" {
		t.Fatalf("allText = %v", decoded["allText"])
	}
	regions, ok := decoded["regions"].([]any)
	if !ok || len(regions) != 1 {
		t.Fatalf("regions = %#v", decoded["regions"])
	}
	region := regions[0].(map[string]any)
	if region["text"] != "你好" || region["accuracy"] != 98.2 {
		t.Fatalf("unexpected legacy region: %#v", region)
	}
}

func TestPrepareRuntimeConfig(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"det.param", "det.bin", "rec.param", "rec.bin", "dict.txt"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("test"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	config := `{
		"save": false,
		"det": {"infer_threads": 1, "model_path": "det"},
		"cls": {"infer_threads": 1, "reco_threads": 1, "model_path": "", "enable": false},
		"rec": {"infer_threads": 1, "reco_threads": 1, "model_path": "rec", "keys_path": "dict.txt"}
	}`
	configPath := filepath.Join(dir, "config.json")
	if err := os.WriteFile(configPath, []byte(config), 0o600); err != nil {
		t.Fatal(err)
	}

	modelDir, runtimeConfig, err := prepareRuntimeConfig(configPath, 2)
	if err != nil {
		t.Fatal(err)
	}
	defer os.Remove(runtimeConfig)
	if modelDir != dir {
		t.Fatalf("modelDir = %q, want %q", modelDir, dir)
	}
	data, err := os.ReadFile(runtimeConfig)
	if err != nil {
		t.Fatal(err)
	}
	var root map[string]any
	if err := json.Unmarshal(data, &root); err != nil {
		t.Fatal(err)
	}
	det := root["det"].(map[string]any)
	rec := root["rec"].(map[string]any)
	if det["infer_threads"] != float64(2) || rec["reco_threads"] != float64(1) {
		t.Fatalf("thread config not updated: %s", data)
	}
}

func TestDefaultConfigUsesTinyModel(t *testing.T) {
	cfg := DefaultConfig()
	if cfg.Threads != 1 || cfg.Workers != 1 {
		t.Fatalf("unexpected default concurrency: %+v", cfg)
	}
	if filepath.Base(filepath.Dir(cfg.ModelConfigPath)) != "ppocrv6-tiny" {
		t.Fatalf("unexpected model config path: %s", cfg.ModelConfigPath)
	}
}

func TestConfigFromEnv(t *testing.T) {
	t.Setenv("GOUIAOCR_WORKER", "/tmp/gouia-worker")
	t.Setenv("GOUIAOCR_MODEL_CONFIG", "/tmp/model/config.json")
	t.Setenv("GOUIAOCR_THREADS", "2")
	t.Setenv("GOUIAOCR_WORKERS", "1")
	cfg := ConfigFromEnv()
	if cfg.WorkerPath != "/tmp/gouia-worker" || cfg.ModelConfigPath != "/tmp/model/config.json" {
		t.Fatalf("unexpected paths: %+v", cfg)
	}
	if cfg.Threads != 2 || cfg.Workers != 1 {
		t.Fatalf("unexpected concurrency config: %+v", cfg)
	}
}

func TestRecognizeReaderValidationDoesNotNeedWorker(t *testing.T) {
	engine := &Engine{maxByte: 1 << 20, maxPix: 1_000_000}
	_, err := engine.RecognizeReader(context.Background(), bytes.NewReader([]byte("not an image")))
	if !errors.Is(err, ErrInvalidImage) {
		t.Fatalf("RecognizeReader error = %v, want ErrInvalidImage", err)
	}
}

func TestRecognizeReaderRejectsNilContext(t *testing.T) {
	engine := &Engine{maxByte: 1 << 20, maxPix: 1_000_000}
	_, err := engine.RecognizeReader(nil, bytes.NewReader([]byte("not an image")))
	if err == nil || err.Error() != "gouiaocr: context must not be nil" {
		t.Fatalf("RecognizeReader error = %v, want nil-context error", err)
	}
}

func TestNilEngineReturnsClosed(t *testing.T) {
	var engine *Engine
	if _, err := engine.RecognizeBytes(context.Background(), []byte("image")); !errors.Is(err, ErrClosed) {
		t.Fatalf("RecognizeBytes error = %v, want ErrClosed", err)
	}
	if err := engine.Close(); err != nil {
		t.Fatalf("Close on nil engine: %v", err)
	}
}

func TestEnsureWorkerExecutableRepairsMode(t *testing.T) {
	if os.PathSeparator == '\\' {
		t.Skip("Unix execute bits do not apply on Windows")
	}
	path := filepath.Join(t.TempDir(), "worker")
	if err := os.WriteFile(path, []byte("worker"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := ensureWorkerExecutable(path); err != nil {
		t.Fatal(err)
	}
	st, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm()&0o111 == 0 {
		t.Fatalf("execute bits were not restored: %v", st.Mode().Perm())
	}
}
