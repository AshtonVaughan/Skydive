#!/usr/bin/env python3
"""
Project Mach — Warm Local Neural Grounding Server (Holo-3.1-0.8B MLX 8-bit).
Listens on http://127.0.0.1:4790 for ultra-low-latency GUI coordinate grounding on Apple M6.
"""
import argparse
import base64
import io
import json
import os
import re
import stat
import sys
import time
import threading
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import mlx.core as mx
from PIL import Image
from mlx_vlm import load, stream_generate
from mlx_vlm.prompt_utils import apply_chat_template
from mlx_vlm.utils import load_config

MODEL_ID = os.environ.get("HOLO_MODEL", "mlx-community/Holo-3.1-0.8B-8bit")
HOST = os.environ.get("HOLO_HOST", "127.0.0.1")
PORT = int(os.environ.get("HOLO_PORT", "4790"))
DASHBOARD_URL = os.environ.get("DASHBOARD_URL", "http://127.0.0.1:4789")

LOCK = threading.Lock()
MODEL = None
PROCESSOR = None
CONFIG = None
LOAD_MS = 0.0
READY = False


def parse_coordinates(text: str, width: int, height: int):
    """Parse Holo / Qwen-VL / generic coordinate output formats into integer pixels."""
    s = text.strip()
    # 1. JSON like {"x": 512, "y": 320} or {"point": [x, y]} or {"coordinate": [x, y]}
    try:
        m_json = re.search(r"\{.*\}", s, re.S)
        if m_json:
            obj = json.loads(m_json.group(0))
            if "x" in obj and "y" in obj:
                return _normalize_pair(float(obj["x"]), float(obj["y"]), width, height)
            for k in ("point", "coordinate", "coordinates", "click", "bbox"):
                if k in obj and isinstance(obj[k], list) and len(obj[k]) >= 2:
                    vals = [float(v) for v in obj[k]]
                    if len(vals) == 4:
                        return _normalize_pair((vals[0] + vals[2]) / 2.0, (vals[1] + vals[3]) / 2.0, width, height)
                    return _normalize_pair(vals[0], vals[1], width, height)
    except Exception:
        pass

    # 2. Tuple / Click(x, y) / (x, y) / [x, y] / C x y
    for pat in [
        r"(?:click|point|tap|box)\s*\(\s*([0-9.]+)\s*,\s*([0-9.]+)",
        r"\(\s*([0-9.]+)\s*,\s*([0-9.]+)\s*\)",
        r"\[\s*([0-9.]+)\s*,\s*([0-9.]+)(?:\s*,\s*([0-9.]+)\s*,\s*([0-9.]+))?\s*\]",
        r"\bC\s+([0-9.]+)\s+([0-9.]+)\b",
        r"([0-9.]+)\s*,\s*([0-9.]+)",
    ]:
        m = re.search(pat, s, re.I)
        if m:
            groups = [g for g in m.groups() if g is not None]
            vals = [float(v) for v in groups]
            if len(vals) == 4:
                return _normalize_pair((vals[0] + vals[2]) / 2.0, (vals[1] + vals[3]) / 2.0, width, height)
            return _normalize_pair(vals[0], vals[1], width, height)
    return None, None, None, None, None


def _normalize_pair(x: float, y: float, width: int, height: int):
    """Normalize Holo / Qwen3-VL coordinates into integer pixels and explicit coord space.

    Holo-3.1 outputs integer coordinates in [0, 1000] per HOLO_SCHEMA. Never
    misinterpret integer (1, 1) (or (0, 1), (1, 0)) as [0, 1] float coordinates;
    only treat a pair as [0, 1] floats if at least one component is strictly
    fractional (0 < v < 1) while both lie in [0, 1].
    """
    is_unit_float = (
        0.0 <= x <= 1.0
        and 0.0 <= y <= 1.0
        and ((0.0 < x < 1.0) or (0.0 < y < 1.0))
    )
    if is_unit_float:
        nx, ny = x, y
        source_space = "norm_1000"
    elif 0.0 <= x <= 1000.0 and 0.0 <= y <= 1000.0:
        nx, ny = x / 1000.0, y / 1000.0
        source_space = "norm_1000"
    else:
        nx, ny = x / max(1, width), y / max(1, height)
        source_space = "px"
    px = max(0, min(width - 1, int(round(nx * width))))
    py = max(0, min(height - 1, int(round(ny * height))))
    return px, py, round(nx, 4), round(ny, 4), source_space


HOLO_SCHEMA = json.dumps({
    "properties": {
        "x": {"description": "X coordinate as integer in [0, 1000]", "maximum": 1000, "minimum": 0, "type": "integer"},
        "y": {"description": "Y coordinate as integer in [0, 1000]", "maximum": 1000, "minimum": 0, "type": "integer"},
    },
    "required": ["x", "y"],
    "title": "Click",
    "type": "object",
}, separators=(",", ":"))


def _run_holo_once(img: Image.Image, instruction: str, orig_w: int, orig_h: int, max_side: int):
    t0 = time.perf_counter()
    work_img = img
    if max_side and max(work_img.size) > max_side:
        scale = max_side / float(max(work_img.size))
        new_w = max(28, int(round(work_img.width * scale / 28.0)) * 28)
        new_h = max(28, int(round(work_img.height * scale / 28.0)) * 28)
        work_img = work_img.resize((new_w, new_h), Image.Resampling.LANCZOS)
    pre_ms = (time.perf_counter() - t0) * 1000.0

    # H Company's official Holo-3.1 grounding prompt format ([0, 1000] JSON)
    user_prompt = (
        "Localize an element on the GUI image according to the provided target and output a click position.\n"
        f"* You must output a valid JSON following the format: {HOLO_SCHEMA}\n"
        f"Your target is:\n{instruction}"
    )
    formatted = apply_chat_template(PROCESSOR, CONFIG, user_prompt, num_images=1)

    t_gen = time.perf_counter()
    ttft_ms = None
    tokens = []
    with LOCK:
        for resp in stream_generate(
            MODEL,
            PROCESSOR,
            formatted,
            image=work_img,
            max_tokens=32,
            temperature=0.0,
        ):
            if ttft_ms is None:
                ttft_ms = (time.perf_counter() - t_gen) * 1000.0
            tokens.append(resp.text)
            joined = "".join(tokens)
            if ")" in joined or "}" in joined:
                break

    total_ms = (time.perf_counter() - t0) * 1000.0
    raw = "".join(tokens).strip()
    x, y, nx, ny, raw_coord_space = parse_coordinates(raw, orig_w, orig_h)
    norm_1000_x = None if nx is None else max(0, min(1000, int(round(nx * 1000.0))))
    norm_1000_y = None if ny is None else max(0, min(1000, int(round(ny * 1000.0))))
    return {
        "ok": x is not None,
        "coord_space": "px",
        "raw_coord_space": raw_coord_space or "norm_1000",
        "x": x,
        "y": y,
        "norm_x": nx,
        "norm_y": ny,
        "norm_1000_x": norm_1000_x,
        "norm_1000_y": norm_1000_y,
        "preprocess_ms": round(pre_ms, 2),
        "ttft_ms": round(ttft_ms or total_ms, 2),
        "total_ms": round(total_ms, 2),
        "infer_size": [work_img.width, work_img.height],
        "raw": raw,
        "model": MODEL_ID,
    }


def ground_image(
    img: Image.Image,
    instruction: str,
    orig_w: int,
    orig_h: int,
    max_side: int = 1280,
    mode: str = "single",
    crop_size: int = 384,
):
    if mode != "foveated":
        effective_max_side = max_side if max_side else 1280
        res = _run_holo_once(img, instruction, orig_w, orig_h, max_side=effective_max_side)
        res["mode"] = "single"
        return res

    # 2-stage Foveated Grounding:
    # Stage 1: Fast coarse pass at 768px to locate approximate region (~140-170ms)
    # Stage 2: Native unscaled crop (crop_size x crop_size) around coarse point (~90-115ms)
    t_all = time.perf_counter()
    coarse = _run_holo_once(img, instruction, img.width, img.height, max_side=768)
    if not coarse["ok"]:
        coarse["mode"] = "foveated-fallback"
        return coarse

    cx, cy = coarse["x"], coarse["y"]
    cw = min(img.width, max(224, crop_size))
    ch = min(img.height, max(224, crop_size))
    # If coarse lands near top bar (toolbar band), give slightly wider horizontal context
    if cy < int(img.height * 0.14):
        cw = min(img.width, max(cw, 512))
        ch = min(img.height, 256)

    x0 = max(0, min(img.width - cw, cx - cw // 2))
    y0 = max(0, min(img.height - ch, cy - ch // 2))
    crop = img.crop((x0, y0, x0 + cw, y0 + ch))
    # Holo-3.1-0.8B ViT needs >=768px on the long edge to avoid coordinate mis-scaling
    if max(crop.size) < 768:
        scale_up = 768.0 / float(max(crop.size))
        up_w = max(28, int(round(crop.width * scale_up / 28.0)) * 28)
        up_h = max(28, int(round(crop.height * scale_up / 28.0)) * 28)
        crop = crop.resize((up_w, up_h), Image.Resampling.LANCZOS)

    fine = _run_holo_once(crop, instruction, cw, ch, max_side=max(crop.width, crop.height))
    total_ms = (time.perf_counter() - t_all) * 1000.0

    if fine["ok"]:
        abs_img_x = x0 + fine["x"]
        abs_img_y = y0 + fine["y"]
        out_x = max(0, min(orig_w - 1, int(round(abs_img_x * orig_w / max(1, img.width)))))
        out_y = max(0, min(orig_h - 1, int(round(abs_img_y * orig_h / max(1, img.height)))))
        out_nx = out_x / max(1, orig_w)
        out_ny = out_y / max(1, orig_h)
        return {
            "ok": True,
            "mode": "foveated",
            "coord_space": "px",
            "raw_coord_space": fine.get("raw_coord_space", "norm_1000"),
            "x": out_x,
            "y": out_y,
            "norm_x": round(out_nx, 4),
            "norm_y": round(out_ny, 4),
            "norm_1000_x": max(0, min(1000, int(round(out_nx * 1000.0)))),
            "norm_1000_y": max(0, min(1000, int(round(out_ny * 1000.0)))),
            "preprocess_ms": round(coarse["preprocess_ms"] + fine["preprocess_ms"], 2),
            "ttft_ms": coarse["ttft_ms"],
            "total_ms": round(total_ms, 2),
            "coarse_ms": coarse["total_ms"],
            "fine_ms": fine["total_ms"],
            "coarse_xy": [cx, cy],
            "crop_rect": [x0, y0, cw, ch],
            "infer_size": [coarse["infer_size"], fine["infer_size"]],
            "raw": fine["raw"],
            "model": MODEL_ID,
        }

    # Fall back to coarse result if fine pass failed to parse
    out_x = max(0, min(orig_w - 1, int(round(cx * orig_w / max(1, img.width)))))
    out_y = max(0, min(orig_h - 1, int(round(cy * orig_h / max(1, img.height)))))
    out_nx = out_x / max(1, orig_w)
    out_ny = out_y / max(1, orig_h)
    coarse.update({
        "mode": "foveated-coarse-fallback",
        "coord_space": "px",
        "x": out_x,
        "y": out_y,
        "norm_x": round(out_nx, 4),
        "norm_y": round(out_ny, 4),
        "norm_1000_x": max(0, min(1000, int(round(out_nx * 1000.0)))),
        "norm_1000_y": max(0, min(1000, int(round(out_ny * 1000.0)))),
        "total_ms": round(total_ms, 2),
    })
    return coarse


def warmup_and_load():
    global MODEL, PROCESSOR, CONFIG, LOAD_MS, READY
    t0 = time.perf_counter()
    print(f"[holo-server] Loading {MODEL_ID} on {mx.default_device()}...", flush=True)
    MODEL, PROCESSOR = load(MODEL_ID)
    CONFIG = load_config(MODEL_ID)
    LOAD_MS = (time.perf_counter() - t0) * 1000.0
    print(f"[holo-server] Loaded in {LOAD_MS:.0f} ms. Running 720p warmup...", flush=True)
    dummy = Image.new("RGB", (640, 360), (15, 23, 42))
    res = ground_image(dummy, "Click the center", 640, 360, max_side=640)
    READY = True
    mem_gb = mx.get_active_memory() / (1024 ** 3)
    peak_gb = mx.get_peak_memory() / (1024 ** 3)
    print(
        f"[holo-server] Ready! warmup={res['total_ms']}ms active_mem={mem_gb:.2f}GB peak_mem={peak_gb:.2f}GB raw={res['raw']!r}",
        flush=True,
    )


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send(self, code: int, obj: dict):
        data = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/health":
            self._send(200, {
                "ok": True,
                "ready": READY,
                "model": MODEL_ID,
                "load_ms": round(LOAD_MS, 1),
                "active_memory_gb": round(mx.get_active_memory() / (1024 ** 3), 2),
                "peak_memory_gb": round(mx.get_peak_memory() / (1024 ** 3), 2),
            })
        else:
            self._send(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        if self.path != "/ground":
            return self._send(404, {"ok": False, "error": "not found"})
        if not READY:
            return self._send(503, {"ok": False, "error": "model warming up"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length).decode("utf-8"))
            prompt = body.get("prompt", "")
            img_b64 = body.get("image_b64", "")
            raw_bytes = base64.b64decode(img_b64)
            img = Image.open(io.BytesIO(raw_bytes)).convert("RGB")
            orig_w = int(body.get("width") or img.width)
            orig_h = int(body.get("height") or img.height)
            max_side = int(body.get("max_side") or 1280)
            mode = str(body.get("mode") or "single")
            crop_size = int(body.get("crop_size") or 384)
            res = ground_image(img, prompt, orig_w, orig_h, max_side=max_side, mode=mode, crop_size=crop_size)
            self._send(200, res)
        except Exception as e:
            self._send(500, {"ok": False, "error": str(e)})


def _start_parent_watchdog(parent_pid):
    """Exit immediately if the parent process dies, crashes, or closes stdin."""
    is_pipe = False
    try:
        if not sys.stdin.isatty():
            mode = os.fstat(sys.stdin.fileno()).st_mode
            is_pipe = stat.S_ISFIFO(mode)
    except Exception:
        is_pipe = False

    if is_pipe:
        def _watch_stdin():
            try:
                while True:
                    chunk = sys.stdin.buffer.read(1)
                    if not chunk:
                        break
            except Exception:
                pass
            os._exit(0)

        threading.Thread(target=_watch_stdin, name="parent-stdin-watchdog", daemon=True).start()

    if parent_pid is not None or is_pipe:
        def _watch_ppid():
            while True:
                time.sleep(1.0)
                if os.getppid() == 1:
                    os._exit(0)
                if parent_pid is not None:
                    if os.getppid() != parent_pid:
                        try:
                            os.kill(parent_pid, 0)
                        except ProcessLookupError:
                            os._exit(0)
                        except PermissionError:
                            pass

        threading.Thread(target=_watch_ppid, name="parent-ppid-watchdog", daemon=True).start()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--parent-pid", type=int, default=None)
    args, _ = parser.parse_known_args()
    _start_parent_watchdog(args.parent_pid)
    warmup_and_load()
    srv = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"[holo-server] Listening at http://{HOST}:{PORT}", flush=True)
    srv.serve_forever()
