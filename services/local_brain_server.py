#!/usr/bin/env python3
"""
Slipstream — Warm Local Vision-Language Brain Server (MLX-VLM OpenAI-compatible API).
Binds strictly to http://127.0.0.1:4791 (loopback only, zero external network listeners).
"""
import argparse
import base64
import io
import json
import os
import re
import stat
import sys
import threading
import time
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, List, Optional, Tuple

import mlx.core as mx
from PIL import Image, ImageOps
from mlx_vlm import generate, load, stream_generate
from mlx_vlm.prompt_utils import apply_chat_template
from mlx_vlm.utils import load_config

LOOPBACK_HOST = "127.0.0.1"
DEFAULT_PORT = 4791
DEFAULT_MODEL = "mlx-community/Qwen3.5-9B-4bit"
MAX_IMAGE_SIDE = 1024
DEFAULT_MAX_TOKENS = 512
BACKEND_NAME = "mlx-vlm"

MODEL_ID = os.environ.get("SLIPSTREAM_LOCAL_MODEL", DEFAULT_MODEL)
PORT = int(os.environ.get("SLIPSTREAM_LOCAL_BRAIN_PORT", str(DEFAULT_PORT)))

GEN_LOCK = threading.Lock()
LOAD_LOCK = threading.Lock()
MODEL = None
PROCESSOR = None
CONFIG = None
LOAD_MS = 0.0
READY = False
LOADING = False
LOAD_ERROR: Optional[str] = None

_THINK_BLOCK_RE = re.compile(r"<think>(.*?)</think>", re.DOTALL)


def _active_memory_gb() -> Optional[float]:
    try:
        return round(mx.get_active_memory() / (1024 ** 3), 2)
    except Exception:
        return None


def _peak_memory_gb() -> Optional[float]:
    try:
        return round(mx.get_peak_memory() / (1024 ** 3), 2)
    except Exception:
        return None


def _clear_mlx_cache() -> None:
    try:
        mx.clear_cache()
    except Exception:
        try:
            mx.metal.clear_cache()
        except Exception:
            pass


def _decode_data_url_image(url: str, max_side: int = MAX_IMAGE_SIDE) -> Image.Image:
    """Decode a base64 data:image/... URL into an RGB PIL image, downscaled to max_side."""
    if not isinstance(url, str) or not url.startswith("data:image/"):
        raise ValueError("Only base64 data:image/... URLs are supported.")
    if "," not in url:
        raise ValueError("Malformed data:image URL (missing comma separator).")
    header, payload = url.split(",", 1)
    if ";base64" not in header.lower():
        raise ValueError("Only base64-encoded data:image URLs are supported.")
    raw_bytes = base64.b64decode(payload)
    img = Image.open(io.BytesIO(raw_bytes))
    img = ImageOps.exif_transpose(img)
    if img.mode != "RGB":
        img = img.convert("RGB")
    longest = max(img.width, img.height)
    if max_side and longest > max_side:
        scale = max_side / float(longest)
        new_w = max(1, int(round(img.width * scale)))
        new_h = max(1, int(round(img.height * scale)))
        img = img.resize((new_w, new_h), Image.Resampling.LANCZOS)
    return img


def extract_messages_and_images(
    raw_messages: Any, max_image_side: int = MAX_IMAGE_SIDE
) -> Tuple[List[Dict[str, Any]], List[Image.Image]]:
    """Normalize OpenAI chat messages and decode embedded data:image base64 images."""
    if not isinstance(raw_messages, list) or not raw_messages:
        raise ValueError("Request 'messages' must be a non-empty array.")

    normalized: List[Dict[str, Any]] = []
    images: List[Image.Image] = []

    for entry in raw_messages:
        if not isinstance(entry, dict):
            continue
        role = str(entry.get("role") or "user").strip().lower()
        if role == "developer":
            role = "system"
        content = entry.get("content", "")

        if isinstance(content, str):
            normalized.append({"role": role, "content": content})
            continue

        if isinstance(content, list):
            parts: List[Dict[str, Any]] = []
            text_parts: List[str] = []
            msg_image_count = 0

            for item in content:
                if isinstance(item, str):
                    if item:
                        parts.append({"type": "text", "text": item})
                        text_parts.append(item)
                    continue
                if not isinstance(item, dict):
                    continue

                item_type = str(item.get("type") or "").strip().lower()
                if item_type in ("text", "input_text"):
                    txt = item.get("text")
                    if txt is None:
                        txt = item.get("content", "")
                    txt_str = str(txt)
                    parts.append({"type": "text", "text": txt_str})
                    text_parts.append(txt_str)
                elif item_type in ("image_url", "image", "input_image"):
                    img_field = item.get("image_url")
                    if isinstance(img_field, dict):
                        url = img_field.get("url", "")
                    elif isinstance(img_field, str):
                        url = img_field
                    else:
                        url = item.get("url") or item.get("image") or ""
                    if role not in ("system", "assistant"):
                        pil_img = _decode_data_url_image(url, max_side=max_image_side)
                        images.append(pil_img)
                        parts.append({"type": "image"})
                        msg_image_count += 1
                else:
                    txt = item.get("text") or item.get("content")
                    if isinstance(txt, str) and txt:
                        parts.append({"type": "text", "text": txt})
                        text_parts.append(txt)

            if msg_image_count > 0:
                normalized.append({"role": role, "content": parts})
            else:
                normalized.append({"role": role, "content": "\n".join(text_parts)})
            continue

        if content is None:
            normalized.append({"role": role, "content": ""})
        else:
            normalized.append({"role": role, "content": str(content)})

    if not normalized:
        raise ValueError("Request 'messages' contained no valid messages.")
    return normalized, images


def parse_enable_thinking(body: Dict[str, Any]) -> bool:
    """Resolve enable_thinking from OpenAI/Anthropic-style payload fields (default False)."""
    extra = body.get("extra_body") if isinstance(body.get("extra_body"), dict) else {}
    tmpl_kw = body.get("chat_template_kwargs") if isinstance(body.get("chat_template_kwargs"), dict) else {}
    extra_tmpl_kw = extra.get("chat_template_kwargs") if isinstance(extra.get("chat_template_kwargs"), dict) else {}

    for container in (body, extra, tmpl_kw, extra_tmpl_kw):
        val = container.get("enable_thinking")
        if isinstance(val, bool):
            return val

    for container in (body, extra):
        thinking = container.get("thinking")
        if isinstance(thinking, bool):
            return thinking
        if isinstance(thinking, dict):
            t_type = str(thinking.get("type") or "").strip().lower()
            if t_type == "enabled":
                return True
            if t_type == "disabled":
                return False
            if isinstance(thinking.get("enabled"), bool):
                return thinking["enabled"]

    return False


def split_thinking(text: str) -> Tuple[str, Optional[str]]:
    """Strip inline <think>...</think> blocks from content and return (content, reasoning)."""
    if not text:
        return "", None

    reasoning_parts: List[str] = []
    remaining = text

    # Handle case where chat template opened <think> in prompt so output only has </think>.
    if "</think>" in remaining and "<think>" not in remaining:
        before, after = remaining.split("</think>", 1)
        if before.strip():
            reasoning_parts.append(before.strip())
        remaining = after

    def _collect(match: re.Match) -> str:
        inner = match.group(1).strip()
        if inner:
            reasoning_parts.append(inner)
        return ""

    remaining = _THINK_BLOCK_RE.sub(_collect, remaining)

    # Handle unclosed <think> (e.g. hit max_tokens mid-thought).
    if "<think>" in remaining:
        before, unclosed = remaining.split("<think>", 1)
        if unclosed.strip():
            reasoning_parts.append(unclosed.strip())
        remaining = before

    # Strip any stray closing tag left behind.
    remaining = remaining.replace("</think>", "")

    # Strip leading newlines created when a leading <think>...</think>\n block was removed.
    if reasoning_parts:
        remaining = remaining.lstrip("\r\n")

    reasoning = "\n\n".join(reasoning_parts) if reasoning_parts else None
    return remaining, reasoning


def _longest_tag_prefix(buf: str, tag: str) -> int:
    """Return length of longest suffix of buf that is a strict prefix of tag."""
    max_len = min(len(buf), len(tag) - 1)
    for length in range(max_len, 0, -1):
        if buf.endswith(tag[:length]):
            return length
    return 0


class ThinkStreamFilter:
    """Streaming splitter that routes <think>...</think> into reasoning_content without leaking."""

    OPEN_TAG = "<think>"
    CLOSE_TAG = "</think>"

    def __init__(self) -> None:
        self.in_think = False
        self.buf = ""
        self._strip_leading_newlines = False

    def feed(self, chunk: str) -> List[Tuple[str, str]]:
        if not chunk:
            return []
        self.buf += chunk
        events: List[Tuple[str, str]] = []

        while self.buf:
            if not self.in_think:
                idx = self.buf.find(self.OPEN_TAG)
                if idx != -1:
                    before = self.buf[:idx]
                    if before:
                        events.append(("content", self._clean_content(before)))
                    self.buf = self.buf[idx + len(self.OPEN_TAG):]
                    self.in_think = True
                    continue
                # Check for stray closing tag (if prompt opened <think>).
                close_idx = self.buf.find(self.CLOSE_TAG)
                if close_idx != -1:
                    before = self.buf[:close_idx]
                    if before:
                        events.append(("reasoning_content", before))
                    self.buf = self.buf[close_idx + len(self.CLOSE_TAG):]
                    self._strip_leading_newlines = True
                    continue
                hold = max(
                    _longest_tag_prefix(self.buf, self.OPEN_TAG),
                    _longest_tag_prefix(self.buf, self.CLOSE_TAG),
                )
                emit_len = len(self.buf) - hold
                if emit_len > 0:
                    out = self._clean_content(self.buf[:emit_len])
                    if out:
                        events.append(("content", out))
                    self.buf = self.buf[emit_len:]
                break
            else:
                idx = self.buf.find(self.CLOSE_TAG)
                if idx != -1:
                    before = self.buf[:idx]
                    if before:
                        events.append(("reasoning_content", before))
                    self.buf = self.buf[idx + len(self.CLOSE_TAG):]
                    self.in_think = False
                    self._strip_leading_newlines = True
                    continue
                hold = _longest_tag_prefix(self.buf, self.CLOSE_TAG)
                emit_len = len(self.buf) - hold
                if emit_len > 0:
                    events.append(("reasoning_content", self.buf[:emit_len]))
                    self.buf = self.buf[emit_len:]
                break

        return [(k, v) for k, v in events if v]

    def flush(self) -> List[Tuple[str, str]]:
        if not self.buf:
            return []
        rest = self.buf
        self.buf = ""
        if self.in_think:
            return [("reasoning_content", rest)] if rest else []
        cleaned = self._clean_content(rest)
        return [("content", cleaned)] if cleaned else []

    def _clean_content(self, text: str) -> str:
        if self._strip_leading_newlines:
            stripped = text.lstrip("\r\n")
            if stripped:
                self._strip_leading_newlines = False
            return stripped
        return text


def format_chat_prompt(
    messages: List[Dict[str, Any]], num_images: int, enable_thinking: bool
) -> str:
    """Apply the model's chat template, falling back cleanly if enable_thinking is unsupported."""
    try:
        return apply_chat_template(
            PROCESSOR,
            CONFIG,
            messages,
            add_generation_prompt=True,
            num_images=num_images,
            enable_thinking=enable_thinking,
        )
    except TypeError:
        return apply_chat_template(
            PROCESSOR,
            CONFIG,
            messages,
            add_generation_prompt=True,
            num_images=num_images,
        )


def _normalize_stop_sequences(raw_stop: Any) -> List[str]:
    if isinstance(raw_stop, str) and raw_stop:
        return [raw_stop]
    if isinstance(raw_stop, list):
        return [s for s in raw_stop if isinstance(s, str) and s]
    return []


def _reset_stopping_criteria() -> None:
    try:
        tokenizer = PROCESSOR.tokenizer if hasattr(PROCESSOR, "tokenizer") else PROCESSOR
        eos_id = getattr(getattr(MODEL, "config", None), "eos_token_id", None)
        if hasattr(tokenizer, "stopping_criteria") and hasattr(tokenizer.stopping_criteria, "reset"):
            tokenizer.stopping_criteria.reset(eos_id)
    except Exception:
        pass


def load_model_once() -> None:
    """Load MLX-VLM weights and processor once under LOAD_LOCK."""
    global MODEL, PROCESSOR, CONFIG, LOAD_MS, READY, LOADING, LOAD_ERROR

    if READY:
        return

    with LOAD_LOCK:
        if READY:
            return
        LOADING = True
        LOAD_ERROR = None
        t0 = time.perf_counter()
        try:
            print(
                f"[local-brain] Loading {MODEL_ID} on {mx.default_device()}...",
                flush=True,
            )
            model, processor = load(MODEL_ID)
            config = load_config(MODEL_ID)
            MODEL = model
            PROCESSOR = processor
            CONFIG = config
            LOAD_MS = (time.perf_counter() - t0) * 1000.0
            _clear_mlx_cache()
            READY = True
            print(
                f"[local-brain] Ready! model={MODEL_ID} load_ms={LOAD_MS:.0f} "
                f"active_mem={_active_memory_gb()}GB peak_mem={_peak_memory_gb()}GB",
                flush=True,
            )
        except Exception as exc:
            LOAD_ERROR = str(exc)
            READY = False
            print(f"[local-brain] Failed to load {MODEL_ID}: {exc}", file=sys.stderr, flush=True)
            raise
        finally:
            LOADING = False


def start_background_preload() -> None:
    def _worker() -> None:
        try:
            load_model_once()
        except Exception:
            pass

    threading.Thread(target=_worker, name="local-brain-preload", daemon=True).start()


class LocalBrainHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args: Any) -> None:
        pass

    def _send_json(self, code: int, obj: Dict[str, Any]) -> None:
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _send_error_json(self, code: int, message: str, err_type: str = "invalid_request_error") -> None:
        self._send_json(code, {"error": {"message": message, "type": err_type}})

    def _write_sse(self, payload: Optional[Dict[str, Any]]) -> None:
        if payload is None:
            raw = b"data: [DONE]\n\n"
        else:
            raw = f"data: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8")
        self.wfile.write(raw)
        self.wfile.flush()

    def do_GET(self) -> None:
        path = urllib.parse.urlsplit(self.path).path
        if path == "/health":
            payload: Dict[str, Any] = {
                "ok": LOAD_ERROR is None,
                "ready": READY,
                "loading": LOADING,
                "model": MODEL_ID,
                "backend": BACKEND_NAME,
                "load_ms": round(LOAD_MS, 1),
                "active_memory_gb": _active_memory_gb(),
                "peak_memory_gb": _peak_memory_gb(),
            }
            if LOAD_ERROR is not None:
                payload["error"] = LOAD_ERROR
            self._send_json(200, payload)
        elif path in ("/v1/models", "/models"):
            self._send_json(
                200,
                {
                    "object": "list",
                    "data": [
                        {
                            "id": MODEL_ID,
                            "object": "model",
                            "owned_by": "local",
                        }
                    ],
                },
            )
        else:
            self._send_error_json(404, "Not found", err_type="not_found_error")

    def do_POST(self) -> None:
        path = urllib.parse.urlsplit(self.path).path
        if path not in ("/v1/chat/completions", "/chat/completions"):
            self._send_error_json(404, "Not found", err_type="not_found_error")
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
            raw_body = self.rfile.read(length) if length > 0 else b"{}"
            body = json.loads(raw_body.decode("utf-8"))
            if not isinstance(body, dict):
                raise ValueError("Request body must be a JSON object.")
        except Exception as exc:
            self._send_error_json(400, f"Invalid JSON payload: {exc}")
            return

        if not READY:
            try:
                load_model_once()
            except Exception as exc:
                self._send_error_json(503, f"Model not ready: {exc}", err_type="service_unavailable")
                return

        try:
            messages, images = extract_messages_and_images(body.get("messages"))
            max_tokens_raw = body.get("max_tokens", body.get("max_completion_tokens", DEFAULT_MAX_TOKENS))
            max_tokens = max(1, int(max_tokens_raw if max_tokens_raw is not None else DEFAULT_MAX_TOKENS))
            temperature_raw = body.get("temperature")
            temperature = float(temperature_raw) if temperature_raw is not None else 0.0
            top_p_raw = body.get("top_p")
            top_p = float(top_p_raw) if top_p_raw is not None else None
            stream = bool(body.get("stream", False))
            enable_thinking = parse_enable_thinking(body)
            stop_sequences = _normalize_stop_sequences(body.get("stop"))
            prompt = format_chat_prompt(messages, num_images=len(images), enable_thinking=enable_thinking)
        except Exception as exc:
            self._send_error_json(400, str(exc))
            return

        gen_kwargs: Dict[str, Any] = {
            "max_tokens": max_tokens,
            "temperature": temperature,
            "enable_thinking": enable_thinking,
        }
        if top_p is not None:
            gen_kwargs["top_p"] = top_p

        completion_id = f"chatcmpl-{uuid.uuid4().hex[:24]}"
        created = int(time.time())
        image_arg: Any = images if images else None

        if stream:
            self._handle_stream_completion(
                completion_id=completion_id,
                created=created,
                prompt=prompt,
                image_arg=image_arg,
                gen_kwargs=gen_kwargs,
                stop_sequences=stop_sequences,
            )
        else:
            self._handle_blocking_completion(
                completion_id=completion_id,
                created=created,
                prompt=prompt,
                image_arg=image_arg,
                gen_kwargs=gen_kwargs,
                stop_sequences=stop_sequences,
            )

    def _handle_blocking_completion(
        self,
        completion_id: str,
        created: int,
        prompt: str,
        image_arg: Any,
        gen_kwargs: Dict[str, Any],
        stop_sequences: List[str],
    ) -> None:
        try:
            with GEN_LOCK:
                try:
                    _reset_stopping_criteria()
                    if stop_sequences:
                        raw_chunks: List[str] = []
                        prompt_tokens = 0
                        completion_tokens = 0
                        finish_reason = "stop"
                        for resp in stream_generate(
                            MODEL, PROCESSOR, prompt, image=image_arg, **gen_kwargs
                        ):
                            if resp.text:
                                raw_chunks.append(resp.text)
                            prompt_tokens = resp.prompt_tokens
                            completion_tokens = resp.generation_tokens
                            if resp.finish_reason:
                                finish_reason = resp.finish_reason
                            joined = "".join(raw_chunks)
                            hit_stop = False
                            for stop_seq in stop_sequences:
                                idx = joined.find(stop_seq)
                                if idx != -1:
                                    raw_chunks = [joined[:idx]]
                                    finish_reason = "stop"
                                    hit_stop = True
                                    break
                            if hit_stop:
                                break
                        raw_text = "".join(raw_chunks)
                    else:
                        result = generate(
                            MODEL, PROCESSOR, prompt, image=image_arg, verbose=False, **gen_kwargs
                        )
                        raw_text = result.text or ""
                        prompt_tokens = int(result.prompt_tokens or 0)
                        completion_tokens = int(result.generation_tokens or 0)
                        finish_reason = result.finish_reason or "stop"
                finally:
                    _clear_mlx_cache()

            content, reasoning = split_thinking(raw_text)
            message: Dict[str, Any] = {"role": "assistant", "content": content}
            if reasoning:
                message["reasoning_content"] = reasoning

            self._send_json(
                200,
                {
                    "id": completion_id,
                    "object": "chat.completion",
                    "created": created,
                    "model": MODEL_ID,
                    "choices": [
                        {
                            "index": 0,
                            "message": message,
                            "finish_reason": finish_reason,
                        }
                    ],
                    "usage": {
                        "prompt_tokens": prompt_tokens,
                        "completion_tokens": completion_tokens,
                        "total_tokens": prompt_tokens + completion_tokens,
                    },
                },
            )
        except Exception as exc:
            self._send_error_json(500, str(exc), err_type="server_error")

    def _handle_stream_completion(
        self,
        completion_id: str,
        created: int,
        prompt: str,
        image_arg: Any,
        gen_kwargs: Dict[str, Any],
        stop_sequences: List[str],
    ) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

        think_filter = ThinkStreamFilter()
        finish_reason = "stop"
        sent_role = False
        accumulated_content = ""

        def _emit_delta(delta: Dict[str, Any], reason: Optional[str] = None) -> None:
            nonlocal sent_role
            if not sent_role and reason is None:
                delta = {"role": "assistant", **delta}
                sent_role = True
            self._write_sse(
                {
                    "id": completion_id,
                    "object": "chat.completion.chunk",
                    "created": created,
                    "model": MODEL_ID,
                    "choices": [
                        {
                            "index": 0,
                            "delta": delta,
                            "finish_reason": reason,
                        }
                    ],
                }
            )

        try:
            with GEN_LOCK:
                try:
                    _reset_stopping_criteria()
                    for resp in stream_generate(
                        MODEL, PROCESSOR, prompt, image=image_arg, **gen_kwargs
                    ):
                        if resp.finish_reason:
                            finish_reason = resp.finish_reason
                        if not resp.text:
                            continue
                        stopped = False
                        for kind, piece in think_filter.feed(resp.text):
                            if kind == "content" and stop_sequences:
                                candidate = accumulated_content + piece
                                hit_idx = None
                                for stop_seq in stop_sequences:
                                    idx = candidate.find(stop_seq)
                                    if idx != -1 and (hit_idx is None or idx < hit_idx):
                                        hit_idx = idx
                                if hit_idx is not None:
                                    emit_piece = candidate[len(accumulated_content):hit_idx]
                                    if emit_piece:
                                        _emit_delta({"content": emit_piece})
                                    finish_reason = "stop"
                                    stopped = True
                                    break
                                accumulated_content = candidate
                            _emit_delta({kind: piece})
                        if stopped:
                            break

                    for kind, piece in think_filter.flush():
                        _emit_delta({kind: piece})
                finally:
                    _clear_mlx_cache()

            _emit_delta({}, reason=finish_reason)
            self._write_sse(None)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:
            try:
                self._write_sse({"error": {"message": str(exc), "type": "server_error"}})
                self._write_sse(None)
            except Exception:
                pass


def _start_parent_watchdog(parent_pid: Optional[int]) -> None:
    """Exit immediately if the parent process dies, crashes, or closes stdin."""
    is_pipe = False
    try:
        if not sys.stdin.isatty():
            mode = os.fstat(sys.stdin.fileno()).st_mode
            is_pipe = stat.S_ISFIFO(mode)
    except Exception:
        is_pipe = False

    if is_pipe:
        def _watch_stdin() -> None:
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
        def _watch_ppid() -> None:
            while True:
                time.sleep(1.0)
                if os.getppid() == 1:
                    os._exit(0)
                if parent_pid is not None and os.getppid() != parent_pid:
                    try:
                        os.kill(parent_pid, 0)
                    except ProcessLookupError:
                        os._exit(0)
                    except PermissionError:
                        pass

        threading.Thread(target=_watch_ppid, name="parent-ppid-watchdog", daemon=True).start()


def main() -> None:
    global MODEL_ID, PORT

    parser = argparse.ArgumentParser(description="Slipstream Local Brain MLX-VLM Server (loopback only)")
    parser.add_argument("--port", type=int, default=PORT, help="Loopback TCP port (default: 4791)")
    parser.add_argument("--model", type=str, default=MODEL_ID, help="MLX-VLM model ID or local path")
    parser.add_argument(
        "--preload",
        action="store_true",
        default=True,
        help="Start loading the model in a background warmup thread on startup (default: enabled)",
    )
    parser.add_argument(
        "--lazy",
        action="store_true",
        default=False,
        help="Defer model loading until the first /v1/chat/completions request",
    )
    parser.add_argument("--parent-pid", type=int, default=None, help="Parent PID for orphan watchdog")
    args, _ = parser.parse_known_args()

    PORT = int(args.port)
    MODEL_ID = str(args.model)

    _start_parent_watchdog(args.parent_pid)

    # Bind strictly to 127.0.0.1 before model loading so /health responds immediately.
    server = LocalBrainHTTPServer((LOOPBACK_HOST, PORT), Handler)
    print(
        f"[local-brain] Listening at http://{LOOPBACK_HOST}:{PORT} (model={MODEL_ID}, backend={BACKEND_NAME})",
        flush=True,
    )

    if args.preload and not args.lazy:
        start_background_preload()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
