package ocr

import (
	"os"
	"path/filepath"
	"strconv"
)

func ConfigFromEnv() Config {
	c := DefaultConfig()
	if v := os.Getenv("GOUIAOCR_WORKER"); v != "" {
		c.WorkerPath = v
	}
	if v := os.Getenv("GOUIAOCR_MODEL_CONFIG"); v != "" {
		c.ModelConfigPath = v
	}
	if v := os.Getenv("GOUIAOCR_MODEL_ARCHIVE"); v != "" {
		c.ModelArchivePath = v
	}
	if v, err := strconv.Atoi(os.Getenv("GOUIAOCR_THREADS")); err == nil && v > 0 {
		c.Threads = v
	}
	if v, err := strconv.Atoi(os.Getenv("GOUIAOCR_WORKERS")); err == nil && v > 0 {
		c.Workers = v
	}
	if v, err := strconv.ParseInt(os.Getenv("GOUIAOCR_MAX_IMAGE_BYTES"), 10, 64); err == nil && v > 0 {
		c.MaxImageBytes = v
	}
	if v, err := strconv.ParseInt(os.Getenv("GOUIAOCR_MAX_IMAGE_PIXELS"), 10, 64); err == nil && v > 0 {
		c.MaxImagePixels = v
	}
	return c
}

// ResolvePath searches beside the executable, one directory above it, then cwd.
// This supports both running from the source tree and unpacked release archives.
func ResolvePath(path string) string {
	if filepath.IsAbs(path) {
		return path
	}
	candidates := make([]string, 0, 3)
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		candidates = append(candidates, filepath.Join(dir, path), filepath.Join(filepath.Dir(dir), path))
	}
	if cwd, err := os.Getwd(); err == nil {
		candidates = append(candidates, filepath.Join(cwd, path))
	}
	for _, candidate := range candidates {
		if _, err := os.Stat(candidate); err == nil {
			return candidate
		}
	}
	return path
}
