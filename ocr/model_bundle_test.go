package ocr

import (
	"archive/tar"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestExtractModelArchiveAndReuseCache(t *testing.T) {
	root := t.TempDir()
	modelDir := filepath.Join(root, "model")
	if err := os.MkdirAll(modelDir, 0o700); err != nil {
		t.Fatal(err)
	}
	files := map[string][]byte{
		"config.json": []byte(`{"det":{"model_path":"det"},"rec":{"model_path":"rec","keys_path":"dict.txt"},"cls":{"enable":false}}`),
		"det.param":   []byte("det-param"),
		"det.bin":     []byte("det-weights"),
		"rec.param":   []byte("rec-param"),
		"rec.bin":     []byte("rec-weights"),
		"dict.txt":    []byte("中\n文\n"),
	}
	var manifest strings.Builder
	for _, name := range requiredModelFiles {
		sum := sha256.Sum256(files[name])
		manifest.WriteString(hex.EncodeToString(sum[:]) + "  " + name + "\n")
	}
	files["manifest.sha256"] = []byte(manifest.String())

	archivePath := filepath.Join(root, modelBundleName)
	f, err := os.Create(archivePath)
	if err != nil {
		t.Fatal(err)
	}
	gz := gzip.NewWriter(f)
	tw := tar.NewWriter(gz)
	for name, data := range files {
		if err := tw.WriteHeader(&tar.Header{Name: name, Mode: 0o600, Size: int64(len(data)), Typeflag: tar.TypeReg}); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}

	cache := filepath.Join(root, "cache")
	first, err := extractModelArchive(archivePath, cache)
	if err != nil {
		t.Fatal(err)
	}
	for name, want := range files {
		got, err := os.ReadFile(filepath.Join(first, name))
		if err != nil {
			t.Fatalf("read %s: %v", name, err)
		}
		if string(got) != string(want) {
			t.Fatalf("%s mismatch", name)
		}
	}
	second, err := extractModelArchive(archivePath, cache)
	if err != nil {
		t.Fatal(err)
	}
	if first != second {
		t.Fatalf("cache was not reused: first=%s second=%s", first, second)
	}

	// A packaged application has no unpacked models/ directory. The resolver
	// must transparently locate the archive and populate the user cache.
	userCache := filepath.Join(root, "user-cache")
	t.Setenv("XDG_CACHE_HOME", userCache)
	// A partial source tree may have config.json but omit the large model weights.
	// The resolver must prefer the verified archive rather than this incomplete directory.
	incompleteDir := filepath.Join(root, "source-model")
	if err := os.MkdirAll(incompleteDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(incompleteDir, "config.json"), files["config.json"], 0o600); err != nil {
		t.Fatal(err)
	}
	resolved, err := resolveModelConfigPath(filepath.Join(incompleteDir, "config.json"), archivePath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(resolved); err != nil {
		t.Fatalf("resolved bundled config does not exist: %s: %v", resolved, err)
	}
	if filepath.Dir(resolved) == incompleteDir {
		t.Fatalf("incomplete source config incorrectly shadowed the bundle: %s", resolved)
	}
	if !strings.Contains(resolved, filepath.Join("user-cache", "GouiaOCR", "models")) {
		t.Fatalf("model was not extracted into the configured user cache: %s", resolved)
	}
}

func TestUnpackModelBundleRejectsTraversal(t *testing.T) {
	root := t.TempDir()
	archivePath := filepath.Join(root, "bad.tar.gz")
	f, err := os.Create(archivePath)
	if err != nil {
		t.Fatal(err)
	}
	gz := gzip.NewWriter(f)
	tw := tar.NewWriter(gz)
	payload := []byte("bad")
	if err := tw.WriteHeader(&tar.Header{Name: "../escaped", Mode: 0o600, Size: int64(len(payload)), Typeflag: tar.TypeReg}); err != nil {
		t.Fatal(err)
	}
	if _, err := tw.Write(payload); err != nil {
		t.Fatal(err)
	}
	_ = tw.Close()
	_ = gz.Close()
	_ = f.Close()

	dst := filepath.Join(root, "extract")
	if err := os.MkdirAll(dst, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := unpackModelTarGZ(archivePath, dst); err == nil || !strings.Contains(err.Error(), "unexpected model bundle entry") {
		t.Fatalf("expected traversal rejection, got %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "escaped")); !os.IsNotExist(err) {
		t.Fatalf("archive wrote outside extraction directory: %v", err)
	}
}

func Example_modelBundleName() {
	fmt.Println(modelBundleName)
	// Output: gouiaocr-models.tar.gz
}
