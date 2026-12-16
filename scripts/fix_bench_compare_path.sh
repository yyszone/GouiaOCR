#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FILE="$ROOT/scripts/bench_compare.py"
python3 - "$FILE" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = '    script = str(Path(__file__).with_name("bench_tesseract.py").resolve())\n'
if old not in s:
    if 'script_candidates = [' in s:
        print('[GouiaOCR] benchmark helper path already fixed')
        raise SystemExit(0)
    raise SystemExit('[GouiaOCR] could not find expected old helper-path line; no changes made')
new = '''    # The helper lives in bench/ in the distributed source tree.
    # Accept scripts/ too for older/local layouts.
    script_candidates = [
        Path(__file__).with_name("bench_tesseract.py").resolve(),
        (Path(__file__).resolve().parent.parent / "bench" / "bench_tesseract.py").resolve(),
    ]
    script_path = next((candidate for candidate in script_candidates if candidate.is_file()), None)
    if script_path is None:
        expected = "\\n".join(f"  - {candidate}" for candidate in script_candidates)
        raise SystemExit("pytesseract helper not found; expected one of:\\n" + expected)
    script = str(script_path)
'''
p.write_text(s.replace(old, new), encoding="utf-8")
print('[GouiaOCR] Fixed bench_compare.py helper lookup')
PY
python3 -m py_compile "$FILE" "$ROOT/bench/bench_tesseract.py"
echo '[GouiaOCR] Python syntax OK'
