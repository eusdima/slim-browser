#!/usr/bin/env python3
"""
Slim Browser Benchmark Suite (stdlib-only)
Measures wall-clock latency, peak physical RAM, and token compression across:
  - Tier 0 (HTTP/3 + HTML/MD Distiller)
  - Tier 1 (Lightpanda V8 Headless CDP)
  - Tier 2 (Native macOS WebKit)
  - Headless Chrome (if installed on macOS)
"""

import json
import os
import shutil
import subprocess
import sys
import time
import urllib.request

DEFAULT_URLS = [
    "https://example.com",
    "https://news.ycombinator.com",
    "https://en.wikipedia.org/wiki/WebKit",
]

CHROME_CANDIDATES = [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    shutil.which("google-chrome") or "",
    shutil.which("chromium") or "",
]


def find_slim_binary():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    for rel in [".build/release/slim", ".build/debug/slim"]:
        p = os.path.join(root, rel)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return shutil.which("slim")


def find_chrome_binary():
    for c in CHROME_CANDIDATES:
        if c and os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return None


def run_slim(slim_bin, args):
    t0 = time.perf_counter()
    proc = subprocess.run(
        [slim_bin] + args,
        capture_output=True,
        text=True,
        check=False,
    )
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}")
    return proc.stdout, elapsed_ms


def bench_slim_tier(slim_bin, tier_str, urls):
    results = []
    peak_ram_mb = 0.0
    for url in urls:
        try:
            out, wall_ms = run_slim(slim_bin, ["open", url, "--tier", tier_str, "--json"])
            data = json.loads(out)
            tab_id = data["tab"]["id"]
            actual_tier = data["tab"]["tier"]
            snap = data.get("snapshot") or {}
            raw_html = snap.get("rawHTMLLength", 0)
            est_tokens = snap.get("estimatedTokens", 0)
            raw_tokens = max(1, raw_html // 4) if raw_html else 0
            compression = (1.0 - (est_tokens / raw_tokens)) * 100.0 if raw_tokens > 0 else 0.0

            stats_out, _ = run_slim(slim_bin, ["stats", "--json"])
            stats = json.loads(stats_out)
            ram_mb = stats.get("totalFootprintBytes", 0) / (1024.0 * 1024.0)
            peak_ram_mb = max(peak_ram_mb, ram_mb)

            run_slim(slim_bin, ["close", tab_id])
            results.append({
                "url": url,
                "actual_tier": actual_tier,
                "wall_ms": wall_ms,
                "ram_mb": ram_mb,
                "raw_tokens": raw_tokens,
                "slim_tokens": est_tokens,
                "compression_pct": compression,
            })
        except Exception as exc:
            results.append({"url": url, "error": str(exc)})
    return results, peak_ram_mb


def bench_headless_chrome(chrome_bin, urls):
    results = []
    peak_ram_mb = 0.0
    for url in urls:
        t0 = time.perf_counter()
        proc = subprocess.run(
            [
                "/usr/bin/time", "-l",
                chrome_bin,
                "--headless=new",
                "--disable-gpu",
                "--no-sandbox",
                "--dump-dom",
                url,
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        wall_ms = (time.perf_counter() - t0) * 1000.0
        # Parse macOS `/usr/bin/time -l` peak memory footprint (bytes)
        ram_mb = 0.0
        for line in proc.stderr.splitlines():
            if "peak memory footprint" in line:
                parts = line.strip().split()
                if parts and parts[0].isdigit():
                    ram_mb = int(parts[0]) / (1024.0 * 1024.0)
            elif ram_mb == 0.0 and "maximum resident set size" in line:
                parts = line.strip().split()
                if parts and parts[0].isdigit():
                    ram_mb = int(parts[0]) / (1024.0 * 1024.0)
        peak_ram_mb = max(peak_ram_mb, ram_mb)
        dom_len = len(proc.stdout)
        results.append({
            "url": url,
            "wall_ms": wall_ms,
            "ram_mb": ram_mb,
            "raw_tokens": max(1, dom_len // 4),
        })
    return results, peak_ram_mb


def print_table(label, results, peak_ram_mb):
    print(f"\n=== {label} (Peak RAM: {peak_ram_mb:.1f} MB) ===")
    print(f"{'URL':<40} {'Latency':>9} {'RAM':>8} {'Raw Tok':>9} {'Slim Tok':>9} {'Saved':>7}")
    print("-" * 88)
    for r in results:
        if "error" in r:
            print(f"{r['url']:<40} ERROR: {r['error']}")
            continue
        slim_tok = r.get("slim_tokens", r.get("raw_tokens", 0))
        comp = r.get("compression_pct", 0.0)
        print(
            f"{r['url'][:40]:<40} {r['wall_ms']:>7.0f}ms {r['ram_mb']:>6.1f}MB "
            f"{r.get('raw_tokens', 0):>9d} {slim_tok:>9d} {comp:>6.1f}%"
        )


def main():
    urls = sys.argv[1:] if len(sys.argv) > 1 else DEFAULT_URLS
    slim_bin = find_slim_binary()
    if not slim_bin:
        print("Error: slim binary not found. Run `swift build -c release` first.", file=sys.stderr)
        sys.exit(1)

    print(f"Benchmarking {len(urls)} URLs with slim={slim_bin}")
    run_slim(slim_bin, ["daemon", "start"])

    for tier_str, label in [("0", "Tier 0 (HTTP/3 Distiller)"), ("1", "Tier 1 (Lightpanda V8)"), ("2", "Tier 2 (WebKit Visual)")]:
        res, peak = bench_slim_tier(slim_bin, tier_str, urls)
        print_table(label, res, peak)

    chrome_bin = find_chrome_binary()
    if chrome_bin:
        res, peak = bench_headless_chrome(chrome_bin, urls)
        print_table("Baseline: Headless Chrome", res, peak)
    else:
        print("\n(Headless Chrome not found; skipping Chrome baseline)")


if __name__ == "__main__":
    main()
