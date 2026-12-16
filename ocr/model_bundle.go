package ocr

import (
	"archive/tar"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

const (
	modelBundleName   = "gouiaocr-models.tar.gz"
	maxModelFileSize  = int64(64 << 20)
	maxModelTotalSize = int64(128 << 20)
)

var requiredModelFiles = []string{
	"config.json", "det.param", "det.bin", "rec.param", "rec.bin", "dict.txt",
}

var allowedModelFiles = map[string]bool{
	"config.json": true,
	"det.param":   true, "det.bin": true,
	"rec.param": true, "rec.bin": true,
	"cls.param": true, "cls.bin": true,
	"dict.txt":        true,
	"manifest.sha256": true,
}

// resolveModelConfigPath prefers a complete unpacked model directory. A source
// tree may contain config.json without the large weight files; in that case the
// universal archive must win and be extracted into the per-user cache.
func resolveModelConfigPath(configPath, archivePath string) (string, error) {
	configPath = ResolvePath(configPath)
	configExists := false
	if st, err := os.Stat(configPath); err == nil && !st.IsDir() {
		configExists = true
		if modelDirectoryComplete(filepath.Dir(configPath)) {
			return filepath.Abs(configPath)
		}
	}

	archivePath = ResolvePath(archivePath)
	if st, err := os.Stat(archivePath); err != nil || st.IsDir() {
		if configExists {
			return "", fmt.Errorf("gouiaocr: incomplete model directory %s: config.json exists but det/rec weights or dict.txt are missing; model bundle %s was not found", filepath.Dir(configPath), archivePath)
		}
		return "", fmt.Errorf(
			"gouiaocr: model not found; config=%s; bundle=%s (copy the universal %s into bin/ or set GOUIAOCR_MODEL_ARCHIVE)",
			configPath, archivePath, modelBundleName,
		)
	}

	cacheRoot, err := os.UserCacheDir()
	if err != nil || cacheRoot == "" {
		cacheRoot = os.TempDir()
	}
	modelDir, err := extractModelArchive(archivePath, filepath.Join(cacheRoot, "GouiaOCR", "models"))
	if err != nil {
		return "", err
	}
	return filepath.Join(modelDir, "config.json"), nil
}

// modelDirectoryComplete prevents a lightweight source-only config.json from
// shadowing the universal model archive. All model assets are architecture-
// independent but must be present as one consistent set.
func modelDirectoryComplete(dir string) bool {
	for _, name := range requiredModelFiles {
		st, err := os.Stat(filepath.Join(dir, name))
		if err != nil || st.IsDir() || st.Size() == 0 {
			return false
		}
	}
	return true
}

// extractModelArchive safely extracts a small, flat model bundle. It rejects
// path traversal, unexpected files, oversized entries and checksum mismatches.
// The cache is keyed by the archive SHA256 so multiple model versions coexist.
func extractModelArchive(archivePath, cacheRoot string) (string, error) {
	archive, err := os.Open(archivePath)
	if err != nil {
		return "", fmt.Errorf("gouiaocr: open model bundle: %w", err)
	}
	h := sha256.New()
	if _, err := io.Copy(h, archive); err != nil {
		_ = archive.Close()
		return "", fmt.Errorf("gouiaocr: hash model bundle: %w", err)
	}
	if err := archive.Close(); err != nil {
		return "", fmt.Errorf("gouiaocr: close model bundle: %w", err)
	}
	digest := hex.EncodeToString(h.Sum(nil))
	finalDir := filepath.Join(cacheRoot, digest)
	if validModelCache(finalDir, digest) {
		return finalDir, nil
	}
	// Remove an incomplete cache left by manual deletion or disk interruption.
	_ = os.RemoveAll(finalDir)

	if err := os.MkdirAll(cacheRoot, 0o700); err != nil {
		return "", fmt.Errorf("gouiaocr: create model cache: %w", err)
	}
	tmpDir, err := os.MkdirTemp(cacheRoot, ".model-extract-*")
	if err != nil {
		return "", fmt.Errorf("gouiaocr: create model extraction directory: %w", err)
	}
	defer os.RemoveAll(tmpDir)

	if err := unpackModelTarGZ(archivePath, tmpDir); err != nil {
		return "", err
	}
	if err := verifyModelBundle(tmpDir); err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(tmpDir, ".bundle-sha256"), []byte(digest+"\n"), 0o600); err != nil {
		return "", fmt.Errorf("gouiaocr: write model cache marker: %w", err)
	}

	if err := os.Rename(tmpDir, finalDir); err != nil {
		// Another process may have extracted the same bundle concurrently.
		if validModelCache(finalDir, digest) {
			return finalDir, nil
		}
		return "", fmt.Errorf("gouiaocr: install model cache: %w", err)
	}
	return finalDir, nil
}

func unpackModelTarGZ(archivePath, dst string) error {
	f, err := os.Open(archivePath)
	if err != nil {
		return fmt.Errorf("gouiaocr: open model bundle: %w", err)
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		return fmt.Errorf("gouiaocr: invalid model bundle gzip: %w", err)
	}
	defer gz.Close()
	tr := tar.NewReader(gz)
	seen := make(map[string]bool)
	var total int64
	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return fmt.Errorf("gouiaocr: read model bundle: %w", err)
		}
		name := strings.TrimPrefix(filepath.ToSlash(hdr.Name), "./")
		if hdr.Typeflag == tar.TypeDir && (name == "" || name == ".") {
			continue
		}
		if hdr.Typeflag != tar.TypeReg && hdr.Typeflag != tar.TypeRegA {
			return fmt.Errorf("gouiaocr: unsupported model bundle entry %q", hdr.Name)
		}
		if name == "" || strings.Contains(name, "/") || name == "." || name == ".." || !allowedModelFiles[name] {
			return fmt.Errorf("gouiaocr: unexpected model bundle entry %q", hdr.Name)
		}
		if seen[name] {
			return fmt.Errorf("gouiaocr: duplicate model bundle entry %q", name)
		}
		if hdr.Size < 0 || hdr.Size > maxModelFileSize {
			return fmt.Errorf("gouiaocr: model bundle entry %q exceeds size limit", name)
		}
		total += hdr.Size
		if total > maxModelTotalSize {
			return errors.New("gouiaocr: model bundle exceeds total size limit")
		}
		outPath := filepath.Join(dst, name)
		out, err := os.OpenFile(outPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
		if err != nil {
			return fmt.Errorf("gouiaocr: create model file %s: %w", name, err)
		}
		written, copyErr := io.CopyN(out, tr, hdr.Size)
		closeErr := out.Close()
		if copyErr != nil {
			return fmt.Errorf("gouiaocr: extract model file %s (%d/%d): %w", name, written, hdr.Size, copyErr)
		}
		if closeErr != nil {
			return fmt.Errorf("gouiaocr: close model file %s: %w", name, closeErr)
		}
		seen[name] = true
	}
	return nil
}

func verifyModelBundle(dir string) error {
	for _, name := range requiredModelFiles {
		st, err := os.Stat(filepath.Join(dir, name))
		if err != nil || st.IsDir() || st.Size() == 0 {
			return fmt.Errorf("gouiaocr: model bundle is incomplete; missing or empty %s", name)
		}
	}

	manifestPath := filepath.Join(dir, "manifest.sha256")
	manifest, err := os.ReadFile(manifestPath)
	if err != nil {
		return fmt.Errorf("gouiaocr: model bundle checksum manifest missing: %w", err)
	}
	verified := make(map[string]bool)
	for _, line := range strings.Split(string(manifest), "\n") {
		fields := strings.Fields(line)
		if len(fields) != 2 {
			continue
		}
		name := strings.TrimPrefix(fields[1], "*")
		if !allowedModelFiles[name] || name == "manifest.sha256" {
			return fmt.Errorf("gouiaocr: invalid model checksum entry %q", name)
		}
		data, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			return fmt.Errorf("gouiaocr: checksum file missing %s: %w", name, err)
		}
		sum := sha256.Sum256(data)
		if !strings.EqualFold(fields[0], hex.EncodeToString(sum[:])) {
			return fmt.Errorf("gouiaocr: model checksum mismatch: %s", name)
		}
		verified[name] = true
	}
	for _, name := range requiredModelFiles {
		if !verified[name] {
			return fmt.Errorf("gouiaocr: model checksum missing for %s", name)
		}
	}
	return nil
}

func validModelCache(dir, digest string) bool {
	marker, err := os.ReadFile(filepath.Join(dir, ".bundle-sha256"))
	if err != nil || strings.TrimSpace(string(marker)) != digest {
		return false
	}
	return verifyModelBundle(dir) == nil
}
