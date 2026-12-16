package main

import (
	"context"
	"fmt"
	"log"

	"github.com/yyszone/gouiaocr/ocr"
)

func main() {
	cfg := ocr.ConfigFromEnv()
	engine, err := ocr.New(cfg)
	if err != nil {
		log.Fatal(err)
	}
	defer engine.Close()

	result, err := engine.RecognizeFile(context.Background(), "sample.png")
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println(result.Text)
	for _, line := range result.Lines {
		fmt.Printf("%.3f  %s\n", line.Confidence, line.Text)
	}
}
