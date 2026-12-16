#!/usr/bin/env python3
import json
import sys
import time
from pathlib import Path

import pytesseract

root = Path(sys.argv[1] if len(sys.argv) > 1 else "bench/images")
files = sorted(p for p in root.iterdir() if p.suffix.lower() in {".png", ".jpg", ".jpeg"})
total = 0.0
for path in files:
    start = time.perf_counter()
    text = pytesseract.image_to_string(str(path), lang="chi_sim", config="--oem 1 --psm 3")
    elapsed = time.perf_counter() - start
    total += elapsed
    print(json.dumps({"file": path.name, "seconds": round(elapsed, 6), "text": text.strip()}, ensure_ascii=False))
print(f"TOTAL images={len(files)} time={total:.6f}s avg={total / max(1, len(files)):.6f}s/image", file=sys.stderr)
