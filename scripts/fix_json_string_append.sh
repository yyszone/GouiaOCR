#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])

worker = root / "native/worker.cpp"
s = worker.read_text(encoding="utf-8")
old_head = '''            response["text"] = "";
            response["allText"] = "";
            response["lines"] = json::array();
            response["regions"] = json::array();

            bool first = true;'''
new_head = '''            response["lines"] = json::array();
            response["regions"] = json::array();
            // nlohmann::json::operator+= appends array elements; it is not
            // string concatenation. Join text using std::string instead.
            std::string all_text;
            bool first = true;'''
old_join = '''                if (!first)
                {
                    response["text"] += "\\n";
                    response["allText"] += "\\n";
                }
                response["text"] += item.line.text;
                response["allText"] += item.line.text;
                first = false;
            }
            std::cout << response.dump() << std::endl;'''
new_join = '''                if (!first)
                    all_text.push_back('\\n');
                all_text.append(item.line.text);
                first = false;
            }
            response["text"] = all_text;
            response["allText"] = all_text;
            std::cout << response.dump() << std::endl;'''
if 'response["text"] += ' in s or 'response["allText"] += ' in s:
    if old_head not in s or old_join not in s:
        raise SystemExit("worker.cpp has an unexpected layout; no partial edit was made")
    s = s.replace(old_head, new_head, 1).replace(old_join, new_join, 1)
    worker.write_text(s, encoding="utf-8")
elif 'std::string all_text;' not in s or 'response["allText"] = all_text;' not in s:
    raise SystemExit("worker.cpp is neither the old version nor the fixed version")

main = root / "cmd/gouiaocr/main.go"
s = main.read_text(encoding="utf-8")
old_defer = '''\tdefer func() {
\t\tif err := engine.Close(); err != nil {
\t\t\tlog.Printf("关闭 OCR 引擎: %v", err)
\t\t}
\t}()'''
new_defer = '''\texitCode := 0
\tdefer func() {
\t\tif err := engine.Close(); err != nil {
\t\t\tlog.Printf("关闭 OCR 引擎: %v", err)
\t\t\texitCode = 1
\t\t}
\t\t// Stop the worker before reporting a non-zero process status.
\t\tif exitCode != 0 {
\t\t\tos.Exit(exitCode)
\t\t}
\t}()'''
if old_defer in s:
    s = s.replace(old_defer, new_defer, 1)
old_dir_call = '''\tif *dirPath != "" {
\t\trunDirectory(ctx, engine, *dirPath, *jsonOutput, *compatOutput)
\t\treturn
\t}'''
new_dir_call = '''\tif *dirPath != "" {
\t\texitCode = runDirectory(ctx, engine, *dirPath, *jsonOutput, *compatOutput)
\t\treturn
\t}'''
if old_dir_call in s:
    s = s.replace(old_dir_call, new_dir_call, 1)
old_sig = 'func runDirectory(ctx context.Context, engine *ocr.Engine, dir string, asJSON, compat bool) {'
new_sig = 'func runDirectory(ctx context.Context, engine *ocr.Engine, dir string, asJSON, compat bool) int {'
if old_sig in s:
    s = s.replace(old_sig, new_sig, 1)
if 'func runDirectory(ctx context.Context, engine *ocr.Engine, dir string, asJSON, compat bool) int' not in s:
    raise SystemExit("main.go function signature patch failed")
if '\tfailed := 0\n\tfor _, path := range paths {' not in s:
    s = s.replace('\tsort.Strings(paths)\n\tfor _, path := range paths {', '\tsort.Strings(paths)\n\tfailed := 0\n\tfor _, path := range paths {', 1)
# Only the directory iteration's per-file error handler.
old_err = '''\t\tif err != nil {
\t\t\tlog.Printf("%s: %v", path, err)
\t\t\tcontinue
\t\t}'''
new_err = '''\t\tif err != nil {
\t\t\tlog.Printf("%s: %v", path, err)
\t\t\tfailed++
\t\t\tcontinue
\t\t}'''
if old_err in s:
    s = s.replace(old_err, new_err, 1)
summary = '''\tlog.Printf("OCR summary: total=%d succeeded=%d failed=%d", len(paths), len(paths)-failed, failed)
\tif failed > 0 {
\t\treturn 1
\t}
\treturn 0
}'''
# Add summary only if missing, right before the final brace of runDirectory.
marker = '''\t\t} else {
\t\t\tfmt.Printf("\\n===== %s =====\\n%s\\n", path, result.Text)
\t\t}
\t}
}'''
if 'OCR summary: total=' not in s:
    if marker not in s:
        raise SystemExit("main.go directory loop layout not recognized; no summary added")
    s = s.replace(marker, marker[:-2] + summary, 1)
main.write_text(s, encoding="utf-8")

readme = root / "README.md"
r = readme.read_text(encoding="utf-8")
note = '''## Fix: multi-line JSON text assembly

The worker joins recognized line text in a C++ `std::string` before assigning JSON fields. Do not use `nlohmann::json::operator+=` on a JSON string: it is an array/object append operation and can throw `type_error.308` (`cannot use push_back() with string`) on images containing multiple text lines. Directory mode reports total/succeeded/failed counts and returns a non-zero exit status when any file fails, preventing incomplete benchmark runs from looking successful.

'''
if '## Fix: multi-line JSON text assembly' not in r:
    r = r.replace('## Performance test\n', note + '## Performance test\n', 1)
readme.write_text(r, encoding="utf-8")
(root / "VERSION").write_text("1.2.3-ncnn\n", encoding="utf-8")
print("[GouiaOCR] Fixed JSON string concatenation and directory failure status.")
PY

gofmt -w "$ROOT/cmd/gouiaocr/main.go"
echo "[GouiaOCR] Patch applied. Run: make native && make build-go"
