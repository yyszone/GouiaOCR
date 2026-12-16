#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-$ROOT/models/ppocrv6-tiny/config.json}"
[[ -f "$CONFIG" ]] || { echo "[GouiaOCR] Missing model config: $CONFIG" >&2; exit 1; }
python3 - "$CONFIG" <<'PYMODEL'
import json
import pathlib
import sys

config_path = pathlib.Path(sys.argv[1]).resolve()
try:
    cfg = json.loads(config_path.read_text(encoding="utf-8"))
except Exception as exc:
    raise SystemExit(f"[GouiaOCR] Invalid JSON config: {exc}")
base = config_path.parent
errors = []
for section in ("det", "rec"):
    item = cfg.get(section)
    if not isinstance(item, dict):
        errors.append(f"missing object: {section}")
        continue
    prefix = item.get("model_path")
    if not isinstance(prefix, str) or not prefix:
        errors.append(f"{section}.model_path is empty")
        continue
    prefix_path = pathlib.Path(prefix)
    if not prefix_path.is_absolute():
        prefix_path = base / prefix_path
    for suffix in (".param", ".bin"):
        target = pathlib.Path(str(prefix_path) + suffix)
        if not target.is_file() or target.stat().st_size == 0:
            errors.append(f"missing/empty model file: {target}")
        elif suffix == ".param":
            with target.open("rb") as model_file:
                magic = model_file.readline().decode("ascii", "ignore").strip()
            if magic != "7767517":
                errors.append(f"invalid ncnn param magic: {target}")
rec = cfg.get("rec", {})
dict_name = rec.get("keys_path", "")
if not isinstance(dict_name, str) or not dict_name:
    errors.append("rec.keys_path is empty")
else:
    dict_path = pathlib.Path(dict_name)
    if not dict_path.is_absolute():
        dict_path = base / dict_path
    if not dict_path.is_file() or dict_path.stat().st_size == 0:
        errors.append(f"missing/empty dictionary: {dict_path}")
if errors:
    print("[GouiaOCR] Model check failed:", file=sys.stderr)
    for error in errors:
        print(f"  - {error}", file=sys.stderr)
    raise SystemExit(1)
print(f"[GouiaOCR] Model config OK: {config_path}")
print(f"[GouiaOCR] Model directory: {base}")
PYMODEL
