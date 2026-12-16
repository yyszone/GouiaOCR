#!/usr/bin/env python3
"""Measure unpacked model vs one-file model bundle (cold extraction and warm cache)."""
import argparse
import hashlib
import json
import os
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
        fields = stat[stat.rfind(")") + 2 :].split()
        cpu = (int(fields[11]) + int(fields[12])) / HZ
        pss = None
        try:
            for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
                if line.startswith("Pss:"):
                    pss = int(line.split()[1]) * 1024
                    break
        except (FileNotFoundError, PermissionError, ValueError):
            pass
        rss = int(Path(f"/proc/{pid}/statm").read_text().split()[1]) * PAGE
        children_file = Path(f"/proc/{pid}/task/{pid}/children")
        children = [int(x) for x in children_file.read_text().split()] if children_file.exists() else []
        return pss, rss, cpu, children
    except (FileNotFoundError, ProcessLookupError, PermissionError, ValueError, IndexError):
        return None


def sample_tree(root_pid: int):
    stack, seen = [root_pid], set()
    pss_total = rss_total = 0
    cpu_by_pid = {}
    pss_complete = True
    count = 0
    while stack:
        pid = stack.pop()
        if pid in seen:
            continue
        seen.add(pid)
        item = read_proc(pid)
        if item is None:
            continue
        pss, rss, cpu, children = item
        count += 1
        rss_total += rss
        if pss is None:
            pss_complete = False
        else:
            pss_total += pss
        cpu_by_pid[pid] = cpu
        stack.extend(children)
    return pss_total, rss_total, cpu_by_pid, pss_complete and count > 0


def run_once(label, binary, worker, model_config, archive, images, threads, cache_dir):
    cmd = [
        str(binary), "-dir", str(images), "-threads", str(threads), "-workers", "1",
        "-compat", "-worker", str(worker), "-model-config", str(model_config),
    ]
    env = os.environ.copy()
    env["GOUIAOCR_MODEL_ARCHIVE"] = str(archive)
    env["XDG_CACHE_HOME"] = str(cache_dir)
    env.pop("GOUIAOCR_VERBOSE", None)
    with tempfile.TemporaryFile() as stdout_file, tempfile.TemporaryFile() as stderr_file:
        start = time.perf_counter()
        proc = subprocess.Popen(cmd, stdout=stdout_file, stderr=stderr_file, env=env)
        peak_pss = peak_rss = 0
        pss_all = True
        sampled = False
        cpu_seen = {}
        while proc.poll() is None:
            tree_pss, tree_rss, cpu_by_pid, pss_ok = sample_tree(proc.pid)
            if cpu_by_pid:
                sampled = True
                pss_all = pss_all and pss_ok
                peak_rss = max(peak_rss, tree_rss)
                if pss_ok:
                    peak_pss = max(peak_pss, tree_pss)
                for pid, cpu in cpu_by_pid.items():
                    cpu_seen[pid] = max(cpu_seen.get(pid, 0.0), cpu)
            time.sleep(0.01)
        rc = proc.wait()
        elapsed = time.perf_counter() - start
        stdout_file.seek(0)
        output = stdout_file.read()
        stderr_file.seek(0)
        stderr = stderr_file.read().decode("utf-8", "replace")[-6000:]
    if rc != 0:
        raise RuntimeError(f"{label} failed (exit={rc}):\n{stderr}")
    metric = "PSS" if pss_all and sampled else "RSS"
    memory = peak_pss if metric == "PSS" else peak_rss
    return {
        "label": label,
        "wall_sec": elapsed,
        "cpu_sec_sampled": sum(cpu_seen.values()),
        "memory_metric": metric,
        "peak_tree_memory_mib_sampled": memory / 1024 / 1024,
        "output_sha256": hashlib.sha256(output).hexdigest(),
        "output_lines": len([line for line in output.splitlines() if line.strip()]),
    }


def summarize(label, runs):
    metric = "PSS" if all(item["memory_metric"] == "PSS" for item in runs) else "RSS"
    return {
        "label": label,
        "rounds": len(runs),
        "wall_sec_median": round(statistics.median(x["wall_sec"] for x in runs), 4),
        "cpu_sec_median": round(statistics.median(x["cpu_sec_sampled"] for x in runs), 4),
        "memory_metric": metric,
        "peak_tree_memory_mib_median": round(statistics.median(x["peak_tree_memory_mib_sampled"] for x in runs), 2),
        "output_sha256": runs[-1]["output_sha256"],
        "output_lines": runs[-1]["output_lines"],
        "runs": runs,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin", required=True)
    parser.add_argument("--worker", required=True)
    parser.add_argument("--model-config", required=True)
    parser.add_argument("--model-archive", required=True)
    parser.add_argument("--images", required=True)
    parser.add_argument("--threads", type=int, default=1)
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--out", default="bench/model-bundle-results.json")
    args = parser.parse_args()

    binary, worker = Path(args.bin).resolve(), Path(args.worker).resolve()
    model, archive, images = Path(args.model_config).resolve(), Path(args.model_archive).resolve(), Path(args.images).resolve()
    for path in (binary, worker, model, archive):
        if not path.is_file():
            raise SystemExit(f"Required file missing: {path}")
    image_count = sum(1 for p in images.iterdir() if p.is_file() and p.suffix.lower() in {".png", ".jpg", ".jpeg"}) if images.is_dir() else 0
    if image_count == 0:
        raise SystemExit(f"No PNG/JPEG test images found: {images}")
    if args.rounds < 3:
        raise SystemExit("Use at least 3 rounds; 5 is recommended.")

    flat_runs, cold_runs, warm_runs = [], [], []
    with tempfile.TemporaryDirectory(prefix="gouiaocr-model-cache-") as tmp:
        cache_root = Path(tmp)
        warm_cache = cache_root / "warm"
        # Warm both paths before measuring.
        print("[warmup] unpacked model directory", flush=True)
        run_once("unpacked", binary, worker, model, archive, images, args.threads, cache_root / "flat-warm")
        print("[warmup] model archive (cold extraction)", flush=True)
        run_once("bundle-cold-warmup", binary, worker, cache_root / "missing" / "config.json", archive, images, args.threads, warm_cache)
        print("[warmup] model archive (cache hit)", flush=True)
        run_once("bundle-warm", binary, worker, cache_root / "missing" / "config.json", archive, images, args.threads, warm_cache)

        for i in range(args.rounds):
            print(f"[measure] round {i + 1}/{args.rounds}: unpacked", flush=True)
            flat_runs.append(run_once("unpacked", binary, worker, model, archive, images, args.threads, cache_root / "flat" / str(i)))

            cold_cache = cache_root / "cold" / str(i)
            print(f"[measure] round {i + 1}/{args.rounds}: bundle cold extract", flush=True)
            cold_runs.append(run_once("bundle-cold", binary, worker, cache_root / "missing" / "config.json", archive, images, args.threads, cold_cache))

            print(f"[measure] round {i + 1}/{args.rounds}: bundle warm cache", flush=True)
            warm_runs.append(run_once("bundle-warm", binary, worker, cache_root / "missing" / "config.json", archive, images, args.threads, warm_cache))

    flat = summarize("unpacked model files", flat_runs)
    cold = summarize("one-file bundle (first launch/extract)", cold_runs)
    warm = summarize("one-file bundle (cache hit)", warm_runs)
    identical = len({flat["output_sha256"], cold["output_sha256"], warm["output_sha256"]}) == 1
    report = {
        "image_count": image_count,
        "threads": args.threads,
        "unpacked": flat,
        "bundle_cold": cold,
        "bundle_warm": warm,
        "outputs_identical": identical,
        "cold_extra_wall_sec": round(cold["wall_sec_median"] - flat["wall_sec_median"], 4),
        "warm_extra_wall_sec": round(warm["wall_sec_median"] - flat["wall_sec_median"], 4),
        "note": "Cold bundle runs include one-time extraction; warm runs reuse the SHA256-keyed user cache. OCR worker, model weights and image set are otherwise identical.",
    }
    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    print("\n========== UNPACKED vs ONE-FILE MODEL ==========")
    for item in (flat, cold, warm):
        print(json.dumps({k: item[k] for k in ("label", "wall_sec_median", "cpu_sec_median", "memory_metric", "peak_tree_memory_mib_median", "output_lines")}, ensure_ascii=False))
    print(f"Cold extraction extra wall time: {report['cold_extra_wall_sec']:+.4f}s")
    print(f"Warm cache extra wall time: {report['warm_extra_wall_sec']:+.4f}s")
    print(f"OCR outputs identical: {'YES' if identical else 'NO'}")
    print(f"Report: {out}")
    if not identical:
        raise SystemExit("OCR outputs differ between unpacked and model-bundle mode.")


if __name__ == "__main__":
    main()
