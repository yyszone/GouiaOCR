#!/usr/bin/env python3
"""Fair Linux process-tree benchmark for GouiaOCR and pytesseract/Tesseract."""
import argparse
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PAGE = os.sysconf("SC_PAGE_SIZE")
HZ = os.sysconf("SC_CLK_TCK")


def read_proc(pid):
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
        close = stat.rfind(")")
        fields = stat[close + 2:].split()
        cpu = (int(fields[11]) + int(fields[12])) / HZ
        statm = Path(f"/proc/{pid}/statm").read_text().split()
        rss = int(statm[1]) * PAGE
        pss = None
        try:
            for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
                if line.startswith("Pss:"):
                    pss = int(line.split()[1]) * 1024
                    break
        except (FileNotFoundError, PermissionError, ValueError):
            pass
        children_file = Path(f"/proc/{pid}/task/{pid}/children")
        children = [int(x) for x in children_file.read_text().split()] if children_file.exists() else []
        return pss, rss, cpu, children
    except (FileNotFoundError, ProcessLookupError, PermissionError, ValueError, IndexError):
        return None


def sample_tree(root_pid):
    stack = [root_pid]
    seen = set()
    pss_total = pss_max = rss_total = rss_max = 0
    cpu_by_pid = {}
    pss_complete = True
    process_count = 0
    while stack:
        pid = stack.pop()
        if pid in seen:
            continue
        seen.add(pid)
        item = read_proc(pid)
        if item is None:
            continue
        pss, rss, cpu, children = item
        process_count += 1
        rss_total += rss
        rss_max = max(rss_max, rss)
        if pss is None:
            pss_complete = False
        else:
            pss_total += pss
            pss_max = max(pss_max, pss)
        cpu_by_pid[pid] = cpu
        stack.extend(children)
    return pss_total, pss_max, rss_total, rss_max, cpu_by_pid, pss_complete and process_count > 0


def run(label, command, env, warmup=False):
    if warmup:
        print(f"[warmup] {label}", flush=True)
    else:
        print(f"[measure] {label}", flush=True)
    with tempfile.TemporaryFile() as stderr_file:
        start = time.perf_counter()
        proc = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=stderr_file, env=env)
        peak_tree_pss = peak_proc_pss = peak_tree_rss = peak_proc_rss = 0
        cpu_seen = {}
        pss_complete_all = True
        sampled = False
        while proc.poll() is None:
            tree_pss, max_pss, tree_rss, max_rss, cpu_by_pid, pss_complete = sample_tree(proc.pid)
            if cpu_by_pid:
                sampled = True
                pss_complete_all = pss_complete_all and pss_complete
            peak_tree_rss = max(peak_tree_rss, tree_rss)
            peak_proc_rss = max(peak_proc_rss, max_rss)
            if pss_complete:
                peak_tree_pss = max(peak_tree_pss, tree_pss)
                peak_proc_pss = max(peak_proc_pss, max_pss)
            for pid, cpu in cpu_by_pid.items():
                cpu_seen[pid] = max(cpu_seen.get(pid, 0.0), cpu)
            time.sleep(0.01)
        rc = proc.wait()
        data = read_proc(proc.pid)
        if data:
            cpu_seen[proc.pid] = max(cpu_seen.get(proc.pid, 0.0), data[2])
        elapsed = time.perf_counter() - start
        cpu_seconds = sum(cpu_seen.values())
        stderr_file.seek(0)
        tail = stderr_file.read().decode("utf-8", "replace")[-6000:]
    memory_metric = "PSS" if pss_complete_all and sampled else "RSS"
    selected_tree = peak_tree_pss if memory_metric == "PSS" else peak_tree_rss
    selected_proc = peak_proc_pss if memory_metric == "PSS" else peak_proc_rss
    result = {
        "name": label,
        "exit": rc,
        "wall_sec": round(elapsed, 3),
        "cpu_sec_sampled": round(cpu_seconds, 3),
        "cpu_percent_sampled": round(cpu_seconds / max(elapsed, 1e-9) * 100, 1),
        "memory_metric": memory_metric,
        "pss_complete": bool(pss_complete_all and sampled),
        "peak_tree_memory_mib_sampled": round(selected_tree / 1024 / 1024, 2),
        "largest_process_memory_mib_sampled": round(selected_proc / 1024 / 1024, 2),
        "peak_tree_pss_mib_sampled": round(peak_tree_pss / 1024 / 1024, 2),
        "peak_tree_rss_mib_sampled": round(peak_tree_rss / 1024 / 1024, 2),
        "largest_process_pss_mib_sampled": round(peak_proc_pss / 1024 / 1024, 2),
        "largest_process_rss_mib_sampled": round(peak_proc_rss / 1024 / 1024, 2),
    }
    if rc != 0:
        print(tail, file=sys.stderr)
    return result

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="dist/gouiaocr")
    ap.add_argument("--images", default="bench/images")
    ap.add_argument("--threads", type=int, default=1)
    ap.add_argument("--out", default="bench/compare-results.json")
    args = ap.parse_args()

    binary = str(Path(args.bin).resolve())
    images = str(Path(args.images).resolve())
    # Keep the benchmark helper in bench/ (where the source package stores it),
    # but also accept scripts/bench_tesseract.py for older/local layouts.
    script_candidates = [
        Path(__file__).with_name("bench_tesseract.py").resolve(),
        (Path(__file__).resolve().parent.parent / "bench" / "bench_tesseract.py").resolve(),
    ]
    script_path = next((candidate for candidate in script_candidates if candidate.is_file()), None)
    if script_path is None:
        expected = "\n".join(f"  - {candidate}" for candidate in script_candidates)
        raise SystemExit("pytesseract helper not found; expected one of:\n" + expected)
    script = str(script_path)
    if not Path(binary).is_file():
        raise SystemExit(f"GouiaOCR binary not found: {binary}")
    if not Path(images).is_dir():
        raise SystemExit(f"image directory not found: {images}")
    if shutil.which("tesseract") is None:
        raise SystemExit("tesseract not found; install tesseract-ocr and tesseract-ocr-chi-sim")
    try:
        import pytesseract  # noqa: F401
    except ImportError:
        raise SystemExit("pytesseract is not installed; activate your .venv and install pytesseract pillow")

    base_env = os.environ.copy()
    gouia = [binary, "-dir", images, "-threads", str(args.threads), "-workers", "1", "-compat"]
    tess_env = base_env.copy()
    tess_env["OMP_THREAD_LIMIT"] = "1"
    tess_env["OMP_NUM_THREADS"] = "1"
    tess = [sys.executable, script, images]

    # Same warm-up policy for both engines; measured runs occur after warm-up.
    if run("GouiaOCR warmup", gouia, base_env, True)["exit"] != 0:
        raise SystemExit("GouiaOCR warmup failed")
    if run("pytesseract warmup", tess, tess_env, True)["exit"] != 0:
        raise SystemExit("pytesseract warmup failed")

    gouia_runs = []
    tess_runs = []
    for i in range(1, 4):
        print(f"\n--- measured pass {i}/3 ---")
        a_run = run(f"GouiaOCR ncnn ({args.threads} thread) pass {i}", gouia, base_env)
        b_run = run(f"pytesseract + Tesseract CLI pass {i}", tess, tess_env)
        if a_run["exit"] != 0 or b_run["exit"] != 0:
            raise SystemExit("benchmark command failed; inspect stderr above")
        gouia_runs.append(a_run)
        tess_runs.append(b_run)

    all_runs = gouia_runs + tess_runs
    memory_metric = "PSS" if all(run.get("pss_complete", False) for run in all_runs) else "RSS"
    memory_key = "peak_tree_pss_mib_sampled" if memory_metric == "PSS" else "peak_tree_rss_mib_sampled"
    largest_key = "largest_process_pss_mib_sampled" if memory_metric == "PSS" else "largest_process_rss_mib_sampled"

    def median_result(name, runs):
        result = {"name": name, "runs": runs, "exit": 0, "memory_metric": memory_metric}
        result["wall_sec"] = round(statistics.median(x["wall_sec"] for x in runs), 3)
        result["cpu_sec_sampled"] = round(statistics.median(x["cpu_sec_sampled"] for x in runs), 3)
        result["cpu_percent_sampled"] = round(statistics.median(x["cpu_percent_sampled"] for x in runs), 2)
        result["peak_tree_memory_mib_sampled"] = round(statistics.median(x[memory_key] for x in runs), 2)
        result["largest_process_memory_mib_sampled"] = round(statistics.median(x[largest_key] for x in runs), 2)
        return result

    a = median_result(f"GouiaOCR ncnn ({args.threads} thread), median of 3", gouia_runs)
    b = median_result("pytesseract + Tesseract CLI (OMP=1), median of 3", tess_runs)

    print("\n========== FAIR PROCESS-TREE COMPARISON (MEDIAN OF 3) ==========")
    for item in (a, b):
        print(json.dumps(item, ensure_ascii=False))
    print(f"Speed ratio (Tesseract/Gouia wall): {b['wall_sec']/a['wall_sec']:.2f}x")
    print(f"CPU ratio (Tesseract/Gouia CPU): {b['cpu_sec_sampled']/max(a['cpu_sec_sampled'],1e-9):.2f}x")
    memory_ratio = b["peak_tree_memory_mib_sampled"] / max(a["peak_tree_memory_mib_sampled"], 1e-9)
    ratios = {
        "speed": b["wall_sec"] / max(a["wall_sec"], 1e-9),
        "cpu": b["cpu_sec_sampled"] / max(a["cpu_sec_sampled"], 1e-9),
        "memory": memory_ratio,
    }
    print(f"Memory ratio (Tesseract/Gouia {memory_metric}): {memory_ratio:.2f}x")
    print("\n========== PER-METRIC RESULT ==========")
    for name, ratio in ratios.items():
        print(f"{name}: {'PASS' if ratio > 1.0 else 'NOT YET'} ({ratio:.2f}x; >1 means GouiaOCR uses less time/resources)")
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps({"gouia": a, "pytesseract": b, "memory_metric_used_for_comparison": memory_metric, "ratios": ratios,
                               "all_metrics_better": all(v > 1.0 for v in ratios.values())},
                              indent=2, ensure_ascii=False) + "\n")
    print(f"Report: {out}")


if __name__ == "__main__":
    main()
