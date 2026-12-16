#!/usr/bin/env python3
"""Compare one image with GouiaOCR and pytesseract/Tesseract.

The measured command lifetime includes process/model startup for both engines.
Accuracy is only reported when a ground-truth text file is supplied; otherwise
we report agreement between the two OCR outputs (not accuracy).
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import unicodedata
from pathlib import Path
from typing import Any

PAGE_SIZE = os.sysconf("SC_PAGE_SIZE")
CLK_TCK = os.sysconf("SC_CLK_TCK")
SAMPLE_INTERVAL = 0.005


def _read_process(pid: int):
    """Read CPU, RSS and (when available) PSS for one Linux process."""
    try:
        stat_text = Path(f"/proc/{pid}/stat").read_text()
        close = stat_text.rfind(")")
        fields = stat_text[close + 2 :].split()
        ppid = int(fields[1])
        cpu_sec = (int(fields[11]) + int(fields[12])) / CLK_TCK

        statm = Path(f"/proc/{pid}/statm").read_text().split()
        rss_bytes = int(statm[1]) * PAGE_SIZE

        pss_bytes = None
        try:
            for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
                if line.startswith("Pss:"):
                    pss_bytes = int(line.split()[1]) * 1024
                    break
        except (OSError, ValueError):
            pass

        children_path = Path(f"/proc/{pid}/task/{pid}/children")
        children = [int(x) for x in children_path.read_text().split()] if children_path.exists() else []
        return ppid, pss_bytes, rss_bytes, cpu_sec, children
    except (OSError, ValueError, IndexError):
        return None


def sample_tree(root_pid: int):
    stack = [root_pid]
    seen: set[int] = set()
    total_pss = 0
    largest_pss = 0
    total_rss = 0
    largest_rss = 0
    cpu_by_pid: dict[int, float] = {}
    pss_complete = True
    process_count = 0
    while stack:
        pid = stack.pop()
        if pid in seen:
            continue
        seen.add(pid)
        record = _read_process(pid)
        if record is None:
            continue
        _, pss, rss, cpu_sec, children = record
        process_count += 1
        total_rss += rss
        largest_rss = max(largest_rss, rss)
        if pss is None:
            pss_complete = False
        else:
            total_pss += pss
            largest_pss = max(largest_pss, pss)
        cpu_by_pid[pid] = cpu_sec
        stack.extend(children)
    return total_pss, largest_pss, total_rss, largest_rss, cpu_by_pid, pss_complete and process_count > 0


def run_monitored(label: str, command: list[str], env: dict[str, str]) -> tuple[dict[str, Any], bytes]:
    print(f"[run] {label}", flush=True)
    with tempfile.TemporaryFile() as stdout_file, tempfile.TemporaryFile() as stderr_file:
        start = time.perf_counter()
        proc = subprocess.Popen(command, stdout=stdout_file, stderr=stderr_file, env=env)
        peak_tree_pss = peak_largest_pss = 0
        peak_tree_rss = peak_largest_rss = 0
        cpu_seen: dict[int, float] = {}
        pss_complete_all = True
        sampled = False
        while proc.poll() is None:
            tree_pss, largest_pss, tree_rss, largest_rss, cpu_map, pss_complete = sample_tree(proc.pid)
            if cpu_map:
                sampled = True
                pss_complete_all = pss_complete_all and pss_complete
            peak_tree_rss = max(peak_tree_rss, tree_rss)
            peak_largest_rss = max(peak_largest_rss, largest_rss)
            if pss_complete:
                peak_tree_pss = max(peak_tree_pss, tree_pss)
                peak_largest_pss = max(peak_largest_pss, largest_pss)
            for pid, cpu_sec in cpu_map.items():
                cpu_seen[pid] = max(cpu_seen.get(pid, 0.0), cpu_sec)
            time.sleep(SAMPLE_INTERVAL)
        exit_code = proc.wait()
        root_record = _read_process(proc.pid)
        if root_record:
            cpu_seen[proc.pid] = max(cpu_seen.get(proc.pid, 0.0), root_record[3])
        elapsed = time.perf_counter() - start
        stdout_file.seek(0)
        stdout = stdout_file.read()
        stderr_file.seek(0)
        stderr = stderr_file.read()

    cpu_total = sum(cpu_seen.values())
    memory_metric = "PSS" if pss_complete_all and sampled else "RSS"
    selected_tree = peak_tree_pss if memory_metric == "PSS" else peak_tree_rss
    selected_largest = peak_largest_pss if memory_metric == "PSS" else peak_largest_rss
    result = {
        "name": label,
        "exit": exit_code,
        "wall_sec": round(elapsed, 4),
        "cpu_sec_sampled": round(cpu_total, 4),
        "cpu_percent_sampled": round(cpu_total / max(elapsed, 1e-9) * 100, 1),
        "memory_metric": memory_metric,
        "pss_complete": bool(pss_complete_all and sampled),
        "peak_tree_memory_mib_sampled": round(selected_tree / 1024 / 1024, 2),
        "largest_process_memory_mib_sampled": round(selected_largest / 1024 / 1024, 2),
        "peak_tree_pss_mib_sampled": round(peak_tree_pss / 1024 / 1024, 2),
        "peak_tree_rss_mib_sampled": round(peak_tree_rss / 1024 / 1024, 2),
        "largest_process_pss_mib_sampled": round(peak_largest_pss / 1024 / 1024, 2),
        "largest_process_rss_mib_sampled": round(peak_largest_rss / 1024 / 1024, 2),
        "sample_interval_ms": int(SAMPLE_INTERVAL * 1000),
    }
    if exit_code != 0:
        detail = stderr.decode("utf-8", "replace")[-5000:]
        raise RuntimeError(f"{label} exited {exit_code}:\n{detail}")
    return result, stdout

def _tesseract_child(image_path: str) -> int:
    try:
        import pytesseract
        from pytesseract import Output
    except ImportError:
        print("pytesseract is not installed; activate .venv and install pytesseract pillow", file=sys.stderr)
        return 2

    data = pytesseract.image_to_data(
        image_path,
        lang="chi_sim",
        config="--oem 1 --psm 3",
        output_type=Output.DICT,
    )
    groups: dict[tuple[int, int, int, int], list[str]] = {}
    confidences: list[float] = []
    word_count = 0
    for i, raw in enumerate(data.get("text", [])):
        token = str(raw).strip()
        if not token:
            continue
        try:
            confidence = float(data["conf"][i])
        except (ValueError, TypeError, KeyError):
            confidence = -1
        if confidence >= 0:
            confidences.append(confidence)
        key = tuple(int(data[name][i]) for name in ("page_num", "block_num", "par_num", "line_num"))
        groups.setdefault(key, []).append(token)
        word_count += 1

    lines = [" ".join(groups[key]) for key in sorted(groups)]
    payload = {
        "engine": "pytesseract",
        "text": "\n".join(lines),
        "line_count": len(lines),
        "region_count": word_count,
        "mean_confidence": round(sum(confidences) / len(confidences), 2) if confidences else None,
    }
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    return 0


def parse_gouia_output(data: bytes) -> dict[str, Any]:
    try:
        payload = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise RuntimeError(f"GouiaOCR did not emit valid JSON (-json required): {exc}; output={data[:500]!r}")
    if not isinstance(payload, dict):
        raise RuntimeError("GouiaOCR JSON result is not an object")
    if payload.get("error"):
        raise RuntimeError(f"GouiaOCR error: {payload['error']}")
    lines = payload.get("lines") or []
    regions = payload.get("regions") or []
    confidences = []
    for line in lines:
        try:
            confidences.append(float(line.get("confidence")))
        except (TypeError, ValueError, AttributeError):
            pass
    if not confidences:
        for region in regions:
            try:
                confidences.append(float(region.get("accuracy")))
            except (TypeError, ValueError, AttributeError):
                pass
    return {
        "engine": "GouiaOCR ncnn",
        "text": str(payload.get("text") or payload.get("allText") or ""),
        "line_count": len(lines) if lines else len(regions),
        "region_count": len(regions) if regions else len(lines),
        "mean_confidence": round(sum(confidences) / len(confidences), 2) if confidences else None,
        "raw": payload,
    }


def normalize_text(text: str) -> str:
    # Normalize Unicode and ignore whitespace differences between OCR engines.
    return "".join(ch for ch in unicodedata.normalize("NFC", text) if not ch.isspace())


def edit_distance(a: str, b: str) -> int:
    if len(a) < len(b):
        a, b = b, a
    previous = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        current = [i]
        for j, cb in enumerate(b, 1):
            current.append(min(current[-1] + 1, previous[j] + 1, previous[j - 1] + (ca != cb)))
        previous = current
    return previous[-1]


def accuracy_against_truth(text: str, truth: str) -> dict[str, Any]:
    predicted = normalize_text(text)
    expected = normalize_text(truth)
    errors = edit_distance(predicted, expected)
    cer = errors / max(1, len(expected))
    return {
        "truth_chars": len(expected),
        "recognized_chars": len(predicted),
        "edit_distance": errors,
        "cer": round(cer, 6),
        "character_accuracy_pct": round(max(0.0, 1.0 - cer) * 100, 2),
    }


def median_metric(runs: list[dict[str, Any]], key: str) -> float:
    return float(statistics.median(float(item[key]) for item in runs))


def main() -> int:
    parser = argparse.ArgumentParser(description="Compare GouiaOCR and pytesseract on one image")
    parser.add_argument("--bin", default="dist/gouiaocr", help="GouiaOCR binary")
    parser.add_argument("--image", default="", help="one image to compare")
    parser.add_argument("--truth", default="", help="optional UTF-8 ground-truth text file for CER")
    parser.add_argument("--threads", type=int, default=1)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--out", default="", help="report JSON path")
    parser.add_argument("--_tesseract-child", dest="tesseract_child", default="", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if args.tesseract_child:
        return _tesseract_child(args.tesseract_child)
    if not args.image:
        parser.error("--image is required")

    image = Path(args.image).resolve()
    binary = Path(args.bin).resolve()
    if not image.is_file():
        parser.error(f"image not found: {image}")
    if not binary.is_file():
        parser.error(f"GouiaOCR binary not found: {binary}")
    if args.threads < 1 or args.rounds < 1:
        parser.error("--threads and --rounds must be >= 1")
    if shutil.which("tesseract") is None:
        parser.error("tesseract not found; install tesseract-ocr and tesseract-ocr-chi-sim")
    try:
        import pytesseract  # noqa: F401
    except ImportError:
        parser.error("pytesseract not installed; activate .venv and install pytesseract pillow")

    truth_path = Path(args.truth).resolve() if args.truth else None
    if truth_path and not truth_path.is_file():
        parser.error(f"ground-truth file not found: {truth_path}")
    if truth_path is None:
        candidate = Path("bench/ground-truth") / f"{image.stem}.txt"
        if candidate.is_file():
            truth_path = candidate.resolve()

    env_gouia = os.environ.copy()
    env_tess = env_gouia.copy()
    env_tess["OMP_THREAD_LIMIT"] = "1"
    env_tess["OMP_NUM_THREADS"] = "1"

    gouia_cmd = [str(binary), "-image", str(image), "-threads", str(args.threads), "-workers", "1", "-json"]
    tess_cmd = [sys.executable, str(Path(__file__).resolve()), "--_tesseract-child", str(image)]

    def run_gouia(label: str):
        metrics, stdout = run_monitored(label, gouia_cmd, env_gouia)
        parsed = parse_gouia_output(stdout)
        return metrics, parsed

    def run_tess(label: str):
        metrics, stdout = run_monitored(label, tess_cmd, env_tess)
        try:
            parsed = json.loads(stdout.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise RuntimeError(f"pytesseract helper returned invalid JSON: {exc}; output={stdout[:500]!r}")
        return metrics, parsed

    print(f"Image: {image} ({image.stat().st_size} bytes)", flush=True)
    print("Mode: one-image process run; elapsed time includes process/model startup.", flush=True)
    print(f"Threads: GouiaOCR={args.threads}; Tesseract OMP=1; measured rounds={args.rounds}", flush=True)

    # Warm each engine once; warm-up data are intentionally excluded.
    run_gouia("GouiaOCR warmup")
    run_tess("pytesseract warmup")

    gouia_runs: list[dict[str, Any]] = []
    tess_runs: list[dict[str, Any]] = []
    representative_g: dict[str, Any] | None = None
    representative_t: dict[str, Any] | None = None
    for index in range(1, args.rounds + 1):
        print(f"\n--- round {index}/{args.rounds} ---", flush=True)
        if index % 2:
            gm, gp = run_gouia(f"GouiaOCR pass {index}")
            tm, tp = run_tess(f"pytesseract pass {index}")
        else:
            tm, tp = run_tess(f"pytesseract pass {index}")
            gm, gp = run_gouia(f"GouiaOCR pass {index}")
        gouia_runs.append(gm)
        tess_runs.append(tm)
        representative_g, representative_t = gp, tp
        print(f"  GouiaOCR: {gm['wall_sec']:.4f}s, CPU {gm['cpu_sec_sampled']:.4f}s, {gm['peak_tree_memory_mib_sampled']:.2f} MiB {gm['memory_metric']}")
        print(f"  Tesseract: {tm['wall_sec']:.4f}s, CPU {tm['cpu_sec_sampled']:.4f}s, {tm['peak_tree_memory_mib_sampled']:.2f} MiB {tm['memory_metric']}")

    assert representative_g is not None and representative_t is not None
    # Never mix PSS and RSS values in one median. If even one measured run on
    # either engine cannot read PSS for the complete process tree, compare RSS
    # for every run; both engines then use the same metric.
    all_runs = gouia_runs + tess_runs
    memory_metric = "PSS" if all(run.get("pss_complete", False) for run in all_runs) else "RSS"
    memory_key = "peak_tree_pss_mib_sampled" if memory_metric == "PSS" else "peak_tree_rss_mib_sampled"
    largest_key = "largest_process_pss_mib_sampled" if memory_metric == "PSS" else "largest_process_rss_mib_sampled"

    gouia_summary = {
        "name": "GouiaOCR ncnn",
        "wall_sec_median": round(median_metric(gouia_runs, "wall_sec"), 4),
        "cpu_sec_median_sampled": round(median_metric(gouia_runs, "cpu_sec_sampled"), 4),
        "peak_tree_memory_mib_median_sampled": round(median_metric(gouia_runs, memory_key), 2),
        "largest_process_memory_mib_median_sampled": round(median_metric(gouia_runs, largest_key), 2),
        "memory_metric": memory_metric,
        "line_count": representative_g["line_count"],
        "region_count": representative_g["region_count"],
        "mean_confidence": representative_g["mean_confidence"],
        "text": representative_g["text"],
        "runs": gouia_runs,
    }
    tess_summary = {
        "name": "pytesseract + Tesseract CLI",
        "wall_sec_median": round(median_metric(tess_runs, "wall_sec"), 4),
        "cpu_sec_median_sampled": round(median_metric(tess_runs, "cpu_sec_sampled"), 4),
        "peak_tree_memory_mib_median_sampled": round(median_metric(tess_runs, memory_key), 2),
        "largest_process_memory_mib_median_sampled": round(median_metric(tess_runs, largest_key), 2),
        "memory_metric": memory_metric,
        "line_count": representative_t["line_count"],
        "region_count": representative_t["region_count"],
        "mean_confidence": representative_t["mean_confidence"],
        "text": representative_t["text"],
        "runs": tess_runs,
    }

    ratios = {
        "speed_tesseract_over_gouia": round(tess_summary["wall_sec_median"] / max(gouia_summary["wall_sec_median"], 1e-9), 3),
        "cpu_tesseract_over_gouia": round(tess_summary["cpu_sec_median_sampled"] / max(gouia_summary["cpu_sec_median_sampled"], 1e-9), 3),
        "memory_tesseract_over_gouia": round(tess_summary["peak_tree_memory_mib_median_sampled"] / max(gouia_summary["peak_tree_memory_mib_median_sampled"], 1e-9), 3),
    }
    normalized_g = normalize_text(representative_g["text"])
    normalized_t = normalize_text(representative_t["text"])
    agreement_distance = edit_distance(normalized_g, normalized_t)
    agreement = {
        "normalized_chars_gouia": len(normalized_g),
        "normalized_chars_tesseract": len(normalized_t),
        "edit_distance": agreement_distance,
        "similarity_pct": round((1 - agreement_distance / max(1, len(normalized_g), len(normalized_t))) * 100, 2),
        "note": "Agreement between engines is not ground-truth accuracy.",
    }
    accuracy = None
    if truth_path:
        truth = truth_path.read_text(encoding="utf-8")
        accuracy = {
            "ground_truth_file": str(truth_path),
            "gouia": accuracy_against_truth(representative_g["text"], truth),
            "tesseract": accuracy_against_truth(representative_t["text"], truth),
        }

    print("\n========== SINGLE IMAGE COMPARISON (MEDIAN) ==========")
    print(f"GouiaOCR:  wall={gouia_summary['wall_sec_median']:.4f}s CPU={gouia_summary['cpu_sec_median_sampled']:.4f}s {memory_metric}={gouia_summary['peak_tree_memory_mib_median_sampled']:.2f}MiB")
    print(f"Tesseract: wall={tess_summary['wall_sec_median']:.4f}s CPU={tess_summary['cpu_sec_median_sampled']:.4f}s {memory_metric}={tess_summary['peak_tree_memory_mib_median_sampled']:.2f}MiB")
    print(f"Ratios (Tesseract/Gouia): speed={ratios['speed_tesseract_over_gouia']:.2f}x CPU={ratios['cpu_tesseract_over_gouia']:.2f}x memory({memory_metric})={ratios['memory_tesseract_over_gouia']:.2f}x")
    print(f"Text agreement (not accuracy): {agreement['similarity_pct']:.2f}%")
    if accuracy:
        print(f"CER: GouiaOCR={accuracy['gouia']['cer']:.4f} ({accuracy['gouia']['character_accuracy_pct']:.2f}% char accuracy); Tesseract={accuracy['tesseract']['cer']:.4f} ({accuracy['tesseract']['character_accuracy_pct']:.2f}%)")
    else:
        print("Accuracy: NOT MEASURED (supply --truth path/to/ground-truth.txt for CER)")

    out_path = Path(args.out) if args.out else Path("bench/single-results") / f"{image.stem}-comparison.json"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    report = {
        "image": str(image),
        "image_size_bytes": image.stat().st_size,
        "threads": {"gouia": args.threads, "tesseract_omp": 1},
        "rounds": args.rounds,
        "measurement": "one-image process invocation; process/model startup included; median after one warm-up per engine",
        "memory_metric_used_for_comparison": memory_metric,
        "memory_note": "One common metric is selected across every measured run of both engines: PSS only when all process-tree samples support it; otherwise RSS.",
        "gouia": gouia_summary,
        "pytesseract": tess_summary,
        "ratios_tesseract_over_gouia": ratios,
        "text_agreement": agreement,
        "accuracy_vs_ground_truth": accuracy,
    }
    out_path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"Report: {out_path}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        raise SystemExit(1)
