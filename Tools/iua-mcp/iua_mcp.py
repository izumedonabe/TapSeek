#!/usr/bin/env python3
"""
iua-mcp: Single-component MCP server + optional Siri HTTP callback endpoint.

Exposes iPhone screen/HID/App control tools to Claude Code, Codex, or DeepSeek Harness
via standard MCP stdio (JSON-RPC 2.0, protocol 2025-06-18), and optionally accepts
rewritten Siri/Qwen HTTP requests on the same process (no separate gateway required).
"""

import argparse
import base64
import hmac
import http.server
import io
import json
import os
import queue
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from typing import Any, Dict, List, Optional, Tuple

PROTOCOL_VERSION = "2025-06-18"
SERVER_INFO = {"name": "iua-mcp", "version": "0.1.0"}

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
DEFAULT_IDEVICE_TOOLS = os.path.join(
    REPO_ROOT, ".cache", "idevice-src", "target", "debug", "idevice-tools"
)
DEFAULT_COREDEVICE_MAC = os.path.join(
    REPO_ROOT, ".cache", "cd-mac-target", "release", "iua-cd-mac"
)
DEFAULT_PAIRING_FILE = os.path.join(REPO_ROOT, ".cache", "rp-pairing.plist")

# Tiny 1x1 valid PNG used only in `--backend mock` self-tests.
MOCK_PNG_BYTES = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
)


def norm_to_u16(val: float) -> int:
    """Convert normalized 0..1000 coordinate (or raw 0..65535 if > 1000) into 0..65535."""
    if val > 1000.0:
        return max(0, min(65535, int(round(val))))
    clamped = max(0.0, min(1000.0, float(val)))
    return max(0, min(65535, int(round((clamped / 1000.0) * 65535.0))))


def scroll_coords(direction: str, amount: str = "medium", x: float = 500.0, y: float = 500.0) -> Tuple[int, int, int, int]:
    """Convert semantic scroll direction (page scroll direction) into touchscreen drag u16 coords."""
    d = direction.strip().lower()
    span = {"small": 180.0, "medium": 360.0, "large": 580.0}.get(amount.strip().lower(), 360.0)
    cx = max(100.0, min(900.0, float(x)))
    cy = max(180.0, min(820.0, float(y)))
    half = span / 2.0
    if d == "down":  # scroll page down -> finger swipes up
        return norm_to_u16(cx), norm_to_u16(cy + half), norm_to_u16(cx), norm_to_u16(cy - half)
    if d == "up":  # scroll page up -> finger swipes down
        return norm_to_u16(cx), norm_to_u16(cy - half), norm_to_u16(cx), norm_to_u16(cy + half)
    if d == "right":  # scroll page right -> finger swipes left
        return norm_to_u16(cx + half), norm_to_u16(cy), norm_to_u16(cx - half), norm_to_u16(cy)
    if d == "left":  # scroll page left -> finger swipes right
        return norm_to_u16(cx - half), norm_to_u16(cy), norm_to_u16(cx + half), norm_to_u16(cy)
    raise ValueError(f"Unsupported scroll direction: {direction}")


def process_screenshot_image(
    png_bytes: bytes,
    orig_w: int,
    orig_h: int,
    region: Optional[List[float]] = None,
    max_dim: int = 1024,
    fmt: str = "jpeg",
    quality: int = 75,
) -> Tuple[bytes, str, int, int]:
    """Optional Claude-style region zoom crop + fast downscale + JPEG compression via Pillow."""
    want_fmt = fmt.strip().lower()
    if want_fmt not in ("jpeg", "jpg", "png"):
        want_fmt = "jpeg"
    need_transform = bool(region) or want_fmt in ("jpeg", "jpg") or (max_dim > 0 and max(orig_w, orig_h) > max_dim)
    if not need_transform:
        return png_bytes, "image/png", orig_w, orig_h
    try:
        from PIL import Image  # type: ignore

        img = Image.open(io.BytesIO(png_bytes))
        iw, ih = img.size
        if region and len(region) == 4:
            rx1 = max(0.0, min(1000.0, float(region[0])))
            ry1 = max(0.0, min(1000.0, float(region[1])))
            rx2 = max(0.0, min(1000.0, float(region[2])))
            ry2 = max(0.0, min(1000.0, float(region[3])))
            if rx2 > rx1 and ry2 > ry1:
                px1 = int(round(rx1 / 1000.0 * iw))
                py1 = int(round(ry1 / 1000.0 * ih))
                px2 = max(px1 + 1, int(round(rx2 / 1000.0 * iw)))
                py2 = max(py1 + 1, int(round(ry2 / 1000.0 * ih)))
                img = img.crop((px1, py1, min(iw, px2), min(ih, py2)))
        cw, ch = img.size
        if max_dim > 0 and max(cw, ch) > max_dim:
            scale = max_dim / float(max(cw, ch))
            nw = max(1, int(round(cw * scale)))
            nh = max(1, int(round(ch * scale)))
            img = img.resize((nw, nh), Image.Resampling.LANCZOS)
        out_w, out_h = img.size
        buf = io.BytesIO()
        if want_fmt in ("jpeg", "jpg"):
            if img.mode != "RGB":
                img = img.convert("RGB")
            img.save(buf, format="JPEG", quality=max(30, min(95, int(quality))), optimize=True)
            return buf.getvalue(), "image/jpeg", out_w, out_h
        img.save(buf, format="PNG", optimize=True)
        return buf.getvalue(), "image/png", out_w, out_h
    except Exception:
        return png_bytes, "image/png", orig_w, orig_h


def _ax_line_sig(line: str) -> str:
    """Strip leading '[idx] ' prefix so diff_only ignores pure index shifts."""
    return re.sub(r"^\[\d+\]\s*", "", line).strip()


def format_ax_tree_lines(
    raw_lines: List[str],
    prev_lines: List[str],
    filter_pattern: str = "",
    diff_only: bool = False,
) -> Tuple[str, Dict[str, int]]:
    """Apply Codex-style AX diffing and regex/substring filtering."""
    working = list(raw_lines)
    mode_counts: Dict[str, int] = {"total": len(raw_lines)}

    if diff_only and prev_lines:
        prev_sigs = {_ax_line_sig(l) for l in prev_lines}
        curr_sigs = {_ax_line_sig(l) for l in raw_lines}
        added = [f"+ {l}" for l in raw_lines if _ax_line_sig(l) not in prev_sigs]
        removed = [f"- {l}" for l in prev_lines if _ax_line_sig(l) not in curr_sigs]
        working = added + removed
        mode_counts["added"] = len(added)
        mode_counts["removed"] = len(removed)

    if filter_pattern.strip():
        pat = filter_pattern.strip()
        try:
            rx = re.compile(pat, re.IGNORECASE)
            working = [l for l in working if rx.search(l)]
        except re.error:
            pl = pat.lower()
            working = [l for l in working if pl in l.lower()]
        mode_counts["matched"] = len(working)

    if not working:
        if diff_only and prev_lines:
            return "(no UI changes since last iphone_ax_tree)", mode_counts
        if filter_pattern.strip():
            return f"(no elements matched filter {filter_pattern!r})", mode_counts
        return "(empty)", mode_counts
    return "\n".join(working), mode_counts


def _extract_text_from_content(content: Any) -> str:
    if isinstance(content, str):
        return content.strip()
    if isinstance(content, list):
        parts: List[str] = []
        for item in content:
            if isinstance(item, str) and item.strip():
                parts.append(item.strip())
            elif isinstance(item, dict):
                txt = item.get("text") or item.get("content") or item.get("value")
                if isinstance(txt, str) and txt.strip():
                    parts.append(txt.strip())
        return "\n".join(parts).strip()
    return ""


def extract_prompt_from_payload(data: Dict[str, Any]) -> str:
    """Extract user text from plain, OpenAI Chat, or Apple/Qwen Responses payloads."""
    for key in ("prompt", "query", "text"):
        v = data.get(key)
        if isinstance(v, str) and v.strip():
            return v.strip()

    inp = data.get("input")
    if isinstance(inp, str) and inp.strip():
        return inp.strip()
    if isinstance(inp, list):
        for item in reversed(inp):
            if isinstance(item, dict):
                role = str(item.get("role") or "").lower()
                if role in ("user", ""):
                    txt = _extract_text_from_content(item.get("content") or item.get("text"))
                    if txt:
                        return txt
            elif isinstance(item, str) and item.strip():
                return item.strip()

    msgs = data.get("messages")
    if isinstance(msgs, list):
        for m in reversed(msgs):
            if isinstance(m, dict) and str(m.get("role") or "").lower() == "user":
                txt = _extract_text_from_content(m.get("content"))
                if txt:
                    return txt
    return ""


class DeviceBackend:
    def screenshot(self) -> Tuple[bytes, int, int]:
        raise NotImplementedError

    def tap(self, x: int, y: int) -> str:
        raise NotImplementedError

    def tap_batch(self, points: List[Tuple[int, int]], hold_ms: int = 24, gap_ms: int = 40) -> str:
        for idx, (x, y) in enumerate(points):
            self.tap(x, y)
            if idx + 1 < len(points) and gap_ms > 0:
                time.sleep(gap_ms / 1000.0)
        return f"batch tapped {len(points)} points"

    def drag(self, x1: int, y1: int, x2: int, y2: int, steps: int = 12) -> str:
        raise NotImplementedError

    def type_text(self, text: str) -> str:
        raise NotImplementedError

    def press_key(self, key: str) -> str:
        raise NotImplementedError

    def launch_app(self, bundle_id: str) -> str:
        raise NotImplementedError

    def long_press(self, x: int, y: int, duration_ms: int = 650) -> str:
        return self.tap(x, y)

    def home(self) -> str:
        return self.drag(32768, 64800, 32768, 42000, steps=8)

    def paste_text(self, text: str) -> str:
        return self.type_text(text)

    def list_apps(self) -> List[Dict[str, Any]]:
        return []

    def ax_tree(self, max_elements: int = 60, show_visuals: bool = False) -> Dict[str, Any]:
        raise NotImplementedError

    def ax_focus(
        self, index: Optional[int] = None, query: Optional[str] = None, show_visuals: bool = True
    ) -> Dict[str, Any]:
        raise NotImplementedError

    def ax_activate(self, index: Optional[int] = None, query: Optional[str] = None) -> Dict[str, Any]:
        raise NotImplementedError

    def ax_visuals(self, enabled: bool) -> Dict[str, Any]:
        raise NotImplementedError

    def status(self) -> Dict[str, Any]:
        raise NotImplementedError


class MockDeviceBackend(DeviceBackend):
    def __init__(self) -> None:
        self.actions: List[str] = []

    def screenshot(self) -> Tuple[bytes, int, int]:
        self.actions.append("screenshot")
        return MOCK_PNG_BYTES, 1290, 2796

    def tap(self, x: int, y: int) -> str:
        self.actions.append(f"tap({x},{y})")
        return f"mock tapped ({x}, {y})"

    def drag(self, x1: int, y1: int, x2: int, y2: int, steps: int = 12) -> str:
        self.actions.append(f"drag({x1},{y1}->{x2},{y2},{steps})")
        return f"mock dragged ({x1},{y1}) -> ({x2},{y2})"

    def type_text(self, text: str) -> str:
        self.actions.append(f"type({text})")
        return f"mock typed {len(text)} chars"

    def press_key(self, key: str) -> str:
        self.actions.append(f"key({key})")
        return f"mock pressed {key}"

    def launch_app(self, bundle_id: str) -> str:
        self.actions.append(f"launch({bundle_id})")
        return f"mock launched {bundle_id}"

    def ax_tree(self, max_elements: int = 60, show_visuals: bool = False) -> Dict[str, Any]:
        self.actions.append(f"ax_tree({max_elements},{show_visuals})")
        elements = [
            {"index": 0, "role": "button", "label": "返回", "caption": "返回, 按钮", "identifier": "BackButton", "actions": ["Activate"]},
            {"index": 1, "role": "key", "label": "7", "caption": "7, 键盘键", "identifier": "Seven", "actions": ["Activate"]},
        ]
        return {
            "source": "mock_ax",
            "count": len(elements),
            "elapsed_ms": 12,
            "visuals_on": show_visuals,
            "text_tree": '[0] button "返回" id="BackButton" actions=[Activate]\n[1] key "7" id="Seven" actions=[Activate]',
            "elements": elements,
        }

    def ax_focus(
        self, index: Optional[int] = None, query: Optional[str] = None, show_visuals: bool = True
    ) -> Dict[str, Any]:
        self.actions.append(f"ax_focus({index},{query},{show_visuals})")
        return {
            "focused": {"index": index if index is not None else 0, "label": query or "返回", "role": "button"},
            "visuals_on": show_visuals,
        }

    def ax_activate(self, index: Optional[int] = None, query: Optional[str] = None) -> Dict[str, Any]:
        self.actions.append(f"ax_activate({index},{query})")
        return {"activated": {"index": index if index is not None else 0, "label": query or "返回"}, "visuals_on": True}

    def ax_visuals(self, enabled: bool) -> Dict[str, Any]:
        self.actions.append(f"ax_visuals({enabled})")
        return {"visuals_on": enabled}

    def status(self) -> Dict[str, Any]:
        return {"backend": "mock", "ready": True, "actions": len(self.actions)}


class IdeviceCliBackend(DeviceBackend):
    """Drives a paired iPhone via MIT-licensed `idevice-tools` (USB or Wi-Fi RemotePairing)."""

    def __init__(
        self,
        binary: str = DEFAULT_IDEVICE_TOOLS,
        pairing_file: str = DEFAULT_PAIRING_FILE,
        host_ip: Optional[str] = None,
        udid: Optional[str] = None,
    ) -> None:
        self.binary = binary
        self.pairing_file = pairing_file
        self.host_ip = host_ip
        self.udid = udid

    def _base_cmd(self) -> List[str]:
        if not os.path.exists(self.binary):
            raise RuntimeError(f"idevice-tools binary not found at {self.binary}")
        cmd = [self.binary]
        if self.host_ip:
            cmd += ["--host", self.host_ip]
            if os.path.exists(self.pairing_file):
                cmd += ["--pairing-file", self.pairing_file]
        elif self.udid:
            cmd += ["--udid", self.udid]
        return cmd

    def _run(self, subargs: List[str], timeout: float = 20.0) -> str:
        cmd = self._base_cmd() + subargs
        cp = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        if cp.returncode != 0:
            err = (cp.stderr or cp.stdout or "").strip()
            raise RuntimeError(f"idevice command failed ({cp.returncode}): {err[:300]}")
        return (cp.stdout or cp.stderr or "ok").strip()

    def screenshot(self) -> Tuple[bytes, int, int]:
        with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tf:
            out_path = tf.name
        try:
            self._run(["screenshot", out_path], timeout=20.0)
            with open(out_path, "rb") as f:
                data = f.read()
            if len(data) < 24 or data[:8] != b"\x89PNG\r\n\x1a\n":
                raise RuntimeError("Invalid PNG returned by screenshot command")
            w = int.from_bytes(data[16:20], "big")
            h = int.from_bytes(data[20:24], "big")
            return data, w, h
        finally:
            try:
                os.unlink(out_path)
            except OSError:
                pass

    def tap(self, x: int, y: int) -> str:
        self._run(["hid", "tap", str(x), str(y)], timeout=15.0)
        return f"tapped ({x}, {y})"

    def drag(self, x1: int, y1: int, x2: int, y2: int, steps: int = 12) -> str:
        self._run(["hid", "swipe", str(x1), str(y1), str(x2), str(y2)], timeout=15.0)
        return f"dragged ({x1}, {y1}) -> ({x2}, {y2})"

    def type_text(self, text: str) -> str:
        self._run(["hid", "type", text], timeout=20.0)
        return f"typed {len(text)} chars"

    def press_key(self, key: str) -> str:
        self._run(["hid", "key", key], timeout=15.0)
        return f"pressed {key}"

    def launch_app(self, bundle_id: str) -> str:
        self._run(["app", "launch", bundle_id], timeout=15.0)
        return f"launched {bundle_id}"

    def status(self) -> Dict[str, Any]:
        return {
            "backend": "idevice",
            "binaryExists": os.path.exists(self.binary),
            "pairingFileExists": os.path.exists(self.pairing_file),
            "hostIP": self.host_ip or "auto-usb",
        }


class HttpDeviceBackend(DeviceBackend):
    """Forwards tool calls to an on-device IUA local HTTP control endpoint."""

    def __init__(self, base_url: str, token: str = "") -> None:
        self.base_url = base_url.rstrip("/")
        self.token = token

    def _post(self, path: str, payload: Dict[str, Any]) -> Dict[str, Any]:
        data = json.dumps(payload).encode("utf-8")
        headers = {"Content-Type": "application/json"}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        req = urllib.request.Request(f"{self.base_url}{path}", data=data, headers=headers, method="POST")
        with urllib.request.urlopen(req, timeout=20) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def screenshot(self) -> Tuple[bytes, int, int]:
        res = self._post("/screenshot", {})
        raw = base64.b64decode(res["pngBase64"])
        return raw, int(res.get("width", 1290)), int(res.get("height", 2796))

    def tap(self, x: int, y: int) -> str:
        return str(self._post("/tap", {"x": x, "y": y}).get("status", "ok"))

    def drag(self, x1: int, y1: int, x2: int, y2: int, steps: int = 12) -> str:
        return str(self._post("/drag", {"x1": x1, "y1": y1, "x2": x2, "y2": y2, "steps": steps}).get("status", "ok"))

    def type_text(self, text: str) -> str:
        return str(self._post("/type", {"text": text}).get("status", "ok"))

    def press_key(self, key: str) -> str:
        return str(self._post("/key", {"key": key}).get("status", "ok"))

    def launch_app(self, bundle_id: str) -> str:
        return str(self._post("/launch", {"bundle_id": bundle_id}).get("status", "ok"))

    def status(self) -> Dict[str, Any]:
        return {"backend": "http", "baseURL": self.base_url}


class CoreDeviceMacBackend(DeviceBackend):
    """Persistent macOS CoreDevice session via `iua-cd-mac` (LAN RemotePairing -> RSD -> Screen/HID/App)."""

    def __init__(
        self,
        binary: str = DEFAULT_COREDEVICE_MAC,
        host_ip: str = "",
        rp_port: int = 49152,
        pairing_file: str = DEFAULT_PAIRING_FILE,
    ) -> None:
        self.binary = binary
        self.host_ip = host_ip
        self.rp_port = rp_port
        self.pairing_file = pairing_file
        self._lock = threading.RLock()
        self._proc: Optional[subprocess.Popen] = None
        self._req_seq = 0
        self._ready_info: Dict[str, Any] = {}

    def _ensure_started(self) -> subprocess.Popen:
        if self._proc is not None and self._proc.poll() is None:
            return self._proc
        if not os.path.exists(self.binary):
            raise RuntimeError(f"iua-cd-mac binary not found at {self.binary}")
        if not self.host_ip:
            raise RuntimeError("Missing --host-ip (or IUA_DEVICE_HOST) for coredevice backend")
        if not os.path.exists(self.pairing_file):
            raise RuntimeError(f"Pairing file not found at {self.pairing_file}")

        proc = subprocess.Popen(
            [
                self.binary,
                "--host",
                self.host_ip,
                "--rp-port",
                str(self.rp_port),
                "--pairing-file",
                self.pairing_file,
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        assert proc.stdout is not None
        ready_line = proc.stdout.readline().strip()
        if not ready_line:
            err = proc.stderr.read().strip() if proc.stderr else ""
            proc.terminate()
            raise RuntimeError(f"iua-cd-mac failed to start: {err[:300]}")
        info = json.loads(ready_line)
        if info.get("event") != "ready":
            proc.terminate()
            raise RuntimeError(f"Unexpected iua-cd-mac startup banner: {ready_line[:200]}")
        self._proc = proc
        self._ready_info = info
        return proc

    def _call(self, payload: Dict[str, Any]) -> Dict[str, Any]:
        with self._lock:
            proc = self._ensure_started()
            assert proc.stdin is not None and proc.stdout is not None
            self._req_seq += 1
            payload["id"] = self._req_seq
            try:
                proc.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
                proc.stdin.flush()
                line = proc.stdout.readline().strip()
            except Exception as exc:
                self.close()
                raise RuntimeError(f"iua-cd-mac pipe error: {exc}") from exc
            if not line:
                self.close()
                raise RuntimeError("iua-cd-mac exited unexpectedly")
            resp = json.loads(line)
            if not resp.get("ok"):
                raise RuntimeError(str(resp.get("error") or "coredevice_error"))
            return resp

    def close(self) -> None:
        with self._lock:
            proc, self._proc = self._proc, None
            if proc is None:
                return
            # Let Rust stop the media session before terminating it. communicate
            # closes stdin and drains both pipes even if a reply is still pending.
            try:
                request = None
                if proc.poll() is None and proc.stdin and not proc.stdin.closed:
                    request = json.dumps({"id": 0, "op": "close"}) + "\n"
                proc.communicate(input=request, timeout=6)
            except (subprocess.TimeoutExpired, OSError, ValueError):
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()

    def screenshot(self) -> Tuple[bytes, int, int]:
        res = self._call({"op": "screenshot"})
        raw = base64.b64decode(res["png_base64"])
        return raw, int(res["width"]), int(res["height"])

    def tap(self, x: int, y: int) -> str:
        res = self._call({"op": "tap", "x": x, "y": y})
        return str(res.get("message", "ok"))

    def tap_batch(self, points: List[Tuple[int, int]], hold_ms: int = 24, gap_ms: int = 40) -> str:
        res = self._call(
            {
                "op": "tap_batch",
                "points": [[x, y] for x, y in points],
                "hold_ms": hold_ms,
                "gap_ms": gap_ms,
            }
        )
        return str(res.get("message", "ok"))

    def drag(self, x1: int, y1: int, x2: int, y2: int, steps: int = 12) -> str:
        res = self._call({"op": "drag", "x1": x1, "y1": y1, "x2": x2, "y2": y2, "steps": steps})
        return str(res.get("message", "ok"))

    def type_text(self, text: str) -> str:
        res = self._call({"op": "type", "text": text})
        return str(res.get("message", "ok"))

    def press_key(self, key: str) -> str:
        res = self._call({"op": "key", "name": key})
        return str(res.get("message", "ok"))

    def launch_app(self, bundle_id: str) -> str:
        res = self._call({"op": "launch", "bundle_id": bundle_id})
        return str(res.get("message", "ok"))

    def long_press(self, x: int, y: int, duration_ms: int = 650) -> str:
        res = self._call({"op": "long_press", "x": x, "y": y, "duration_ms": duration_ms})
        return str(res.get("message", "ok"))

    def home(self) -> str:
        res = self._call({"op": "home"})
        return str(res.get("message", "ok"))

    def paste_text(self, text: str) -> str:
        res = self._call({"op": "paste_text", "text": text})
        return str(res.get("message", "ok"))

    def list_apps(self) -> List[Dict[str, Any]]:
        res = self._call({"op": "list_apps"})
        return list(res.get("apps") or [])

    def ax_tree(self, max_elements: int = 60, show_visuals: bool = False) -> Dict[str, Any]:
        res = self._call(
            {"op": "ax_tree", "max_elements": int(max_elements), "show_visuals": bool(show_visuals)}
        )
        return dict(res.get("ax") or {})

    def ax_focus(
        self, index: Optional[int] = None, query: Optional[str] = None, show_visuals: bool = True
    ) -> Dict[str, Any]:
        payload: Dict[str, Any] = {"op": "ax_focus", "show_visuals": bool(show_visuals)}
        if index is not None:
            payload["index"] = int(index)
        if query:
            payload["query"] = str(query)
        res = self._call(payload)
        return dict(res.get("ax") or {})

    def ax_activate(self, index: Optional[int] = None, query: Optional[str] = None) -> Dict[str, Any]:
        payload: Dict[str, Any] = {"op": "ax_activate"}
        if index is not None:
            payload["index"] = int(index)
        if query:
            payload["query"] = str(query)
        res = self._call(payload)
        return dict(res.get("ax") or {})

    def ax_visuals(self, enabled: bool) -> Dict[str, Any]:
        res = self._call({"op": "ax_visuals", "enabled": bool(enabled)})
        return {"visuals_on": bool(res.get("visuals_on", enabled))}

    def status(self) -> Dict[str, Any]:
        running = self._proc is not None and self._proc.poll() is None
        out: Dict[str, Any] = {
            "backend": "coredevice",
            "binaryExists": os.path.exists(self.binary),
            "pairingFileExists": os.path.exists(self.pairing_file),
            "hostIP": self.host_ip,
            "connected": running,
        }
        if running:
            out.update(self._ready_info)
        return out


TOOLS_SCHEMA: List[Dict[str, Any]] = [
    {
        "name": "iphone_ax_tree",
        "description": "Read-only (PREFERRED primary perception, Codex-style): inspect the native iOS Accessibility Tree directly from Apple's axAuditDaemon over CoreDevice RSD (no OCR). Supports `filter` (regex/substring) and `diff_only` (only +/- changes since last call) to keep context ultra-compact. Output may contain personal on-screen text.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "max_elements": {"type": "integer", "default": 60, "description": "Maximum elements to walk (1..120)."},
                "show_visuals": {"type": "boolean", "default": False, "description": "If true, draws Apple's native focus highlight ring while walking elements."},
                "filter": {"type": "string", "description": "Optional case-insensitive regex or substring to return only matching controls (e.g. '搜索|确定|按钮')."},
                "diff_only": {"type": "boolean", "default": False, "description": "If true, returns only +/- UI changes compared to the previous iphone_ax_tree snapshot."},
            },
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_focus_element",
        "description": "Visual cue only: highlight an element from the latest iphone_ax_tree on the iPhone screen using Apple's native system-wide focus ring. Does not click or mutate app state.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "index": {"type": "integer", "description": "Element index from iphone_ax_tree (e.g. 0, 7)."},
                "query": {"type": "string", "description": "Substring matching label, caption, or accessibility identifier (alternative to index)."},
                "show_visuals": {"type": "boolean", "default": True},
            },
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_ax_activate",
        "description": "POTENTIALLY RISKY DEVICE ACTUATION: highlight an accessibility element and trigger native AXAction-2010 Activate on the user's live iPhone. Depending on the target control, this can execute irreversible real-world actions (sending messages, confirming payments/orders, deleting data, or changing system settings).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "index": {"type": "integer"},
                "query": {"type": "string"},
            },
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": True},
    },
    {
        "name": "iphone_ax_visuals",
        "description": "Visual cue only: turn Apple's native system-wide accessibility highlight overlay on or off on the iPhone screen. Does not mutate app state.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "enabled": {"type": "boolean"},
            },
            "required": ["enabled"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_screenshot",
        "description": "Read-only: capture a live screenshot of the paired iPhone screen (use when visual layout, icons, or canvas content not in iphone_ax_tree is needed). Supports Claude-style `region` zoom crop ([x1,y1,x2,y2] in 0..1000) and compact JPEG downscaling (`max_dim`, default 1024px) for fast low-token vision.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "region": {
                    "type": "array",
                    "items": {"type": "number"},
                    "minItems": 4,
                    "maxItems": 4,
                    "description": "Optional zoom crop [x1, y1, x2, y2] in 0..1000 normalized screen coords.",
                },
                "max_dim": {"type": "integer", "default": 1024, "description": "Max width/height in pixels (0 keeps full native 1290x2796 resolution)."},
                "format": {"type": "string", "enum": ["jpeg", "png"], "default": "jpeg"},
                "quality": {"type": "integer", "default": 75, "description": "JPEG quality 30..95."},
            },
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_tap",
        "description": "POTENTIALLY RISKY DEVICE ACTUATION: tap the user's live physical iPhone touchscreen at normalized coordinates x, y (0..1000 from top-left). Depending on what control is under (x, y), a tap can trigger irreversible real-world actions such as sending messages/emails, submitting payments/orders, deleting content, granting system permissions, or modifying account/device settings.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "x": {"type": "number", "description": "Horizontal coordinate 0..1000"},
                "y": {"type": "number", "description": "Vertical coordinate 0..1000"},
            },
            "required": ["x", "y"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": True},
    },
    {
        "name": "iphone_tap_batch",
        "description": "POTENTIALLY RISKY DEVICE ACTUATION: execute a rapid sequence of touchscreen taps on the user's live iPhone in one roundtrip (points in 0..1000 coords). Multi-tap batches execute without intermediate inspection and can trigger irreversible actions (messages, payments, deletions, or setting changes) if screen state shifts.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "points": {
                    "type": "array",
                    "items": {
                        "type": "array",
                        "items": {"type": "number"},
                        "minItems": 2,
                        "maxItems": 2,
                    },
                    "minItems": 1,
                    "maxItems": 32,
                },
                "hold_ms": {"type": "integer", "default": 24},
                "gap_ms": {"type": "integer", "default": 40},
            },
            "required": ["points"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": True},
    },
    {
        "name": "iphone_drag",
        "description": "POTENTIALLY RISKY DEVICE ACTUATION: drag/swipe the user's live iPhone touchscreen from (x1, y1) to (x2, y2) in 0..1000 coordinates. Beyond scrolling, swipes can trigger destructive gestures (e.g. swipe-to-delete, slide-to-confirm payment/power/call, or dismissing sheets).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "x1": {"type": "number"},
                "y1": {"type": "number"},
                "x2": {"type": "number"},
                "y2": {"type": "number"},
                "steps": {"type": "integer", "default": 12},
            },
            "required": ["x1", "y1", "x2", "y2"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": True},
    },
    {
        "name": "iphone_type",
        "description": "POTENTIALLY RISKY DEVICE ACTUATION: type ASCII text via HID keyboard into the currently focused field on the user's live iPhone. This Mac MCP tool does not use IUA Keyboard. Verify the focused field and resulting text before submitting or retrying. Including newline/return characters or typing into messaging, payment, or form fields can enter or submit real external data.",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": True},
    },
    {
        "name": "iphone_press_key",
        "description": "POTENTIALLY RISKY DEVICE ACTUATION: press a named HID key on the user's live iPhone (return, backspace, escape, tab, space, up, down, left, right). Pressing 'return' can send a chat message, submit an order/form, or confirm a dialog; 'backspace' deletes user text.",
        "inputSchema": {
            "type": "object",
            "properties": {"key": {"type": "string"}},
            "required": ["key"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": True},
    },
    {
        "name": "iphone_launch_app",
        "description": "DEVICE ACTUATION: switch the foreground app on the user's live iPhone by bundle identifier (e.g. com.apple.calculator, com.apple.mobilesafari). Opening messaging, banking, payment, or system Settings apps enters sensitive contexts.",
        "inputSchema": {
            "type": "object",
            "properties": {"bundle_id": {"type": "string"}},
            "required": ["bundle_id"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": True},
    },
    {
        "name": "iphone_long_press",
        "description": "POTENTIALLY RISKY DEVICE ACTUATION: long-press the user's live iPhone touchscreen at normalized coordinates x, y (0..1000). Can open context menus with destructive actions (delete/remove app/clear) or trigger press-and-hold confirmations.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "x": {"type": "number"},
                "y": {"type": "number"},
                "duration_ms": {"type": "integer", "default": 650},
            },
            "required": ["x", "y"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": True},
    },
    {
        "name": "iphone_home",
        "description": "DEVICE ACTUATION: return the user's live iPhone to the Home Screen via the bottom-edge home swipe gesture, leaving the current foreground app.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_type_text_cn",
        "description": "POTENTIALLY RISKY DEVICE ACTUATION: overwrites the user's iPhone system clipboard via CoreDevice PasteboardService and pastes UTF-8 / Chinese text (Cmd+V) into the focused field. This Mac MCP tool does not use IUA Keyboard. A paste permission prompt may appear. Leave approval to the user and verify the field before submitting or retrying.",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": True},
    },
    {
        "name": "iphone_scroll",
        "description": "DEVICE ACTUATION: semantically scroll the iPhone screen in a page direction ('down' reveals content below, 'up' reveals content above, 'left'/'right' pans horizontally) without manual coordinate math.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "direction": {"type": "string", "enum": ["up", "down", "left", "right"]},
                "amount": {"type": "string", "enum": ["small", "medium", "large"], "default": "medium"},
                "x": {"type": "number", "default": 500, "description": "Optional horizontal anchor 0..1000."},
                "y": {"type": "number", "default": 500, "description": "Optional vertical anchor 0..1000."},
            },
            "required": ["direction"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_wait",
        "description": "Read-only pause: wait for animations, web pages, or app transitions to settle (0.1..15s), optionally returning an automatic ax_diff, ax_tree, or screenshot right afterward.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "seconds": {"type": "number", "default": 1.0, "description": "Duration to wait (0.1..15.0 seconds)."},
                "observe": {"type": "string", "enum": ["none", "ax_diff", "ax_tree", "screenshot"], "default": "none"},
                "filter": {"type": "string", "description": "Optional filter when observe is ax_tree or ax_diff."},
            },
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_run_actions",
        "description": "POTENTIALLY RISKY MULTI-STEP DEVICE ACTUATION (Codex/DSH-style action pipeline): execute up to 16 sequential iPhone actions (launch, tap, long_press, drag, scroll, type, type_cn, key, home, wait, focus, update_plan) in ONE tool roundtrip, optionally ending with `observe_after` ('ax_diff'|'ax_tree'|'screenshot'). On CoreDeviceMac, type uses ASCII HID and type_cn overwrites the clipboard and pastes. Neither uses IUA Keyboard. Verify input before a separate submission step. Because steps run consecutively on the live personal iPhone, destructive actions (sending messages, payments, deletions, or setting changes) can occur without intermediate pauses.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "actions": {
                    "type": "array",
                    "minItems": 1,
                    "maxItems": 16,
                    "items": {
                        "type": "object",
                        "properties": {
                            "op": {
                                "type": "string",
                                "enum": [
                                    "launch",
                                    "tap",
                                    "long_press",
                                    "drag",
                                    "scroll",
                                    "type",
                                    "type_cn",
                                    "key",
                                    "home",
                                    "wait",
                                    "focus",
                                    "update_plan",
                                ],
                            },
                        },
                        "required": ["op"],
                        "additionalProperties": True,
                    },
                },
                "observe_after": {"type": "string", "enum": ["none", "ax_diff", "ax_tree", "screenshot"], "default": "none"},
                "filter": {"type": "string", "description": "Optional filter when observe_after is ax_tree or ax_diff."},
            },
            "required": ["actions"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": True, "openWorldHint": True},
    },
    {
        "name": "iphone_list_apps",
        "description": "Read-only: list installed visible apps (name and bundle_id) on the paired iPhone.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_update_plan",
        "description": "UI progress display only: publish or update the live multi-step Agent Plan shown on the iPhone Dynamic Island and PiP HUD. Does not mutate third-party app state.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "goal": {"type": "string", "description": "Short task title (e.g. '百度搜索维基百科')."},
                "steps": {
                    "type": "array",
                    "items": {"type": "string"},
                    "minItems": 1,
                    "maxItems": 10,
                    "description": "Ordered concise step titles in Chinese.",
                },
                "current_index": {
                    "type": "integer",
                    "default": 0,
                    "description": "0-based index of the currently active step (or len(steps) when all done).",
                },
                "status": {
                    "type": "string",
                    "enum": ["running", "completed", "failed"],
                    "default": "running",
                },
            },
            "required": ["goal", "steps"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_request_approval",
        "description": "Human-in-the-loop approval UI: pause and show an Allow/Deny prompt on the user's iPhone Dynamic Island and notification banner before a sensitive action. Blocks until the user taps Allow/Deny or timeout.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "description": "Concise action title (e.g. '发送微信消息给张三')."},
                "detail": {"type": "string", "description": "Exact details of what will be executed if approved."},
                "risk": {"type": "string", "enum": ["low", "medium", "high"], "default": "high"},
                "timeout_seconds": {"type": "integer", "default": 60},
            },
            "required": ["action", "detail"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "iphone_device_status",
        "description": "Read-only: check current iua-mcp device backend configuration and pending Siri tasks.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False},
    },
    {
        "name": "reply_siri",
        "description": "Send the final text response back to a pending Siri HTTP request.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "request_id": {"type": "string"},
                "text": {"type": "string"},
            },
            "required": ["request_id", "text"],
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False},
    },
]


class SiriBridgeState:
    """Tracks pending and completed Siri/Qwen HTTP requests for fast sync + async fallback."""

    def __init__(self, notify_fn=None) -> None:
        self._lock = threading.Lock()
        self._events: Dict[str, threading.Event] = {}
        self._results: Dict[str, str] = {}
        self._statuses: Dict[str, str] = {}
        self._notify_fn = notify_fn
        self.claude_session_id: Optional[str] = None

    def create_request(self, prompt: str) -> Tuple[str, threading.Event]:
        req_id = secrets.token_hex(6)
        ev = threading.Event()
        with self._lock:
            self._events[req_id] = ev
            self._statuses[req_id] = "running"
        if self._notify_fn:
            self._notify_fn(
                {
                    "jsonrpc": "2.0",
                    "method": "notifications/iua/siri_request",
                    "params": {"request_id": req_id, "prompt": prompt},
                }
            )
        return req_id, ev

    def resolve(self, req_id: str, text: str) -> bool:
        with self._lock:
            if req_id not in self._events:
                return False
            self._results[req_id] = text
            self._statuses[req_id] = "completed"
            self._events[req_id].set()
            return True

    def get_status(self, req_id: str) -> Dict[str, Any]:
        with self._lock:
            return {
                "request_id": req_id,
                "status": self._statuses.get(req_id, "unknown"),
                "reply": self._results.get(req_id, ""),
            }

    def pending_count(self) -> int:
        with self._lock:
            return sum(1 for v in self._statuses.values() if v == "running")


class AgentCoordinationState:
    """Thread-safe Plan + Sensitive Action Approval state with real-time SSE fan-out."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._plan: Optional[Dict[str, Any]] = None
        self._pending_approval: Optional[Dict[str, Any]] = None
        self._approval_events: Dict[str, threading.Event] = {}
        self._approval_decisions: Dict[str, Dict[str, Any]] = {}
        self._subscribers: List["queue.Queue[Tuple[str, Dict[str, Any]]]"] = []

    def subscribe(self) -> "queue.Queue[Tuple[str, Dict[str, Any]]]":
        q: "queue.Queue[Tuple[str, Dict[str, Any]]]" = queue.Queue(maxsize=64)
        with self._lock:
            self._subscribers.append(q)
            snap = self._snapshot_locked()
        q.put(("state", snap))
        return q

    def unsubscribe(self, q: "queue.Queue[Tuple[str, Dict[str, Any]]]") -> None:
        with self._lock:
            if q in self._subscribers:
                self._subscribers.remove(q)

    def _snapshot_locked(self) -> Dict[str, Any]:
        return {
            "plan": dict(self._plan) if self._plan else None,
            "pending_approval": dict(self._pending_approval) if self._pending_approval else None,
        }

    def snapshot(self) -> Dict[str, Any]:
        with self._lock:
            return self._snapshot_locked()

    def _broadcast_locked(self, event_name: str, payload: Dict[str, Any]) -> None:
        dead = []
        for q in self._subscribers:
            try:
                q.put_nowait((event_name, payload))
            except queue.Full:
                dead.append(q)
        for q in dead:
            self._subscribers.remove(q)

    def update_plan(
        self,
        goal: str,
        steps: List[str],
        current_index: int = 0,
        status: str = "running",
    ) -> Dict[str, Any]:
        clean_steps = [str(s).strip() for s in steps if str(s).strip()][:10]
        if not clean_steps:
            clean_steps = [goal.strip() or "执行任务"]
        idx = max(0, min(int(current_index), len(clean_steps)))
        st = status if status in ("running", "completed", "failed") else "running"
        with self._lock:
            plan_id = (self._plan or {}).get("plan_id") if st == "running" and self._plan and self._plan.get("goal") == goal else secrets.token_hex(6)
            plan = {
                "plan_id": plan_id,
                "goal": goal.strip(),
                "steps": clean_steps,
                "current_index": idx,
                "status": st,
                "updated_at": time.time(),
            }
            self._plan = plan
            snap = self._snapshot_locked()
            self._broadcast_locked("plan", snap)
            return dict(plan)

    def request_approval(
        self,
        action: str,
        detail: str,
        risk: str = "high",
        timeout_seconds: float = 60.0,
    ) -> Dict[str, Any]:
        approval_id = secrets.token_hex(12)
        ev = threading.Event()
        rk = risk if risk in ("low", "medium", "high") else "high"
        timeout_s = max(5.0, min(float(timeout_seconds), 300.0))
        req_obj = {
            "approval_id": approval_id,
            "action": action.strip(),
            "detail": detail.strip(),
            "risk": rk,
            "created_at": time.time(),
            "timeout_seconds": timeout_s,
        }
        with self._lock:
            self._pending_approval = req_obj
            self._approval_events[approval_id] = ev
            snap = self._snapshot_locked()
            self._broadcast_locked("approval", snap)

        if ev.wait(timeout=timeout_s):
            with self._lock:
                dec = self._approval_decisions.get(approval_id) or {"decision": "deny", "note": ""}
                return {
                    "approved": dec["decision"] == "allow",
                    "decision": dec["decision"],
                    "approval_id": approval_id,
                    "note": dec.get("note", ""),
                }

        with self._lock:
            if self._pending_approval and self._pending_approval.get("approval_id") == approval_id:
                self._pending_approval = None
            self._approval_events.pop(approval_id, None)
            self._approval_decisions[approval_id] = {"decision": "timeout", "note": "等待用户授权超时"}
            snap = self._snapshot_locked()
            self._broadcast_locked("approval_resolved", snap)
        return {
            "approved": False,
            "decision": "timeout",
            "approval_id": approval_id,
            "note": "等待用户授权超时，已默认拒绝。",
        }

    def has_pending_approval(self, approval_id: str) -> bool:
        with self._lock:
            return approval_id in self._approval_events

    def resolve_approval(self, approval_id: str, decision: str, note: str = "") -> bool:
        dec = decision.strip().lower()
        if dec not in ("allow", "deny"):
            return False
        with self._lock:
            ev = self._approval_events.pop(approval_id, None)
            if ev is None:
                return False
            self._approval_decisions[approval_id] = {"decision": dec, "note": note.strip()}
            if self._pending_approval and self._pending_approval.get("approval_id") == approval_id:
                self._pending_approval = None
            snap = self._snapshot_locked()
            self._broadcast_locked("approval_resolved", snap)
            ev.set()
            return True


class IUAMcpServer:
    def __init__(
        self,
        backend: DeviceBackend,
        siri_state: SiriBridgeState,
        out_stream=None,
        coord: Optional[AgentCoordinationState] = None,
        coord_url: str = "",
        coord_token: str = "",
    ) -> None:
        self.backend = backend
        self.siri = siri_state
        self.coord = coord or AgentCoordinationState()
        self.coord_url = (coord_url or os.environ.get("IUA_COORD_URL", "")).rstrip("/")
        self.coord_token = coord_token or os.environ.get("IUA_COORD_TOKEN", "")
        self._out = out_stream or sys.stdout
        self._write_lock = threading.Lock()
        self._last_ui_elements: Dict[str, Dict[str, Any]] = {}
        self._last_ax_lines: List[str] = []

    def _coord_post(self, path: str, payload: Dict[str, Any], timeout: float = 10.0) -> Dict[str, Any]:
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        headers = {"Content-Type": "application/json"}
        if self.coord_token:
            headers["Authorization"] = f"Bearer {self.coord_token}"
        req = urllib.request.Request(f"{self.coord_url}{path}", data=raw, headers=headers, method="POST")
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def write_message(self, obj: Dict[str, Any]) -> None:
        line = json.dumps(obj, ensure_ascii=False) + "\n"
        with self._write_lock:
            self._out.write(line)
            self._out.flush()

    def handle_message(self, msg: Dict[str, Any]) -> Optional[Dict[str, Any]]:
        method = msg.get("method")
        req_id = msg.get("id")
        params = msg.get("params") or {}

        if method == "initialize":
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": PROTOCOL_VERSION,
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                },
            }
        if method == "notifications/initialized":
            return None
        if method == "ping":
            return {"jsonrpc": "2.0", "id": req_id, "result": {}}
        if method == "tools/list":
            return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS_SCHEMA}}
        if method == "tools/call":
            name = params.get("name", "")
            args = params.get("arguments") or {}
            try:
                content = self._dispatch_tool(name, args)
                return {"jsonrpc": "2.0", "id": req_id, "result": {"content": content, "isError": False}}
            except Exception as exc:
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": f"Error: {exc}"}],
                        "isError": True,
                    },
                }

        if req_id is None:
            return None
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }

    def _observe(self, mode: str, filter_pat: str = "") -> List[Dict[str, Any]]:
        if mode == "ax_tree":
            return self._dispatch_tool("iphone_ax_tree", {"filter": filter_pat, "diff_only": False})
        if mode == "ax_diff":
            return self._dispatch_tool("iphone_ax_tree", {"filter": filter_pat, "diff_only": True})
        if mode == "screenshot":
            return self._dispatch_tool("iphone_screenshot", {})
        return []

    def _dispatch_tool(self, name: str, args: Dict[str, Any]) -> List[Dict[str, Any]]:
        if name == "iphone_ax_tree":
            max_el = int(args.get("max_elements", 60))
            show_vis = bool(args.get("show_visuals", False))
            filter_pat = str(args.get("filter") or "")
            diff_only = bool(args.get("diff_only", False))
            ax = self.backend.ax_tree(max_elements=max_el, show_visuals=show_vis)
            raw_tree = str(ax.get("text_tree") or "").strip()
            raw_lines = [l for l in raw_tree.splitlines() if l.strip()] if raw_tree else []
            formatted, counts = format_ax_tree_lines(
                raw_lines, self._last_ax_lines, filter_pattern=filter_pat, diff_only=diff_only
            )
            self._last_ax_lines = raw_lines
            meta_parts = [f"{counts['total']} elements", f"{ax.get('elapsed_ms', 0)}ms"]
            if "added" in counts:
                meta_parts.append(f"diff +{counts['added']}/-{counts['removed']}")
            if "matched" in counts:
                meta_parts.append(f"matched {counts['matched']}")
            header = f"Native iOS Accessibility Tree ({', '.join(meta_parts)}, source={ax.get('source', 'axAuditDaemon')}):"
            return [{"type": "text", "text": f"{header}\n{formatted}"}]
        if name == "iphone_focus_element":
            idx = int(args["index"]) if "index" in args and args["index"] is not None else None
            query = str(args["query"]) if args.get("query") else None
            show_vis = bool(args.get("show_visuals", True))
            res = self.backend.ax_focus(index=idx, query=query, show_visuals=show_vis)
            return [{"type": "text", "text": json.dumps(res, ensure_ascii=False)}]
        if name == "iphone_ax_activate":
            idx = int(args["index"]) if "index" in args and args["index"] is not None else None
            query = str(args["query"]) if args.get("query") else None
            res = self.backend.ax_activate(index=idx, query=query)
            return [{"type": "text", "text": json.dumps(res, ensure_ascii=False)}]
        if name == "iphone_ax_visuals":
            enabled = bool(args["enabled"])
            res = self.backend.ax_visuals(enabled=enabled)
            return [{"type": "text", "text": json.dumps(res, ensure_ascii=False)}]
        if name == "iphone_screenshot":
            png, w, h = self.backend.screenshot()
            region = args.get("region")
            max_dim = int(args.get("max_dim", 1024))
            fmt = str(args.get("format", "jpeg"))
            quality = int(args.get("quality", 75))
            img_bytes, mime, out_w, out_h = process_screenshot_image(
                png, w, h, region=region, max_dim=max_dim, fmt=fmt, quality=quality
            )
            crop_note = f" crop={region}" if region else ""
            return [
                {
                    "type": "text",
                    "text": f"Captured iPhone screenshot ({out_w}x{out_h} from {w}x{h}{crop_note}, {mime}, {len(img_bytes)} bytes).",
                },
                {"type": "image", "data": base64.b64encode(img_bytes).decode("ascii"), "mimeType": mime},
            ]
        if name == "iphone_scroll":
            x1, y1, x2, y2 = scroll_coords(
                str(args["direction"]),
                str(args.get("amount", "medium")),
                float(args.get("x", 500)),
                float(args.get("y", 500)),
            )
            out = self.backend.drag(x1, y1, x2, y2, steps=12)
            return [{"type": "text", "text": f"scrolled {args['direction']} ({args.get('amount','medium')}): {out}"}]
        if name == "iphone_wait":
            secs = max(0.05, min(15.0, float(args.get("seconds", 1.0))))
            time.sleep(secs)
            observe = str(args.get("observe", "none"))
            content: List[Dict[str, Any]] = [{"type": "text", "text": f"Waited {secs:.2f}s."}]
            if observe != "none":
                content.extend(self._observe(observe, str(args.get("filter") or "")))
            return content
        if name == "iphone_run_actions":
            actions = list(args.get("actions") or [])
            if not actions or len(actions) > 16:
                raise RuntimeError("actions must contain 1..16 items")
            log_lines: List[str] = []
            for idx, act in enumerate(actions):
                op = str(act.get("op") or "").strip().lower()
                if op == "launch":
                    r = self.backend.launch_app(str(act["bundle_id"]))
                elif op == "tap":
                    r = self.backend.tap(norm_to_u16(float(act["x"])), norm_to_u16(float(act["y"])))
                elif op == "long_press":
                    r = self.backend.long_press(
                        norm_to_u16(float(act["x"])),
                        norm_to_u16(float(act["y"])),
                        duration_ms=int(act.get("duration_ms", 650)),
                    )
                elif op == "drag":
                    r = self.backend.drag(
                        norm_to_u16(float(act["x1"])),
                        norm_to_u16(float(act["y1"])),
                        norm_to_u16(float(act["x2"])),
                        norm_to_u16(float(act["y2"])),
                        steps=int(act.get("steps", 12)),
                    )
                elif op == "scroll":
                    x1, y1, x2, y2 = scroll_coords(
                        str(act["direction"]),
                        str(act.get("amount", "medium")),
                        float(act.get("x", 500)),
                        float(act.get("y", 500)),
                    )
                    r = self.backend.drag(x1, y1, x2, y2, steps=12)
                elif op == "type":
                    r = self.backend.type_text(str(act["text"]))
                elif op == "type_cn":
                    r = self.backend.paste_text(str(act["text"]))
                elif op == "key":
                    r = self.backend.press_key(str(act["key"]))
                elif op == "home":
                    r = self.backend.home()
                elif op == "wait":
                    s = max(0.05, min(15.0, float(act.get("seconds", 0.5))))
                    time.sleep(s)
                    r = f"waited {s:.2f}s"
                elif op == "focus":
                    fi = int(act["index"]) if "index" in act and act["index"] is not None else None
                    fq = str(act["query"]) if act.get("query") else None
                    res = self.backend.ax_focus(index=fi, query=fq, show_visuals=bool(act.get("show_visuals", True)))
                    r = f"focused {res.get('focused', {}).get('label', '')}"
                elif op == "update_plan":
                    _ = self._dispatch_tool("iphone_update_plan", {
                        "goal": str(act.get("goal") or ""),
                        "steps": list(act.get("steps") or []),
                        "current_index": int(act.get("current_index", 0)),
                        "status": str(act.get("status", "running")),
                    })
                    r = f"plan updated ({act.get('current_index', 0)})"
                else:
                    raise RuntimeError(f"Unsupported action op[{idx}]: {op}")
                log_lines.append(f"{idx + 1}. {op}: {r}")
            content = [{"type": "text", "text": "Executed action pipeline:\n" + "\n".join(log_lines)}]
            obs = str(args.get("observe_after", "none"))
            if obs != "none":
                content.extend(self._observe(obs, str(args.get("filter") or "")))
            return content
        if name == "iphone_tap":
            x = norm_to_u16(float(args["x"]))
            y = norm_to_u16(float(args["y"]))
            out = self.backend.tap(x, y)
            return [{"type": "text", "text": out}]
        if name == "iphone_tap_batch":
            raw_pts = args.get("points") or []
            pts = [(norm_to_u16(float(p[0])), norm_to_u16(float(p[1]))) for p in raw_pts]
            hold_ms = int(args.get("hold_ms", 24))
            gap_ms = int(args.get("gap_ms", 40))
            out = self.backend.tap_batch(pts, hold_ms=hold_ms, gap_ms=gap_ms)
            return [{"type": "text", "text": out}]
        if name == "iphone_drag":
            x1 = norm_to_u16(float(args["x1"]))
            y1 = norm_to_u16(float(args["y1"]))
            x2 = norm_to_u16(float(args["x2"]))
            y2 = norm_to_u16(float(args["y2"]))
            steps = int(args.get("steps", 12))
            out = self.backend.drag(x1, y1, x2, y2, steps=steps)
            return [{"type": "text", "text": out}]
        if name == "iphone_type":
            out = self.backend.type_text(str(args["text"]))
            return [{"type": "text", "text": out}]
        if name == "iphone_press_key":
            out = self.backend.press_key(str(args["key"]))
            return [{"type": "text", "text": out}]
        if name == "iphone_launch_app":
            out = self.backend.launch_app(str(args["bundle_id"]))
            return [{"type": "text", "text": out}]
        if name == "iphone_long_press":
            x = norm_to_u16(float(args["x"]))
            y = norm_to_u16(float(args["y"]))
            dur = int(args.get("duration_ms", 650))
            out = self.backend.long_press(x, y, duration_ms=dur)
            return [{"type": "text", "text": out}]
        if name == "iphone_home":
            out = self.backend.home()
            return [{"type": "text", "text": out}]
        if name == "iphone_type_text_cn":
            out = self.backend.paste_text(str(args["text"]))
            return [{"type": "text", "text": out}]
        if name == "iphone_list_apps":
            apps = self.backend.list_apps()
            lines = [f"{a.get('name','?')} -> {a.get('bundle_id','')}" for a in apps[:120]]
            return [{"type": "text", "text": f"Installed apps ({len(apps)}):\n" + "\n".join(lines)}]
        if name == "iphone_update_plan":
            goal = str(args["goal"])
            steps = [str(s) for s in (args.get("steps") or [])]
            current_index = int(args.get("current_index", 0))
            status = str(args.get("status", "running"))
            if self.coord_url:
                plan = self._coord_post(
                    "/agent/plan",
                    {"goal": goal, "steps": steps, "current_index": current_index, "status": status},
                    timeout=8.0,
                )
            else:
                plan = self.coord.update_plan(goal, steps, current_index=current_index, status=status)
            return [{"type": "text", "text": json.dumps(plan, ensure_ascii=False)}]
        if name == "iphone_request_approval":
            action = str(args["action"])
            detail = str(args["detail"])
            risk = str(args.get("risk", "high"))
            timeout_s = float(args.get("timeout_seconds", 60))
            if self.coord_url:
                res = self._coord_post(
                    "/agent/request-approval",
                    {"action": action, "detail": detail, "risk": risk, "timeout_seconds": timeout_s},
                    timeout=timeout_s + 10.0,
                )
            else:
                res = self.coord.request_approval(action, detail, risk=risk, timeout_seconds=timeout_s)
            return [{"type": "text", "text": json.dumps(res, ensure_ascii=False)}]
        if name == "iphone_device_status":
            st = self.backend.status()
            st["pendingSiriRequests"] = self.siri.pending_count()
            return [{"type": "text", "text": json.dumps(st, ensure_ascii=False)}]
        if name == "reply_siri":
            req_id = str(args["request_id"])
            text = str(args["text"])
            if not self.siri.resolve(req_id, text):
                raise RuntimeError(f"Unknown or already completed request_id: {req_id}")
            return [{"type": "text", "text": f"Replied to Siri request {req_id}"}]
        raise RuntimeError(f"Unknown tool: {name}")


def proxy_aware_env() -> Dict[str, str]:
    """Ensure HTTPS_PROXY/HTTP_PROXY/ALL_PROXY match macOS scutil --proxy when unset.
    Fixes Rust tokio-tungstenite WebSocket (`wss://`) direct-connect TLS EOF stalls."""
    env = os.environ.copy()
    if not env.get("HTTPS_PROXY") and not env.get("https_proxy") and shutil.which("scutil"):
        try:
            out = subprocess.check_output(["scutil", "--proxy"], text=True, timeout=2)
            if "HTTPSEnable : 1" in out:
                host, port = "", ""
                for line in out.splitlines():
                    s = line.strip()
                    if s.startswith("HTTPSProxy :"):
                        host = s.split(":", 1)[1].strip()
                    elif s.startswith("HTTPSPort :"):
                        port = s.split(":", 1)[1].strip()
                if host and port:
                    proxy_url = f"http://{host}:{port}"
                    env["HTTPS_PROXY"] = proxy_url
                    env["HTTP_PROXY"] = proxy_url
                    env["ALL_PROXY"] = proxy_url
                    env.setdefault(
                        "NO_PROXY",
                        "127.0.0.1,localhost,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12,*.local",
                    )
        except Exception:
            pass
    return env


class ResidentCodexSession:
    """Persistent resident `codex app-server` thread with warm `iua` MCP + instant wss:// proxy."""

    def __init__(
        self,
        self_script: str,
        backend_args: List[str],
        cwd: str = REPO_ROOT,
        coord_url: str = "",
        coord_token: str = "",
    ) -> None:
        self.self_script = self_script
        self.backend_args = backend_args
        self.cwd = cwd
        self.coord_url = coord_url.rstrip("/")
        self.coord_token = coord_token
        self._lock = threading.Lock()
        self._proc: Optional[subprocess.Popen] = None
        self._thread_id: Optional[str] = None
        self._seq = 0

    def _next_id(self) -> int:
        self._seq += 1
        return self._seq

    def _send(self, proc: subprocess.Popen, obj: Dict[str, Any]) -> None:
        assert proc.stdin is not None
        proc.stdin.write(json.dumps(obj, ensure_ascii=False) + "\n")
        proc.stdin.flush()

    def _ensure_ready(self) -> Tuple[subprocess.Popen, str]:
        if self._proc is not None and self._proc.poll() is None and self._thread_id:
            return self._proc, self._thread_id
        self.close()

        codex_bin = shutil.which("codex")
        if not codex_bin:
            raise RuntimeError("电脑端未找到 codex CLI，请检查 PATH。")

        mcp_args_list = [self.self_script] + list(self.backend_args)
        if self.coord_url:
            mcp_args_list += ["--coord-url", self.coord_url]
        mcp_args = json.dumps(mcp_args_list)
        cmd = [
            codex_bin,
            "app-server",
            "-c",
            'approvals_reviewer="user"',
            "-c",
            "mcp_servers.computer-use.enabled=false",
            "-c",
            "mcp_servers.node_repl.enabled=false",
            "-c",
            'plugins."unified-computer-use@openai-bundled".enabled=false',
            "-c",
            'plugins."computer-use@openai-bundled".enabled=false',
            "-c",
            'plugins."browser@openai-bundled".enabled=false',
            "-c",
            'plugins."chrome@openai-bundled".enabled=false',
            "-c",
            f"mcp_servers.iua.command={json.dumps(sys.executable)}",
            "-c",
            f"mcp_servers.iua.args={mcp_args}",
        ]
        child_env = proxy_aware_env()
        if self.coord_url:
            child_env["IUA_COORD_URL"] = self.coord_url
        if self.coord_token:
            child_env["IUA_COORD_TOKEN"] = self.coord_token
        if self.coord_url:
            cmd += ["-c", f"mcp_servers.iua.env.IUA_COORD_URL={json.dumps(self.coord_url)}"]
        proc = subprocess.Popen(
            cmd,
            env=child_env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )
        assert proc.stdout is not None

        init_id = self._next_id()
        self._send(
            proc,
            {
                "jsonrpc": "2.0",
                "id": init_id,
                "method": "initialize",
                "params": {"clientInfo": {"name": "iua-resident-hook", "version": "0.1.0"}},
            },
        )
        while True:
            line = proc.stdout.readline()
            if not line:
                proc.terminate()
                raise RuntimeError("codex app-server 初始化失败")
            msg = json.loads(line)
            if msg.get("id") == init_id:
                break
        self._send(proc, {"jsonrpc": "2.0", "method": "initialized", "params": {}})

        ts_id = self._next_id()
        phone_instructions = (
            "你正在响应用户通过 iPhone Siri 发来的语音/文字指令。所有打开应用、搜索、点击、输入、浏览网页等操作，"
            "都必须在用户的 iPhone 上通过 `iua` MCP 工具完成（优先用 iphone_ax_tree(filter/diff_only) 感知、"
            "iphone_run_actions 合并多步操作减少轮次、iphone_scroll 翻页、iphone_screenshot(region) 局部放大、"
            "iphone_update_plan 同步灵动岛进度、iphone_request_approval 处理敏感操作）。"
            "Mac MCP 不使用 IUA 键盘。iphone_type 用 HID 输入 ASCII，iphone_type_text_cn 会覆盖剪贴板并粘贴。"
            "系统粘贴授权交给用户。先核对输入结果，再单独提交。结果不明时不要重复输入。"
            "【进度展示】执行多步任务时，先调用 iphone_update_plan(goal, steps, current_index=0, status='running') "
            "向手机灵动岛和浮窗汇报计划，每推进或完成一步更新 current_index，结束时标记 status='completed'。"
            "【敏感操作审核】遇到发消息、付款下单、删除内容、修改敏感系统开关等不可逆操作前，必须先调用 "
            "iphone_request_approval(action, detail, risk) 等待用户在手机端点击「允许」或「拒绝」；若用户拒绝则立即中止该动作。"
            "常用 Bundle ID：Safari=com.apple.mobilesafari、计算器=com.apple.calculator、设置=com.apple.Preferences、备忘录=com.apple.mobilenotes。"
            "禁止操作 Mac 桌面浏览器或本地 shell。尽量用最少步数完成，最终回复用 1~2 句简洁中文，适合 Siri 直接播报。"
        )
        self._send(
            proc,
            {
                "jsonrpc": "2.0",
                "id": ts_id,
                "method": "thread/start",
                "params": {
                    "cwd": self.cwd,
                    "approvalPolicy": "on-request",
                    "sandbox": "workspace-write",
                    "developerInstructions": phone_instructions,
                },
            },
        )
        tid = ""
        while True:
            line = proc.stdout.readline()
            if not line:
                proc.terminate()
                raise RuntimeError("codex app-server 创建常驻会话失败")
            msg = json.loads(line)
            if msg.get("id") == ts_id:
                tid = str((msg.get("result") or {}).get("thread", {}).get("id") or "")
                break
        if not tid:
            proc.terminate()
            raise RuntimeError("codex app-server 未返回 threadId")

        self._proc = proc
        self._thread_id = tid
        return proc, tid

    def run_turn(self, prompt: str) -> str:
        with self._lock:
            proc, tid = self._ensure_ready()
            assert proc.stdout is not None
            turn_id = self._next_id()
            self._send(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": turn_id,
                    "method": "turn/start",
                    "params": {
                        "threadId": tid,
                        "effort": "low",
                        "input": [{"type": "text", "text": prompt}],
                    },
                },
            )
            deltas: List[str] = []
            while True:
                line = proc.stdout.readline()
                if not line:
                    self.close()
                    raise RuntimeError("codex app-server 连接中断")
                msg = json.loads(line)
                method = msg.get("method", "")
                params = msg.get("params") or {}
                # Handle ServerRequest approvals cleanly for `iua` MCP phone tools.
                if "id" in msg and method:
                    srv_req_id = msg["id"]
                    if method == "mcpServer/elicitation/request":
                        server_name = str(params.get("serverName") or "")
                        action = "accept" if (not server_name or server_name == "iua") else "decline"
                        self._send(proc, {"jsonrpc": "2.0", "id": srv_req_id, "result": {"action": action}})
                    elif method == "item/permissions/requestApproval":
                        self._send(
                            proc,
                            {
                                "jsonrpc": "2.0",
                                "id": srv_req_id,
                                "result": {"permissions": params.get("permissions") or {}, "scope": "session"},
                            },
                        )
                    else:
                        self._send(proc, {"jsonrpc": "2.0", "id": srv_req_id, "result": {"decision": "decline"}})
                    continue

                if method == "item/agentMessage/delta":
                    deltas.append(str(params.get("delta") or ""))
                elif method == "turn/completed":
                    return "".join(deltas).strip() or "已完成。"

    def close(self) -> None:
        if self._proc is not None:
            try:
                self._proc.terminate()
                self._proc.wait(timeout=2)
            except Exception:
                try:
                    self._proc.kill()
                except Exception:
                    pass
        self._proc = None
        self._thread_id = None


def run_cli_agent_async(
    siri: SiriBridgeState,
    req_id: str,
    prompt: str,
    siri_backend: str,
    self_script: str,
    backend_args: List[str],
    resident_codex: Optional[ResidentCodexSession] = None,
) -> None:
    def worker() -> None:
        try:
            if siri_backend == "codex-resident":
                assert resident_codex is not None
                reply = resident_codex.run_turn(prompt)
                siri.resolve(req_id, reply)
                return
            if siri_backend == "claude":
                claude_bin = shutil.which("claude")
                if not claude_bin:
                    siri.resolve(req_id, "电脑端未找到 claude CLI，请检查 PATH。")
                    return
                mcp_cfg = {
                    "mcpServers": {
                        "iua": {
                            "command": sys.executable,
                            "args": [self_script] + backend_args,
                        }
                    }
                }
                with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as tf:
                    json.dump(mcp_cfg, tf)
                    cfg_path = tf.name
                try:
                    cmd = [
                        claude_bin,
                        "-p",
                        prompt,
                        "--output-format",
                        "json",
                        "--mcp-config",
                        cfg_path,
                    ]
                    if siri.claude_session_id:
                        cmd += ["--resume", siri.claude_session_id]
                    cp = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
                    if cp.returncode == 0 and cp.stdout.strip():
                        try:
                            parsed = json.loads(cp.stdout)
                            if isinstance(parsed, dict):
                                if parsed.get("session_id"):
                                    siri.claude_session_id = str(parsed["session_id"])
                                siri.resolve(req_id, str(parsed.get("result") or cp.stdout.strip()))
                                return
                        except Exception:
                            pass
                        siri.resolve(req_id, cp.stdout.strip())
                    else:
                        siri.resolve(req_id, f"Claude Code 执行失败：{(cp.stderr or cp.stdout)[:240]}")
                finally:
                    try:
                        os.unlink(cfg_path)
                    except OSError:
                        pass
            elif siri_backend == "echo":
                nonce = secrets.token_hex(3).upper()
                siri.resolve(req_id, f"IUA回执[{nonce}]：已收到「{prompt}」")
            elif siri_backend == "codex":
                codex_bin = shutil.which("codex")
                if not codex_bin:
                    siri.resolve(req_id, "电脑端未找到 codex CLI，请检查 PATH。")
                    return
                with tempfile.NamedTemporaryFile("r+", suffix=".txt", delete=False) as tf:
                    out_path = tf.name
                try:
                    mcp_args = json.dumps([self_script] + backend_args)
                    cmd = [
                        codex_bin,
                        "exec",
                        "--skip-git-repo-check",
                        "-o",
                        out_path,
                        "-c",
                        'model_reasoning_effort="low"',
                        "-c",
                        f'mcp_servers.iua.command={json.dumps(sys.executable)}',
                        "-c",
                        f"mcp_servers.iua.args={mcp_args}",
                        prompt,
                    ]
                    cp = subprocess.run(cmd, env=proxy_aware_env(), capture_output=True, text=True, timeout=180)
                    reply = ""
                    if os.path.exists(out_path):
                        with open(out_path, "r", encoding="utf-8") as f:
                            reply = f.read().strip()
                    if not reply:
                        reply = (
                            cp.stdout.strip()
                            if cp.returncode == 0
                            else f"Codex 执行失败：{(cp.stderr or cp.stdout)[:240]}"
                        )
                    siri.resolve(req_id, reply or "已完成。")
                finally:
                    try:
                        os.unlink(out_path)
                    except OSError:
                        pass
        except Exception as exc:
            siri.resolve(req_id, f"任务执行异常：{exc}")

    threading.Thread(target=worker, daemon=True).start()


def build_qwen_responses_payload(reply_text: str, model: str = "qwen-plus", req_id: str = "") -> Dict[str, Any]:
    """Build an OpenAI/Qwen Responses API JSON response object compatible with iOS Siri/Qwen."""
    resp_id = f"resp_iua_{req_id or secrets.token_hex(6)}"
    msg_id = f"msg_iua_{req_id or secrets.token_hex(6)}"
    now_ts = int(time.time())
    return {
        "id": resp_id,
        "object": "response",
        "created_at": now_ts,
        "status": "completed",
        "model": model,
        "output": [
            {
                "id": msg_id,
                "type": "message",
                "status": "completed",
                "role": "assistant",
                "content": [
                    {
                        "type": "output_text",
                        "text": reply_text,
                        "annotations": [],
                    }
                ],
            }
        ],
        "output_text": reply_text,
        "choices": [
            {
                "index": 0,
                "message": {"role": "assistant", "content": reply_text},
                "finish_reason": "stop",
            }
        ],
    }


def build_qwen_responses_sse(reply_text: str, model: str = "qwen-plus", req_id: str = "") -> str:
    """Build a complete Responses API SSE stream (`text/event-stream`) for streaming Siri/Qwen clients."""
    resp_obj = build_qwen_responses_payload(reply_text, model=model, req_id=req_id)
    resp_id = resp_obj["id"]
    msg_id = resp_obj["output"][0]["id"]
    now_ts = resp_obj["created_at"]

    in_progress = {
        "id": resp_id,
        "object": "response",
        "created_at": now_ts,
        "status": "in_progress",
        "model": model,
        "output": [],
    }
    events = [
        ("response.created", {"type": "response.created", "sequence_number": 0, "response": in_progress}),
        ("response.in_progress", {"type": "response.in_progress", "sequence_number": 1, "response": in_progress}),
        (
            "response.output_item.added",
            {
                "type": "response.output_item.added",
                "sequence_number": 2,
                "output_index": 0,
                "item": {"id": msg_id, "type": "message", "status": "in_progress", "role": "assistant", "content": []},
            },
        ),
        (
            "response.content_part.added",
            {
                "type": "response.content_part.added",
                "sequence_number": 3,
                "item_id": msg_id,
                "output_index": 0,
                "content_index": 0,
                "part": {"type": "output_text", "text": "", "annotations": []},
            },
        ),
        (
            "response.output_text.delta",
            {
                "type": "response.output_text.delta",
                "sequence_number": 4,
                "item_id": msg_id,
                "output_index": 0,
                "content_index": 0,
                "delta": reply_text,
            },
        ),
        (
            "response.output_text.done",
            {
                "type": "response.output_text.done",
                "sequence_number": 5,
                "item_id": msg_id,
                "output_index": 0,
                "content_index": 0,
                "text": reply_text,
            },
        ),
        (
            "response.content_part.done",
            {
                "type": "response.content_part.done",
                "sequence_number": 6,
                "item_id": msg_id,
                "output_index": 0,
                "content_index": 0,
                "part": {"type": "output_text", "text": reply_text, "annotations": []},
            },
        ),
        (
            "response.output_item.done",
            {
                "type": "response.output_item.done",
                "sequence_number": 7,
                "output_index": 0,
                "item": resp_obj["output"][0],
            },
        ),
        ("response.completed", {"type": "response.completed", "sequence_number": 8, "response": resp_obj}),
    ]
    chunks = []
    for ev_name, payload in events:
        chunks.append(f"event: {ev_name}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n")
    return "".join(chunks)


def start_siri_http_server(
    listen_addr: str,
    siri: SiriBridgeState,
    siri_backend: str,
    sync_timeout: float,
    token: str,
    backend_args: List[str],
    coord: Optional[AgentCoordinationState] = None,
) -> http.server.ThreadingHTTPServer:
    host, port_str = listen_addr.rsplit(":", 1)
    port = int(port_str)
    normalized_host = host.strip().strip("[]").lower()
    is_loopback = normalized_host in ("127.0.0.1", "localhost", "::1")
    token = (token or "").strip()
    if not is_loopback and not token:
        raise ValueError(
            "Refusing to bind Siri HTTP listener on non-loopback address without IUA_SIRI_TOKEN"
        )
    self_script = os.path.abspath(__file__)
    coord_state = coord or AgentCoordinationState()
    resident_codex_ref: List[Optional[ResidentCodexSession]] = [None]

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:
            return

        def _send_json(self, code: int, payload: Dict[str, Any]) -> None:
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _send_text(self, code: int, text: str, content_type: str) -> None:
            raw = text.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _authorized(self) -> bool:
            if not token:
                return is_loopback
            auth = self.headers.get("Authorization", "")
            return hmac.compare_digest(auth, f"Bearer {token}")

        def do_GET(self) -> None:
            path_only = self.path.split("?", 1)[0]
            if not self._authorized():
                self._send_json(401, {"error": "unauthorized"})
                return
            if path_only.startswith("/siri/status/"):
                req_id = path_only.split("/siri/status/", 1)[1].strip("/")
                self._send_json(200, siri.get_status(req_id))
                return
            if path_only == "/agent/state":
                self._send_json(200, coord_state.snapshot())
                return
            if path_only == "/agent/events":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                sub = coord_state.subscribe()
                try:
                    while True:
                        try:
                            ev_name, payload = sub.get(timeout=15.0)
                            chunk = f"event: {ev_name}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n"
                            self.wfile.write(chunk.encode("utf-8"))
                            self.wfile.flush()
                        except queue.Empty:
                            self.wfile.write(b": keepalive\n\n")
                            self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError, OSError):
                    pass
                finally:
                    coord_state.unsubscribe(sub)
                return
            if path_only == "/health":
                self._send_json(200, {"status": "ok", "backend": siri_backend})
                return
            self._send_json(404, {"error": "not_found"})

        def do_POST(self) -> None:
            path_only = self.path.split("?", 1)[0]
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(min(length, 512 * 1024))
            try:
                data = json.loads(body.decode("utf-8")) if body else {}
            except Exception:
                self._send_json(400, {"error": "invalid_json"})
                return

            # Approval resolution endpoint: accepts Bearer token OR a valid active 96-bit single-use approval_id
            # (allows Dynamic Island LiveActivityIntent buttons to authorize on Personal Teams without App Group Keychain).
            if path_only.startswith("/agent/approval"):
                approval_id = ""
                if path_only.startswith("/agent/approval/"):
                    approval_id = path_only.split("/agent/approval/", 1)[1].strip("/")
                if not approval_id:
                    approval_id = str(data.get("approval_id") or "").strip()
                if not self._authorized():
                    if not (approval_id and len(approval_id) >= 16 and coord_state.has_pending_approval(approval_id)):
                        self._send_json(401, {"error": "unauthorized"})
                        return
                decision = str(data.get("decision") or "").strip().lower()
                note = str(data.get("note") or "")
                ok = coord_state.resolve_approval(approval_id, decision, note=note)
                if not ok:
                    self._send_json(404, {"error": "approval_not_found_or_invalid"})
                    return
                if os.environ.get("IUA_SIRI_DEBUG") == "1":
                    sys.stderr.write(f"[iua-mcp] approval resolved id={approval_id} decision={decision}\n")
                    sys.stderr.flush()
                self._send_json(200, {"ok": True, "approval_id": approval_id, "decision": decision})
                return

            if not self._authorized():
                self._send_json(401, {"error": "unauthorized"})
                return

            if path_only == "/agent/plan":
                plan = coord_state.update_plan(
                    goal=str(data.get("goal") or ""),
                    steps=[str(s) for s in (data.get("steps") or [])],
                    current_index=int(data.get("current_index", 0)),
                    status=str(data.get("status") or "running"),
                )
                if os.environ.get("IUA_SIRI_DEBUG") == "1":
                    sys.stderr.write(
                        f"[iua-mcp] plan updated goal={plan['goal']!r} step={plan['current_index']}/{len(plan['steps'])} status={plan['status']}\n"
                    )
                    sys.stderr.flush()
                self._send_json(200, plan)
                return

            if path_only == "/agent/request-approval":
                res = coord_state.request_approval(
                    action=str(data.get("action") or ""),
                    detail=str(data.get("detail") or ""),
                    risk=str(data.get("risk") or "high"),
                    timeout_seconds=float(data.get("timeout_seconds", 60.0)),
                )
                self._send_json(200, res)
                return

            # Support wrapped raw request ({url, accept, raw_body})
            raw_inner = data.get("raw_body")
            inner_data = data
            if isinstance(raw_inner, str) and raw_inner.strip():
                try:
                    parsed_inner = json.loads(raw_inner)
                    if isinstance(parsed_inner, dict):
                        inner_data = parsed_inner
                except Exception:
                    pass

            prompt = extract_prompt_from_payload(inner_data)
            if not prompt and inner_data is not data:
                prompt = extract_prompt_from_payload(data)
            want_stream = bool(inner_data.get("stream")) or (
                "text/event-stream" in str(data.get("accept") or self.headers.get("Accept") or "").lower()
            )
            model_name = str(inner_data.get("model") or "qwen-plus")

            if os.environ.get("IUA_SIRI_DEBUG") == "1":
                req_url = str(data.get("url") or self.path)
                sys.stderr.write(
                    f"[iua-mcp] siri POST url={req_url} keys={sorted(inner_data.keys())} "
                    f"stream={want_stream} accept={str(data.get('accept') or '')!r} prompt_len={len(prompt)}\n"
                )
                sys.stderr.flush()
            if self.path == "/siri-observe":
                self._send_json(200, {"observed": True})
                return
            if not prompt:
                self._send_json(400, {"error": "empty_prompt"})
                return

            req_id, ev = siri.create_request(prompt)
            if siri_backend in ("claude", "codex", "codex-resident", "echo"):
                run_cli_agent_async(
                    siri,
                    req_id,
                    prompt,
                    siri_backend,
                    self_script,
                    backend_args,
                    resident_codex=resident_codex_ref[0],
                )

            if ev.wait(timeout=sync_timeout):
                st = siri.get_status(req_id)
                reply_text = st["reply"]
                code = 200
                status_str = "completed"
            else:
                reply_text = f"已转交电脑后台执行（任务 {req_id}），完成后可再次询问结果。"
                code = 202
                status_str = "accepted_background"

            if os.environ.get("IUA_SIRI_DEBUG") == "1":
                sys.stderr.write(
                    f"[iua-mcp] siri REPLY req_id={req_id} status={status_str} stream={want_stream} reply={reply_text}\n"
                )
                sys.stderr.flush()

            self._send_json(
                code,
                {
                    "request_id": req_id,
                    "status": status_str,
                    "reply": reply_text,
                    "want_stream": want_stream,
                    "qwen_json": build_qwen_responses_payload(reply_text, model=model_name, req_id=req_id),
                    "qwen_sse": build_qwen_responses_sse(reply_text, model=model_name, req_id=req_id),
                },
            )

    server = http.server.ThreadingHTTPServer((host, port), Handler)
    bound_port = server.server_address[1]
    if siri_backend == "codex-resident":
        rc = ResidentCodexSession(
            self_script,
            backend_args,
            coord_url=f"http://127.0.0.1:{bound_port}",
            coord_token=token,
        )
        resident_codex_ref[0] = rc

        def _warm() -> None:
            try:
                rc._ensure_ready()
                if os.environ.get("IUA_SIRI_DEBUG") == "1":
                    sys.stderr.write("[iua-mcp] resident codex app-server WARM & READY\n")
                    sys.stderr.flush()
            except Exception as exc:
                sys.stderr.write(f"[iua-mcp] resident codex warmup err: {exc}\n")
                sys.stderr.flush()

        threading.Thread(target=_warm, daemon=True).start()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def main() -> None:
    parser = argparse.ArgumentParser(description="TapSeek single-component MCP server + optional Siri HTTP listener")
    parser.add_argument("--backend", choices=["coredevice", "idevice", "http", "mock"], default="coredevice")
    parser.add_argument("--coredevice-bin", default=DEFAULT_COREDEVICE_MAC)
    parser.add_argument("--idevice-bin", default=DEFAULT_IDEVICE_TOOLS)
    parser.add_argument("--pairing-file", default=DEFAULT_PAIRING_FILE)
    parser.add_argument("--host-ip", default=os.environ.get("IUA_DEVICE_HOST", ""))
    parser.add_argument("--rp-port", type=int, default=49152)
    parser.add_argument("--udid", default=os.environ.get("IUA_DEVICE_UDID", ""))
    parser.add_argument("--http-url", default=os.environ.get("IUA_HTTP_URL", ""))
    parser.add_argument("--coord-url", default=os.environ.get("IUA_COORD_URL", ""))
    parser.add_argument("--siri-listen", default="", help="Optional host:port to accept Siri HTTP callback requests")
    parser.add_argument(
        "--siri-backend",
        choices=["channel", "claude", "codex", "codex-resident", "echo"],
        default="channel",
    )
    parser.add_argument("--sync-timeout", type=float, default=6.0)
    parser.add_argument("--no-stdio", action="store_true", help="Run only the Siri HTTP listener (headless mode)")
    args = parser.parse_args()

    if args.backend == "mock":
        backend: DeviceBackend = MockDeviceBackend()
        child_backend_args = ["--backend", "mock"]
    elif args.backend == "http":
        backend = HttpDeviceBackend(args.http_url, token=os.environ.get("IUA_HTTP_TOKEN", ""))
        child_backend_args = ["--backend", "http", "--http-url", args.http_url]
    elif args.backend == "coredevice":
        backend = CoreDeviceMacBackend(
            binary=args.coredevice_bin,
            host_ip=args.host_ip,
            rp_port=args.rp_port,
            pairing_file=args.pairing_file,
        )
        child_backend_args = [
            "--backend",
            "coredevice",
            "--coredevice-bin",
            args.coredevice_bin,
            "--pairing-file",
            args.pairing_file,
            "--host-ip",
            args.host_ip,
            "--rp-port",
            str(args.rp_port),
        ]
    else:
        backend = IdeviceCliBackend(
            binary=args.idevice_bin,
            pairing_file=args.pairing_file,
            host_ip=args.host_ip or None,
            udid=args.udid or None,
        )
        child_backend_args = [
            "--backend",
            "idevice",
            "--idevice-bin",
            args.idevice_bin,
            "--pairing-file",
            args.pairing_file,
        ]
        if args.host_ip:
            child_backend_args += ["--host-ip", args.host_ip]
        if args.udid:
            child_backend_args += ["--udid", args.udid]

    server_ref: List[Optional[IUAMcpServer]] = [None]

    def notify(payload: Dict[str, Any]) -> None:
        if server_ref[0] is not None and not args.no_stdio:
            server_ref[0].write_message(payload)

    siri_state = SiriBridgeState(notify_fn=notify)
    coord_state = AgentCoordinationState()
    mcp_server = IUAMcpServer(
        backend,
        siri_state,
        coord=coord_state,
        coord_url=args.coord_url,
        coord_token=os.environ.get("IUA_COORD_TOKEN") or os.environ.get("IUA_SIRI_TOKEN", ""),
    )
    server_ref[0] = mcp_server

    http_srv = None
    if args.siri_listen:
        http_srv = start_siri_http_server(
            listen_addr=args.siri_listen,
            siri=siri_state,
            siri_backend=args.siri_backend,
            sync_timeout=args.sync_timeout,
            token=os.environ.get("IUA_SIRI_TOKEN", ""),
            backend_args=child_backend_args,
            coord=coord_state,
        )

    if args.no_stdio:
        try:
            while True:
                time.sleep(1)
        except KeyboardInterrupt:
            pass
        finally:
            if http_srv:
                http_srv.shutdown()
        return

    try:
        for raw_line in sys.stdin:
            line = raw_line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except Exception:
                continue
            reply = mcp_server.handle_message(msg)
            if reply is not None:
                mcp_server.write_message(reply)
    finally:
        if http_srv:
            http_srv.shutdown()


if __name__ == "__main__":
    main()
