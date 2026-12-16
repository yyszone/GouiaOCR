#!/usr/bin/env python3
"""Compare system-linked and private-bin/lib worker runs on identical inputs."""
import argparse
import hashlib
import json
import os
import shutil
import statistics
import subprocess
import tempfile
import time
from pathlib import Path

PAGE = os.sysconf("SC_PAGE_SIZE")
HZ = os.sysconf("SC_CLK_TCK")


def read_proc(pid: int):
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
        close = stat.rfind(")")
        fields = stat[close + 2 :].split()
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


def sample_tree(root_pid: int):
    stack, seen = [root_pid], set()
    pss_total = rss_total = rss_max = 0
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
        cpu_by_pid[pid] = cpu
        stack.extend(children)
    return pss_total, rss_total, rss_max, cpu_by_pid, pss_complete and process_count > 0


def run_once(label, binary, worker, model, images, threads):
    cmd = [
        str(binary), "-dir", str(images), "-threads", str(threads), "-workers", "1",
        "-compat", "-worker", str(worker), "-model-config", str(model),
    ]
    env = os.environ.copy()
    # Ensure the system-linked variant cannot accidentally inherit the bundle path.
    env.pop("LD_LIBRARY_PATH", None)
    with tempfile.TemporaryFile() as stdout_file, tempfile.TemporaryFile() as stderr_file:
        start = time.perf_counter()
        proc = subprocess.Popen(cmd, stdout=stdout_file, stderr=stderr_file, env=env)
        peak_pss = peak_rss = peak_rss_one = 0
        pss_complete_all = True
        sampled = False
        cpu_seen = {}
        while proc.poll() is None:
            tree_pss, tree_rss, max_rss, cpu_by_pid, pss_complete = sample_tree(proc.pid)
            if cpu_by_pid:
                sampled = True
                pss_complete_all = pss_complete_all and pss_complete
            peak_rss = max(peak_rss, tree_rss)
            peak_rss_one = max(peak_rss_one, max_rss)
            if pss_complete:
                peak_pss = max(peak_pss, tree_pss)
            for pid, cpu in cpu_by_pid.items():
                cpu_seen[pid] = max(cpu_seen.get(pid, 0.0), cpu)
            time.sleep(0.01)
        rc = proc.wait()
        elapsed = time.perf_counter() - start
        memory_metric = "PSS" if pss_complete_all and sampled else "RSS"
        peak_memory = peak_pss if memory_metric == "PSS" else peak_rss
        cpu_seconds = sum(cpu_seen.values())
        stdout_file.seek(0)
        output = stdout_file.read()
        stderr_file.seek(0)
        stderr = stderr_file.read().decode("utf-8", "replace")[-6000:]
    if rc != 0:
        raise RuntimeError(f"{label} failed (exit={rc}):\n{stderr}")
    return {
        "label": label,
        "wall_sec": elapsed,
        "cpu_sec_sampled": cpu_seconds,
        "cpu_percent_sampled": cpu_seconds / max(elapsed, 1e-9) * 100,
        "memory_metric": memory_metric,
        "peak_tree_memory_mib_sampled": peak_memory / 1024 / 1024,
        "peak_tree_rss_mib_sampled": peak_rss / 1024 / 1024,
        "largest_process_rss_mib_sampled": peak_rss_one / 1024 / 1024,
        "output_sha256": hashlib.sha256(output).hexdigest(),
        "output_lines": len([line for line in output.splitlines() if line.strip()]),
    }


def summarize(label, runs):
    metric = "PSS" if all(x["memory_metric"] == "PSS" for x in runs) else "RSS"
    return {
        "label": label,
        "rounds": len(runs),
        "wall_sec_median": round(statistics.median(x["wall_sec"] for x in runs), 4),
        "cpu_sec_median": round(statistics.median(x["cpu_sec_sampled"] for x in runs), 4),
        "cpu_percent_median": round(statistics.median(x["cpu_percent_sampled"] for x in runs), 2),
        "memory_metric": metric,
        "peak_tree_memory_mib_median": round(statistics.median(x["peak_tree_memory_mib_sampled"] for x in runs), 2),
        "peak_tree_rss_mib_median": round(statistics.median(x["peak_tree_rss_mib_sampled"] for x in runs), 2),
        "largest_process_rss_mib_median": round(statistics.median(x["largest_process_rss_mib_sampled"] for x in runs), 2),
        "output_sha256": runs[-1]["output_sha256"],
        "output_lines": runs[-1]["output_lines"],
        "runs": runs,
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--bin", required=True, help="GouiaOCR CLI binary")
    ap.add_argument("--system-worker", required=True, help="worker built against host shared libraries")
    ap.add_argument("--bundled-worker", required=True, help="worker in package/bin next to package/bin/lib")
    ap.add_argument("--model-config", required=True)
    ap.add_argument("--images", default="bench/images")
    ap.add_argument("--threads", type=int, default=1)
    ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--out", default="bench/bundle-results.json")
    args = ap.parse_args()

    binary = Path(args.bin).resolve()
    system_worker = Path(args.system_worker).resolve()
    bundled_worker = Path(args.bundled_worker).resolve()
    model = Path(args.model_config).resolve()
    images = Path(args.images).resolve()
    for path in (binary, system_worker, bundled_worker, model):
        if not path.is_file():
            raise SystemExit(f"Required file missing: {path}")
    if not images.is_dir() or not any(p.suffix.lower() in {".jpg", ".jpeg", ".png"} for p in images.iterdir() if p.is_file()):
        raise SystemExit(f"No PNG/JPEG benchmark images found: {images}")
    if args.rounds < 3:
        raise SystemExit("Use at least 3 measured rounds; 5 is recommended.")

    if hashlib.sha256(system_worker.read_bytes()).digest() != hashlib.sha256(bundled_worker.read_bytes()).digest():
        raise SystemExit("The two worker files differ; rebuild/package from the same native worker before comparing runtime overhead.")
    bundled_lib_dir = bundled_worker.parent / "lib"
    if not bundled_lib_dir.is_dir() or not any(bundled_lib_dir.iterdir()):
        raise SystemExit(f"Bundled runtime library directory is empty: {bundled_lib_dir}")

    # Copy the same worker to a directory without a sibling lib/ folder. Engine.New
    # then inherits only system libraries for the baseline; the packaged worker
    # gets its adjacent private bin/lib through the adapter's normal launch code.
    with tempfile.TemporaryDirectory(prefix="gouiaocr-system-worker-") as tmp:
        system_copy = Path(tmp) / "gouiaocr-ncnn-worker"
        shutil.copy2(system_worker, system_copy)

        print("[warmup] system runtime", flush=True)
        run_once("system", binary, system_copy, model, images, args.threads)
        print("[warmup] bundled bin/lib runtime", flush=True)
        run_once("bundled", binary, bundled_worker, model, images, args.threads)

        system_runs, bundled_runs = [], []
        for index in range(args.rounds):
            order = [("system", system_copy, system_runs), ("bundled", bundled_worker, bundled_runs)]
            if index % 2:
                order.reverse()
            for label, worker, results in order:
                print(f"[measure] round {index + 1}/{args.rounds}: {label}", flush=True)
                results.append(run_once(label, binary, worker, model, images, args.threads))

    system = summarize("system shared libraries", system_runs)
    bundled = summarize("private bin/lib bundle", bundled_runs)
    same_output = system["output_sha256"] == bundled["output_sha256"] and system["output_lines"] == bundled["output_lines"]
    wall_delta = (bundled["wall_sec_median"] / max(system["wall_sec_median"], 1e-9) - 1) * 100
    cpu_delta = (bundled["cpu_sec_median"] / max(system["cpu_sec_median"], 1e-9) - 1) * 100
    memory_delta = bundled["peak_tree_memory_mib_median"] - system["peak_tree_memory_mib_median"]

    report = {
        "images": str(images),
        "image_count": sum(1 for p in images.iterdir() if p.is_file() and p.suffix.lower() in {".jpg", ".jpeg", ".png"}),
        "threads": args.threads,
        "system": system,
        "bundled": bundled,
        "outputs_identical": same_output,
        "bundled_wall_delta_percent": round(wall_delta, 2),
        "bundled_cpu_delta_percent": round(cpu_delta, 2),
        "bundled_peak_tree_memory_delta_mib": round(memory_delta, 2),
        "note": "Same worker/model/input set; compares loader/runtime packaging overhead only. Linux GLIBC remains a host requirement.",
    }
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")

    print("\n========== SYSTEM vs BUNDLED RUNTIME ==========")
    print(json.dumps({k: system[k] for k in ("wall_sec_median", "cpu_sec_median", "cpu_percent_median", "memory_metric", "peak_tree_memory_mib_median", "output_lines")}, ensure_ascii=False))
    print(json.dumps({k: bundled[k] for k in ("wall_sec_median", "cpu_sec_median", "cpu_percent_median", "memory_metric", "peak_tree_memory_mib_median", "output_lines")}, ensure_ascii=False))
    print(f"Bundled wall-time delta: {wall_delta:+.2f}%")
    print(f"Bundled CPU-time delta: {cpu_delta:+.2f}%")
    print(f"Bundled peak-tree memory delta: {memory_delta:+.2f} MiB")
    print(f"OCR outputs identical: {'YES' if same_output else 'NO'}")
    print(f"Report: {out}")
    if not same_output:
        raise SystemExit("Packaged and system runtime outputs differ; investigate before release.")


if __name__ == "__main__":
    main()
