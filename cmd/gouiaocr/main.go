package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"

	"github.com/yyszone/gouiaocr/ocr"
)

func main() {
	cfg := ocr.ConfigFromEnv()
	imagePath := flag.String("image", "", "recognize one image")
	dirPath := flag.String("dir", "", "recognize images in a directory")
	server := flag.Bool("server", false, "start HTTP API")
	port := flag.Int("port", 8088, "HTTP API port")
	jsonOutput := flag.Bool("json", false, "print full JSON result")
	compatOutput := flag.Bool("compat", false, "print Gouia legacy JSON: regions + allText")
	flag.StringVar(&cfg.WorkerPath, "worker", cfg.WorkerPath, "persistent ncnn worker executable")
	flag.StringVar(&cfg.ModelConfigPath, "model-config", cfg.ModelConfigPath, "PP-OCRv6 Tiny model config.json")
	flag.IntVar(&cfg.Threads, "threads", cfg.Threads, "ncnn CPU threads")
	flag.IntVar(&cfg.Workers, "workers", cfg.Workers, "maximum simultaneous OCR requests (one ncnn worker is serialized)")
	flag.Parse()

	cfg.WorkerPath = ocr.ResolvePath(cfg.WorkerPath)
	cfg.ModelConfigPath = ocr.ResolvePath(cfg.ModelConfigPath)

	engine, err := ocr.New(cfg)
	if err != nil {
		log.Fatalf("初始化失败: %v", err)
	}
	exitCode := 0
	defer func() {
		if err := engine.Close(); err != nil {
			log.Printf("关闭 OCR 引擎: %v", err)
			exitCode = 1
		}
		// Close the native worker before returning a non-zero status.
		if exitCode != 0 {
			os.Exit(exitCode)
		}
	}()

	if *server {
		addr := fmt.Sprintf(":%d", *port)
		srv := &http.Server{
			Addr:              addr,
			Handler:           ocr.Handler(engine, cfg.MaxImageBytes+(1<<20)),
			ReadHeaderTimeout: 5 * time.Second,
			ReadTimeout:       30 * time.Second,
			WriteTimeout:      70 * time.Second,
			IdleTimeout:       60 * time.Second,
		}
		log.Printf("GouiaOCR ncnn API: http://127.0.0.1%s (%s/%s, threads=%d)", addr, runtime.GOOS, runtime.GOARCH, cfg.Threads)
		log.Fatal(srv.ListenAndServe())
	}

	ctx := context.Background()
	if *imagePath != "" {
		result, err := engine.RecognizeFile(ctx, *imagePath)
		if err != nil {
			log.Fatal(err)
		}
		printResult(result, *jsonOutput, *compatOutput)
		return
	}
	if *dirPath != "" {
		exitCode = runDirectory(ctx, engine, *dirPath, *jsonOutput, *compatOutput)
		return
	}
	flag.Usage()
}

func printResult(result ocr.Result, asJSON, compat bool) {
	if compat {
		_ = json.NewEncoder(os.Stdout).Encode(struct {
			Regions []ocr.Region `json:"regions"`
			AllText string       `json:"allText"`
		}{Regions: result.Regions, AllText: result.AllText})
		return
	}
	if asJSON {
		_ = json.NewEncoder(os.Stdout).Encode(result)
		return
	}
	fmt.Println(result.Text)
}

func runDirectory(ctx context.Context, engine *ocr.Engine, dir string, asJSON, compat bool) int {
	entries, err := os.ReadDir(dir)
	if err != nil {
		log.Fatal(err)
	}
	paths := make([]string, 0, len(entries))
	for _, entry := range entries {
		if entry.IsDir() || strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		ext := strings.ToLower(filepath.Ext(entry.Name()))
		if ext == ".png" || ext == ".jpg" || ext == ".jpeg" {
			paths = append(paths, filepath.Join(dir, entry.Name()))
		}
	}
	sort.Strings(paths)
	failed := 0
	for _, path := range paths {
		result, err := engine.RecognizeFile(ctx, path)
		if err != nil {
			log.Printf("%s: %v", path, err)
			failed++
			continue
		}
		if compat {
			_ = json.NewEncoder(os.Stdout).Encode(map[string]any{
				"file":    path,
				"regions": result.Regions,
				"allText": result.AllText,
			})
		} else if asJSON {
			_ = json.NewEncoder(os.Stdout).Encode(map[string]any{"file": path, "result": result})
		} else {
			fmt.Printf("\n===== %s =====\n%s\n", path, result.Text)
		}
	}
	log.Printf("OCR summary: total=%d succeeded=%d failed=%d", len(paths), len(paths)-failed, failed)
	if failed > 0 {
		return 1
	}
	return 0
}
