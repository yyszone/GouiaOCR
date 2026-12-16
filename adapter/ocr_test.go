package adapter

import (
	"context"
	"errors"
	"testing"

	"github.com/yyszone/gouiaocr/ocr"
)

func TestNilServiceReturnsClosed(t *testing.T) {
	var service *Service
	if _, err := service.RecognizeBytes(context.Background(), []byte("image")); !errors.Is(err, ocr.ErrClosed) {
		t.Fatalf("RecognizeBytes error = %v, want ErrClosed", err)
	}
	if _, err := service.RecognizeText(context.Background(), []byte("image")); !errors.Is(err, ocr.ErrClosed) {
		t.Fatalf("RecognizeText error = %v, want ErrClosed", err)
	}
	if err := service.Close(); err != nil {
		t.Fatalf("Close on nil service: %v", err)
	}
}
