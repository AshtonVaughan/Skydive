#!/usr/bin/env python3
"""
Experiment 2 — Real Apple M6 Holo-3.1-0.8B MLX 8-bit Resolution-Scaling Benchmark.
Waits for holo_server (127.0.0.1:4790), runs synthetic macOS UI grounding tests across
512x288, 768x432, 1280x720, and 1920x1080, verifies hit accuracy, and pushes live telemetry.
"""
import base64
import io
import json
import os
import statistics
import time
import urllib.request
from PIL import Image, ImageDraw

from pathlib import Path
HOLO_URL = os.environ.get("HOLO_SERVER_URL", "http://127.0.0.1:4790")
DASH_URL = os.environ.get("DASHBOARD_URL", "http://127.0.0.1:4789")
OUT_PATH = str(Path(__file__).resolve().parent.parent / "benchmarks" / "holo-m6-scaling.json")


def post_json(url, obj, timeout=30):
    req = urllib.request.Request(
        url, data=json.dumps(obj).encode(), headers={"Content-Type": "application/json"}, method="POST"
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def wait_ready(max_wait=180):
    t0 = time.time()
    while time.time() - t0 < max_wait:
        try:
            with urllib.request.urlopen(f"{HOLO_URL}/health", timeout=3) as r:
                d = json.loads(r.read().decode())
                if d.get("ready"):
                    return d
        except Exception:
            pass
        time.sleep(2)
    raise RuntimeError("holo_server did not become ready in time")


def make_ui_scene(w: int, h: int):
    img = Image.new("RGB", (w, h), (15, 23, 42))
    dr = ImageDraw.Draw(img)
    # Top toolbar
    bar_h = max(36, int(h * 0.065))
    dr.rectangle([0, 0, w, bar_h], fill=(30, 41, 59))
    # Buttons with ground-truth rects
    bw, bh = max(90, int(w * 0.11)), max(30, int(h * 0.055))
    buttons = [
        ("Save Changes", (int(w * 0.14), int(h * 0.25)), (37, 99, 235)),
        ("Export PDF", (int(w * 0.45), int(h * 0.48)), (16, 185, 129)),
        ("Delete Draft", (int(w * 0.72), int(h * 0.68)), (225, 29, 72)),
    ]
    gt = {}
    for label, (x0, y0), color in buttons:
        x1, y1 = x0 + bw, y0 + bh
        dr.rounded_rectangle([x0, y0, x1, y1], radius=8, fill=color)
        dr.text((x0 + 12, y0 + bh // 3), label, fill=(255, 255, 255))
        gt[label] = (x0, y0, x1, y1)
    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=85)
    return base64.b64encode(buf.getvalue()).decode(), gt


def main():
    health = wait_ready()
    print("[bench_holo] Server ready:", health, flush=True)

    configs = [
        ("512px", 512, 288, 512),
        ("768px", 768, 432, 768),
        ("720p", 1280, 720, 1280),
        ("1080p", 1920, 1080, 1920),
    ]
    results = []
    for label, w, h, max_side in configs:
        img_b64, gt = make_ui_scene(w, h)
        # 1 warmup + 6 timed trials (2 per button)
        _ = post_json(f"{HOLO_URL}/ground", {"prompt": "Click the Export PDF button", "image_b64": img_b64, "width": w, "height": h, "max_side": max_side})
        ttfts, totals, hits = [], [], 0
        trials = list(gt.items()) * 2
        sample_raw = ""
        for btn, (x0, y0, x1, y1) in trials:
            res = post_json(f"{HOLO_URL}/ground", {
                "prompt": f"Click the {btn} button",
                "image_b64": img_b64,
                "width": w,
                "height": h,
                "max_side": max_side,
            })
            ttfts.append(res["ttft_ms"])
            totals.append(res["total_ms"])
            sample_raw = res.get("raw", "")
            if res.get("ok") and x0 - 8 <= res["x"] <= x1 + 8 and y0 - 8 <= res["y"] <= y1 + 8:
                hits += 1
        row = {
            "resolution": label,
            "width": w,
            "height": h,
            "trials": len(trials),
            "hits": hits,
            "accuracy_pct": round(100.0 * hits / len(trials), 1),
            "ttft_p50_ms": round(statistics.median(ttfts), 1),
            "total_p50_ms": round(statistics.median(totals), 1),
            "total_mean_ms": round(statistics.mean(totals), 1),
            "sample_raw": sample_raw,
        }
        results.append(row)
        print(f"[bench_holo] {label}: TTFT p50={row['ttft_p50_ms']}ms | Total p50={row['total_p50_ms']}ms | Acc={row['accuracy_pct']}% ({hits}/{len(trials)}) | raw={sample_raw!r}", flush=True)

    with urllib.request.urlopen(f"{HOLO_URL}/health", timeout=3) as r:
        final_health = json.loads(r.read().decode())

    report = {"model": final_health["model"], "health": final_health, "scaling": results}
    with open(OUT_PATH, "w") as f:
        json.dump(report, f, indent=2)

    # Push 720p median to dashboard local-ai + finding
    r720 = next(x for x in results if x["resolution"] == "720p")
    r512 = next(x for x in results if x["resolution"] == "512px")
    r1080 = next(x for x in results if x["resolution"] == "1080p")
    post_json(f"{DASH_URL}/api/pipeline/local-ai", {
        "measuredMs": r720["total_p50_ms"],
        "note": f"Holo-3.1-0.8B MLX 8-bit on M6: 512px={r512['total_p50_ms']}ms, 720p={r720['total_p50_ms']}ms ({r720['accuracy_pct']}%), 1080p={r1080['total_p50_ms']}ms | peak {final_health['peak_memory_gb']} GB"
    })
    post_json(f"{DASH_URL}/api/finding", {
        "agent": "orchestrator",
        "confidence": "measured",
        "category": "models",
        "title": f"Measured Holo-3.1-0.8B MLX 8-bit on Apple M6: {r720['total_p50_ms']} ms @ 720p",
        "detail": (
            f"Real Apple M6 (mlx 0.32.5, mlx-vlm 0.8.4) scaling: "
            f"512px TTFT {r512['ttft_p50_ms']}ms / Total {r512['total_p50_ms']}ms ({r512['accuracy_pct']}% acc); "
            f"720p TTFT {r720['ttft_p50_ms']}ms / Total {r720['total_p50_ms']}ms ({r720['accuracy_pct']}% acc); "
            f"1080p TTFT {r1080['ttft_p50_ms']}ms / Total {r1080['total_p50_ms']}ms ({r1080['accuracy_pct']}% acc). "
            f"Active GPU mem: {final_health['active_memory_gb']} GB, Peak: {final_health['peak_memory_gb']} GB."
        )
    })
    print("[bench_holo] Done & pushed to dashboard.", flush=True)


if __name__ == "__main__":
    main()
