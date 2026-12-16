package ocr

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"time"
)

func Handler(engine *Engine, maxBodyBytes int64) http.Handler {
	if maxBodyBytes <= 0 {
		maxBodyBytes = 21 << 20
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "service": "GouiaOCR"})
	})
	mux.HandleFunc("POST /ocr", func(w http.ResponseWriter, r *http.Request) {
		r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytes)
		if err := r.ParseMultipartForm(8 << 20); err != nil {
			http.Error(w, "multipart form required; field name: image", http.StatusBadRequest)
			return
		}
		if r.MultipartForm != nil {
			defer r.MultipartForm.RemoveAll()
		}
		file, _, err := r.FormFile("image")
		if err != nil {
			http.Error(w, "missing image field", http.StatusBadRequest)
			return
		}
		defer file.Close()
		ctx, cancel := context.WithTimeout(r.Context(), 60*time.Second)
		defer cancel()
		// multipart.File implements io.ReadSeeker. Passing it directly avoids
		// allocating another full image buffer in the Go HTTP process.
		result, err := engine.RecognizeReader(ctx, file)
		if err != nil {
			status := http.StatusUnprocessableEntity
			if errors.Is(err, ErrImageTooBig) {
				status = http.StatusRequestEntityTooLarge
			}
			http.Error(w, err.Error(), status)
			return
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		if r.URL.Query().Get("format") == "compat" {
			_ = json.NewEncoder(w).Encode(struct {
				Regions []Region `json:"regions"`
				AllText string   `json:"allText"`
			}{Regions: result.Regions, AllText: result.AllText})
			return
		}
		_ = json.NewEncoder(w).Encode(result)
	})
	return mux
}
