// Package adapter provides a small Gouia integration wrapper around one
// long-lived OCR engine. Create the service once and reuse it for screenshots.
package adapter

import (
	"context"
	"io"

	"github.com/yyszone/gouiaocr/ocr"
)

// Service owns one persistent ncnn worker. Create it during Gouia startup and
// call Close during application shutdown.
type Service struct {
	engine *ocr.Engine
}

// New creates the service using GOUIAOCR_* environment variables and defaults.
func New() (*Service, error) {
	engine, err := ocr.NewDefault()
	if err != nil {
		return nil, err
	}
	return &Service{engine: engine}, nil
}

func (s *Service) engineOrErr() (*ocr.Engine, error) {
	if s == nil || s.engine == nil {
		return nil, ocr.ErrClosed
	}
	return s.engine, nil
}

// RecognizeBytes is suitable for screenshots already captured in memory.
func (s *Service) RecognizeBytes(ctx context.Context, imageBytes []byte) (ocr.Result, error) {
	engine, err := s.engineOrErr()
	if err != nil {
		return ocr.Result{}, err
	}
	return engine.RecognizeBytes(ctx, imageBytes)
}

// RecognizeFile avoids loading the full image file into Go memory.
func (s *Service) RecognizeFile(ctx context.Context, imagePath string) (ocr.Result, error) {
	engine, err := s.engineOrErr()
	if err != nil {
		return ocr.Result{}, err
	}
	return engine.RecognizeFile(ctx, imagePath)
}

// RecognizeReader accepts a seekable source such as a multipart upload file.
func (s *Service) RecognizeReader(ctx context.Context, image io.ReadSeeker) (ocr.Result, error) {
	engine, err := s.engineOrErr()
	if err != nil {
		return ocr.Result{}, err
	}
	return engine.RecognizeReader(ctx, image)
}

// RecognizeText is the lightweight call for code that only needs plain text.
func (s *Service) RecognizeText(ctx context.Context, imageBytes []byte) (string, error) {
	engine, err := s.engineOrErr()
	if err != nil {
		return "", err
	}
	return engine.RecognizeText(ctx, imageBytes)
}

// Close stops the persistent native worker. Call once during app shutdown.
func (s *Service) Close() error {
	if s == nil || s.engine == nil {
		return nil
	}
	return s.engine.Close()
}
