#!/usr/bin/env python3.13
"""Mock Atelier server (stdlib only) implementing SPEC.md for UI development.

    python3.13 app/dev/mock_server.py [--port 7862] [--dir /tmp/atelier-mock] [--speed 1.0] [--api 2]

Behaviour:
  * A few fake models: two downloaded, two not (plus one "custom").
  * Jobs walk through downloading -> loading -> generating (steps) -> decoding.
  * Writes real procedural PNGs (zlib) + JSON sidecars into --dir.
  * A prompt containing the word "fail" ends in an error (to exercise error cards).
  * Seeds the image dir with a few past images so Recents isn't empty.
  * API 2: restyle/edit with `mode`/`images`/`strength`; inputs are copied to
    <dir>/Inputs/<job>-<n>.<ext>; `--api 1` hides all API 2 fields (old-server compatibility).
  * API 3 (default): Brand Kit — /vectorize writes a blocky-but-real SVG next to the PNG, /palette
    returns the dominant colours of the opaque pixels, /brandkit writes a kit folder under
    <dir>/Brands/<Name>/<timestamp>/ with a real preview.png contact sheet. `--api 2` hides them.
    (PNGs are read via `sips` downscaling + a tiny stdlib PNG decoder.)
"""

import argparse
import json
import math
import os
import random
import re
import shutil
import struct
import subprocess
import tempfile
import threading
import time
import uuid
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

MODELS = [
    {"id": "z-image-turbo", "name": "Z-Image Turbo", "family": "Z-Image",
     "description": "Fast 6B model, great photorealism & text. 8–9 steps.",
     "source": "catalog", "downloaded": True, "download_gb": 31.0,
     "default_steps": 9, "default_quantize": 8, "default_guidance": None,
     "supports_negative_prompt": False, "supports_restyle": True},
    {"id": "qwen-image-2.1-turbo", "name": "Qwen-Image 2.1 Turbo", "family": "Qwen-Image",
     "description": "Qwen-Image 2.1, distilled. Generates, restyles and edits with instructions.",
     "source": "catalog", "downloaded": True, "download_gb": 38.0,
     "default_steps": 8, "default_quantize": 4, "default_guidance": None,
     "supports_negative_prompt": True, "supports_restyle": True, "supports_edit": True,
     "max_edit_images": 3},
    {"id": "krea-2-turbo", "name": "Krea 2 Turbo", "family": "Krea",
     "description": "Aesthetic-focused distilled model. Great for restyles.",
     "source": "catalog", "downloaded": True, "download_gb": 24.0,
     "default_steps": 6, "default_quantize": 8, "default_guidance": None,
     "supports_negative_prompt": False, "supports_restyle": True},
    {"id": "qwen-image", "name": "Qwen-Image", "family": "Qwen-Image",
     "description": "20B model with excellent prompt following and typography.",
     "source": "catalog", "downloaded": False, "download_gb": 57.7,
     "default_steps": 20, "default_quantize": 4, "default_guidance": 4.0,
     "supports_negative_prompt": True, "supports_restyle": True},
    {"id": "flux2-dev", "name": "FLUX.2 [dev]", "family": "FLUX.2",
     "description": "32B flagship. Highest quality, slowest. ~28 steps.",
     "source": "catalog", "downloaded": False, "download_gb": 64.4,
     "default_steps": 28, "default_quantize": 4, "default_guidance": 4.0,
     "supports_negative_prompt": False},
    {"id": "flux2-klein", "name": "FLUX.2 [klein] 4B", "family": "FLUX.2",
     "description": "Small distilled FLUX.2. Quick drafts in 4 steps.",
     "source": "catalog", "downloaded": True, "download_gb": 8.2,
     "default_steps": 4, "default_quantize": 8, "default_guidance": None,
     "supports_negative_prompt": False},
    {"id": "custom/z-image-turbo-logo", "name": "Z-Image Turbo · Logo", "family": "Custom",
     "description": "Logo marks, emblems and wordmarks on plain backgrounds (Redmond LoRA). Trigger: Logo, logoredmaf.",
     "source": "custom", "downloaded": True, "download_gb": None, "base_model": "z-image-turbo",
     "default_steps": 9, "default_quantize": 8, "default_guidance": None,
     "supports_negative_prompt": False, "supports_restyle": True},
    {"id": "custom/z-image-turbo-icons", "name": "Z-Image Turbo · App Icons", "family": "Custom",
     "description": "Polished app-icon art (Redmond LoRA). Trigger: ICREDM, ICONS.",
     "source": "custom", "downloaded": True, "download_gb": None, "base_model": "z-image-turbo",
     "default_steps": 9, "default_quantize": 8, "default_guidance": None,
     "supports_negative_prompt": False, "supports_restyle": True},
    {"id": "custom/my-qwen-finetune", "name": "My Qwen finetune", "family": "Custom",
     "description": "User model from Models/custom/my-qwen-finetune.",
     "source": "custom", "downloaded": True, "download_gb": None,
     "default_steps": 20, "default_quantize": 4, "default_guidance": 4.0,
     "supports_negative_prompt": True},
]

LOCK = threading.RLock()
STATE = {"state": "idle", "loaded_model": None}
JOBS: dict[str, dict] = {}
QUEUE: list[str] = []
QUEUE_CV = threading.Condition(LOCK)
CANCEL: set[str] = set()
ARGS = None
API2_MODEL_KEYS = ("supports_restyle", "supports_edit", "max_edit_images")
API2_JOB_KEYS = ("mode", "inputs", "strength")


# ---------------------------------------------------------------- PNG drawing

def _hsv(h, s, v):
    i = int(h * 6) % 6
    f = h * 6 - int(h * 6)
    p, q, t = v * (1 - s), v * (1 - f * s), v * (1 - (1 - f) * s)
    r, g, b = [(v, t, p), (q, v, p), (p, v, t), (p, q, v), (t, p, v), (v, p, q)][i]
    return int(r * 255), int(g * 255), int(b * 255)


def make_png(width: int, height: int, seed: int) -> bytes:
    """Diagonal two-tone gradient + sun disc + rolling hills. Fast enough in pure Python."""
    rnd = random.Random(seed)
    hue = rnd.random()
    top = _hsv(hue, 0.35 + rnd.random() * 0.3, 0.95)
    bottom = _hsv((hue + 0.08 + rnd.random() * 0.15) % 1, 0.55 + rnd.random() * 0.3, 0.75)
    hill_a = _hsv((hue + 0.5) % 1, 0.35, 0.45)
    hill_b = _hsv((hue + 0.55) % 1, 0.4, 0.3)
    sun = _hsv((hue + 0.05) % 1, 0.15, 1.0)
    span = width + height
    table = bytearray()
    for i in range(span):
        t = i / span
        table += bytes(int(top[k] + (bottom[k] - top[k]) * t) for k in range(3))
    cx, cy = width * (0.25 + rnd.random() * 0.5), height * (0.2 + rnd.random() * 0.25)
    rad = min(width, height) * (0.08 + rnd.random() * 0.07)
    ph1, ph2 = rnd.random() * 6.28, rnd.random() * 6.28
    hill1 = [int(height * (0.62 + 0.06 * math.sin(x / width * 5 + ph1))) for x in range(width)]
    hill2 = [int(height * (0.78 + 0.05 * math.sin(x / width * 8 + ph2))) for x in range(width)]
    c_a, c_b, c_sun = bytes(hill_a), bytes(hill_b), bytes(sun)
    raw = bytearray()
    for y in range(height):
        row = bytearray(table[y * 3:(y + width) * 3])
        dy = y - cy
        if abs(dy) < rad:
            half = math.sqrt(rad * rad - dy * dy)
            x0, x1 = max(0, int(cx - half)), min(width, int(cx + half))
            row[x0 * 3:x1 * 3] = c_sun * (x1 - x0)
        # hills: find spans where y is below the curve (curves are smooth -> few runs)
        for curve, col in ((hill1, c_a), (hill2, c_b)):
            x = 0
            while x < width:
                if y >= curve[x]:
                    s = x
                    while x < width and y >= curve[x]:
                        x += 1
                    row[s * 3:x * 3] = col * (x - s)
                else:
                    x += 1
        raw += b"\x00" + row

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
            + chunk(b"IEND", b""))


def encode_png(width, height, rgba: bytes | bytearray) -> bytes:
    """RGBA8 rows (no filter bytes) -> PNG."""
    raw = bytearray()
    stride = width * 4
    for y in range(height):
        raw += b"\x00" + rgba[y * stride:(y + 1) * stride]

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
            + chunk(b"IEND", b""))


def decode_png(data: bytes):
    """(w, h, RGBA bytes) for 8-bit RGB/RGBA/grey non-interlaced PNGs, else None."""
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos, idat, hdr = 8, bytearray(), None
    while pos < len(data):
        n, tag = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + n]
        if tag == b"IHDR":
            hdr = struct.unpack(">IIBBBBB", body)
        elif tag == b"IDAT":
            idat += body
        pos += 12 + n
    if not hdr:
        return None
    w, h, depth, ctype, _, _, interlace = hdr
    chans = {0: 1, 2: 3, 4: 2, 6: 4}.get(ctype)
    if depth != 8 or interlace or not chans:
        return None
    raw = zlib.decompress(bytes(idat))
    stride = w * chans
    out = bytearray(w * h * 4)
    prev = bytearray(stride)
    i = 0
    for y in range(h):
        f = raw[i]; line = bytearray(raw[i + 1:i + 1 + stride]); i += 1 + stride
        for x in range(stride):
            a = line[x - chans] if x >= chans else 0
            b = prev[x]
            c = prev[x - chans] if x >= chans else 0
            if f == 1: line[x] = (line[x] + a) & 255
            elif f == 2: line[x] = (line[x] + b) & 255
            elif f == 3: line[x] = (line[x] + ((a + b) >> 1)) & 255
            elif f == 4:
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        for x in range(w):
            px = line[x * chans:(x + 1) * chans]
            if chans == 1: r = g = bl = px[0]; al = 255
            elif chans == 2: r = g = bl = px[0]; al = px[1]
            elif chans == 3: r, g, bl = px; al = 255
            else: r, g, bl, al = px
            o = (y * w + x) * 4
            out[o:o + 4] = bytes((r, g, bl, al))
        prev = line
    return w, h, out


def load_small(path, size):
    """The image scaled to fit `size` px (via sips), decoded to (w, h, RGBA) — or None."""
    fd, tmp = tempfile.mkstemp(suffix=".png")
    os.close(fd)
    try:
        subprocess.run(["sips", "-s", "format", "png", "-Z", str(size), path, "--out", tmp],
                       check=True, capture_output=True, timeout=20)
        with open(tmp, "rb") as f:
            return decode_png(f.read())
    except Exception:  # noqa: BLE001
        return None
    finally:
        os.unlink(tmp)


def hex_rgb(h):
    h = (h or "#000000").lstrip("#")
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4)) if len(h) == 6 else (0, 0, 0)


def dominant_colors(path, count):
    img = load_small(path, 96)
    if not img:
        return []
    w, h, px = img
    buckets = {}
    for i in range(0, len(px), 4):
        if px[i + 3] < 200:
            continue
        key = (px[i] >> 4, px[i + 1] >> 4, px[i + 2] >> 4)
        b = buckets.setdefault(key, [0, 0, 0, 0])
        b[0] += px[i]; b[1] += px[i + 1]; b[2] += px[i + 2]; b[3] += 1
    out = []
    for b in sorted(buckets.values(), key=lambda b: -b[3]):
        c = tuple(v // b[3] for v in b[:3])
        if all(sum(abs(c[k] - o[k]) for k in range(3)) > 60 for o in out):
            out.append(c)
        if len(out) >= count:
            break
    return ["#%02X%02X%02X" % c for c in out]


def compose_tile(mark, size, bg, padding, tint=False, radius=0.2237):
    """RGBA tile: `mark` (w, h, rgba) fitted inside `padding` on a rounded square of colour `bg`."""
    mw, mh, mpx = mark
    inner = max(1, int(size * (1 - 2 * padding)))
    scale = inner / max(mw, mh)
    dw, dh = max(1, int(mw * scale)), max(1, int(mh * scale))
    ox, oy = (size - dw) // 2, (size - dh) // 2
    r = size * radius
    out = bytearray(size * size * 4)
    for y in range(size):
        for x in range(size):
            # rounded-corner coverage
            cx = min(max(x + 0.5, r), size - r); cy = min(max(y + 0.5, r), size - r)
            d = math.hypot(x + 0.5 - cx, y + 0.5 - cy)
            cover = max(0.0, min(1.0, r - d + 0.5))
            if cover <= 0:
                continue
            col = list(bg)
            if ox <= x < ox + dw and oy <= y < oy + dh:
                sx = min(mw - 1, int((x - ox) / scale)); sy = min(mh - 1, int((y - oy) / scale))
                i = (sy * mw + sx) * 4
                a = mpx[i + 3] / 255
                src = mpx[i:i + 3]
                if tint:
                    g = int(0.3 * src[0] + 0.59 * src[1] + 0.11 * src[2]); src = (g, g, g)
                col = [int(src[k] * a + col[k] * (1 - a)) for k in range(3)]
            o = (y * size + x) * 4
            out[o:o + 4] = bytes((*col, int(255 * cover)))
    return out


def blit(dst, dw, tile, tw, th, x0, y0):
    for y in range(th):
        for x in range(tw):
            i = (y * tw + x) * 4
            a = tile[i + 3] / 255
            if a <= 0:
                continue
            o = ((y0 + y) * dw + x0 + x) * 4
            for k in range(3):
                dst[o + k] = int(tile[i + k] * a + dst[o + k] * (1 - a))


def write_svg(path, preset):
    img = load_small(path, 48 if preset == "logo" else 96)
    out = os.path.splitext(path)[0] + ".svg"
    parts = []
    if img:
        w, h, px = img
        for y in range(h):
            for x in range(w):
                i = (y * w + x) * 4
                if px[i + 3] < 128:
                    continue
                q = 64 if preset == "logo" else 16  # fewer colours for "logo"
                c = tuple(min(255, (px[i + k] // q) * q + q // 2) for k in range(3))
                parts.append(f'<rect x="{x}" y="{y}" width="1.02" height="1.02" fill="#%02X%02X%02X"/>' % c)
    else:
        w = h = 48
    svg = (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="1024" height="1024">'
           + "".join(parts) + "</svg>\n")
    with open(out, "w") as f:
        f.write(svg)
    return out, len(svg.encode())


def make_brand_kit(b):
    name = (b.get("name") or "").strip()
    mark_path = b.get("mark") or ""
    if not name:
        raise ValueError("name is required")
    if not os.path.isabs(mark_path) or not os.path.isfile(mark_path):
        raise ValueError(f"can't read mark {mark_path}")
    padding = float(b.get("padding") if b.get("padding") is not None else 0.18)
    if not 0 <= padding <= 0.4:
        raise ValueError("padding must be between 0 and 0.4")
    bg, dark = hex_rgb(b.get("background")), hex_rgb(b.get("dark_background"))
    mark = load_small(mark_path, 256)
    if not mark:
        raise ValueError("mark must be a PNG")
    root = os.path.join(brands_dir(), re.sub(r"[/:]", "-", name), time.strftime("%Y%m%d-%H%M%S"))
    files = []

    def put(rel, data, mode="wb"):
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, mode) as f:
            f.write(data)
        files.append(p)

    time.sleep(1.2 * ARGS.speed)  # the real server takes a few seconds
    with open(mark_path, "rb") as f:
        put("mark/mark.png", f.read())
    svg, _ = write_svg(mark_path, "logo")
    with open(svg) as f:
        put("mark/mark.svg", f.read(), "w")
    os.unlink(svg)
    T = 240
    light = compose_tile(mark, T, bg, padding)
    darkt = compose_tile(mark, T, dark, padding)
    tinted = compose_tile(mark, T, (17, 17, 17), padding, tint=True)
    put("mark/mark-white.png", encode_png(T, T, compose_tile(mark, T, (255, 255, 255), padding, radius=0)))
    put("mark/mark-black.png", encode_png(T, T, compose_tile(mark, T, (0, 0, 0), padding, radius=0)))
    for fn, tile in (("AppIcon-1024.png", light), ("AppIcon-1024-dark.png", darkt), ("AppIcon-1024-tinted.png", tinted)):
        put(f"ios/AppIcon.appiconset/{fn}", encode_png(T, T, tile))
    put("ios/AppIcon.appiconset/Contents.json", json.dumps({"images": [
        {"filename": "AppIcon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"},
        {"appearances": [{"appearance": "luminosity", "value": "dark"}], "filename": "AppIcon-1024-dark.png",
         "idiom": "universal", "platform": "ios", "size": "1024x1024"},
        {"appearances": [{"appearance": "luminosity", "value": "tinted"}], "filename": "AppIcon-1024-tinted.png",
         "idiom": "universal", "platform": "ios", "size": "1024x1024"}],
        "info": {"author": "atelier", "version": 1}}, indent=2), "w")
    put("ios/layers/icon-foreground.png", encode_png(T, T, compose_tile(mark, T, (0, 0, 0), padding, radius=0)))
    put("ios/layers/icon-background.png", encode_png(16, 16, bytes((*bg, 255)) * 256))
    for fn, sz in (("favicon-32.png", 32), ("apple-touch-icon.png", 180), ("icon-192.png", 192), ("icon-512.png", 240),
                   ("icon-maskable-192.png", 192), ("icon-maskable-512.png", 240)):
        put(f"web/{fn}", encode_png(sz, sz, compose_tile(mark, sz, bg, padding, radius=0 if "maskable" in fn else 0.2)))
    put("web/favicon.ico", b"\x00\x00\x01\x00")
    put("web/og-image.png", encode_png(16, 16, bytes((*bg, 255)) * 256))
    put("web/manifest-icons.json", json.dumps([{"src": "icon-192.png", "sizes": "192x192", "type": "image/png"},
                                                {"src": "icon-512.png", "sizes": "512x512", "type": "image/png"}]), "w")
    side = os.path.splitext(mark_path)[0] + ".json"
    src = {}
    if os.path.exists(side):
        with open(side) as f:
            src = {k: v for k, v in json.load(f).items() if k in ("prompt", "model", "seed")}
    put("brand.json", json.dumps({"name": name, "background": b.get("background"),
                                  "dark_background": b.get("dark_background"), "palette": b.get("palette"),
                                  "padding": padding, "source": src, "files": []}, indent=2), "w")
    # preview.png: icons light / dark / tinted, favicon sizes, mark on light and dark.
    W, H = 1200, 720
    sheet = bytearray(bytes((250, 249, 245, 255)) * (W * H))
    for i, tile in enumerate((light, darkt, tinted)):
        blit(sheet, W, tile, T, T, 80 + i * (T + 60), 80)
    x = 80 + 3 * (T + 60)
    for sz in (64, 32, 16):
        blit(sheet, W, compose_tile(mark, sz, bg, padding * 0.6), sz, sz, x, 80 + T - sz)
        x += sz + 24
    for i, col in enumerate(((255, 255, 255), dark)):
        strip = compose_tile(mark, 300, col, 0.1, radius=0.06)
        blit(sheet, W, strip, 300, 300, 80 + i * 360, 380)
    preview = os.path.join(root, "preview.png")
    with open(preview, "wb") as f:
        f.write(encode_png(W, H, sheet))
    files.append(preview)
    return {"dir": root, "files": files, "preview": preview}


def slugify(text: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
    return s[:40].strip("-") or "image"


def image_size(path):
    """(w, h) from a PNG or JPEG header, else None."""
    try:
        with open(path, "rb") as f:
            head = f.read(64 * 1024)
    except OSError:
        return None
    if head[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack(">II", head[16:24])
    if head[:2] == b"\xff\xd8":
        i = 2
        while i + 9 < len(head):
            if head[i] != 0xFF:
                i += 1
                continue
            marker = head[i + 1]
            seg = struct.unpack(">H", head[i + 2:i + 4])[0]
            if marker in (0xC0, 0xC1, 0xC2):
                h, w = struct.unpack(">HH", head[i + 5:i + 9])
                return w, h
            i += 2 + seg
    return None


def matched_size(w, h):
    r = w / h
    hh = math.sqrt(1024 * 1024 / r)
    return (max(128, min(2048, round(hh * r / 16) * 16)), max(128, min(2048, round(hh / 16) * 16)))


def write_image(prompt, model, seed, width, height, steps, negative, duration, extra=None):
    ts = time.strftime("%Y%m%d-%H%M%S")
    base = f"{ts}-{slugify(prompt)}-{seed}"
    path = os.path.join(ARGS.dir, base + ".png")
    n = 1
    while os.path.exists(path):
        path = os.path.join(ARGS.dir, f"{base}-{n}.png")
        n += 1
    with open(path, "wb") as f:
        f.write(make_png(width, height, seed))
    side = {"path": path, "prompt": prompt, "negative_prompt": negative, "model": model["id"],
            "model_name": model["name"], "seed": seed, "width": width, "height": height,
            "steps": steps, "guidance": model["default_guidance"],
            "quantize": model["default_quantize"], "created": time.time(), "duration_s": duration}
    if ARGS.api >= 2:
        side |= extra or {"mode": "generate", "inputs": None, "strength": None}
    with open(path[:-4] + ".json", "w") as f:
        json.dump(side, f, indent=2)
    return {"path": path, "seed": seed, "width": width, "height": height}


# ---------------------------------------------------------------- worker

def model_by_id(mid):
    return next((m for m in MODELS if m["id"] == mid), None)


def sleep_or_cancel(job_id, seconds):
    end = time.time() + seconds * ARGS.speed
    while time.time() < end:
        if job_id in CANCEL:
            return False
        time.sleep(0.05)
    return job_id not in CANCEL


def run_job(job):
    jid = job["id"]
    model = model_by_id(job["model"])
    with LOCK:
        job["started"] = time.time()
    try:
        if not model["downloaded"]:
            with LOCK:
                job["status"] = "downloading"; job["download_progress"] = 0.0
                STATE["state"] = "downloading"
            for i in range(1, 41):
                if not sleep_or_cancel(jid, 0.1):
                    raise InterruptedError
                with LOCK:
                    job["download_progress"] = i / 40
            with LOCK:
                model["downloaded"] = True; job["download_progress"] = None
        if STATE["loaded_model"] != model["id"]:
            with LOCK:
                job["status"] = "loading"; STATE["state"] = "loading"; STATE["loaded_model"] = None
            if not sleep_or_cancel(jid, 2.0):
                raise InterruptedError
            with LOCK:
                STATE["loaded_model"] = model["id"]
        if "fail" in job["prompt"].lower():
            with LOCK:
                job["status"] = "generating"; STATE["state"] = "generating"; job["total_steps"] = job["steps"]
            sleep_or_cancel(jid, 0.8)
            raise RuntimeError("Metal ran out of memory while allocating 4.2 GB "
                               "(try a smaller size or a quantized model).")
        for idx in range(job["count"]):
            seed = job["seeds"][idx]
            t0 = time.time()
            with LOCK:
                job["status"] = "generating"; job["image_index"] = idx; job["step"] = 0
                job["total_steps"] = job["steps"]; STATE["state"] = "generating"
            for s in range(1, job["steps"] + 1):
                if not sleep_or_cancel(jid, 0.22):
                    raise InterruptedError
                with LOCK:
                    job["step"] = s
            with LOCK:
                job["status"] = "decoding"
            img = write_image(job["prompt"], model, seed, job["width"], job["height"], job["steps"],
                              job["negative_prompt"], round(time.time() - t0, 1),
                              {k: job[k] for k in API2_JOB_KEYS})
            with LOCK:
                job["images"].append(img)
        with LOCK:
            job["status"] = "done"
    except InterruptedError:
        with LOCK:
            job["status"] = "cancelled"
    except Exception as e:  # noqa: BLE001
        with LOCK:
            job["status"] = "error"; job["error"] = str(e)
    finally:
        with LOCK:
            job["finished"] = time.time()
            STATE["state"] = "idle"


def worker():
    while True:
        with QUEUE_CV:
            while not QUEUE:
                QUEUE_CV.wait()
            jid = QUEUE.pop(0)
            job = JOBS[jid]
            if jid in CANCEL or job["status"] == "cancelled":
                continue
        run_job(job)


# ---------------------------------------------------------------- http

def public_job(job):
    hidden = ("seeds", "steps", "negative_prompt") + (API2_JOB_KEYS if ARGS.api < 2 else ())
    return {k: v for k, v in job.items() if k not in hidden} | {"negative_prompt": job["negative_prompt"]}


def public_model(m):
    out = m | {"loaded": m["id"] == STATE["loaded_model"]}
    if ARGS.api >= 2:
        out = {"supports_restyle": False, "supports_edit": False, "max_edit_images": None} | out
    else:
        out = {k: v for k, v in out.items() if k not in API2_MODEL_KEYS}
    return out


def list_images(limit):
    out = []
    for name in os.listdir(ARGS.dir):
        p = os.path.join(ARGS.dir, name)
        if name.endswith(".json"):
            try:
                with open(p) as f:
                    out.append(json.load(f))
            except Exception:  # noqa: BLE001
                pass
        elif name.endswith(".png") and not os.path.exists(p[:-4] + ".json"):
            out.append({"path": p, "prompt": None, "model": None, "model_name": None,
                        "seed": None, "width": None, "height": None,
                        "created": os.path.getmtime(p)})
    out.sort(key=lambda r: r.get("created") or 0, reverse=True)
    return out[:limit]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *a):
        if not ARGS.quiet:
            super().log_message(fmt, *a)

    def send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/health":
            with LOCK:
                h = {"ok": True, "api": ARGS.api, "state": STATE["state"],
                     "loaded_model": STATE["loaded_model"], "queue": len(QUEUE),
                     "models_dir": os.path.join(ARGS.dir, "Models"), "images_dir": ARGS.dir}
                if ARGS.api >= 2:
                    h["inputs_dir"] = inputs_dir()
                if ARGS.api >= 3:
                    h["brands_dir"] = brands_dir()
                return self.send(200, h)
        if u.path == "/models":
            with LOCK:
                return self.send(200, [public_model(m) for m in MODELS])
        if u.path.startswith("/jobs/"):
            job = JOBS.get(u.path.split("/")[2])
            if not job:
                return self.send(404, {"error": "no such job"})
            with LOCK:
                return self.send(200, public_job(job))
        if u.path == "/images":
            limit = int(parse_qs(u.query).get("limit", ["50"])[0])
            return self.send(200, list_images(limit))
        self.send(404, {"error": "not found"})

    def do_POST(self):
        u = urlparse(self.path)
        if u.path == "/generate":
            try:
                b = self.body()
            except Exception:  # noqa: BLE001
                return self.send(400, {"error": "invalid JSON"})
            prompt = (b.get("prompt") or "").strip()
            if not prompt:
                return self.send(400, {"error": "prompt is required"})
            model = model_by_id(b.get("model") or "z-image-turbo")
            if not model:
                return self.send(400, {"error": f"unknown model {b.get('model')!r}"})
            count = int(b.get("count") or 1)
            if not 1 <= count <= 4:
                return self.send(400, {"error": "count must be 1-4"})
            jid = str(uuid.uuid4())
            mode = (b.get("mode") or "generate") if ARGS.api >= 2 else "generate"
            images = (b.get("images") or []) if mode != "generate" else []
            strength = None
            if mode not in ("generate", "restyle", "edit"):
                return self.send(400, {"error": f"unknown mode {mode!r}"})
            if mode == "restyle" and not model.get("supports_restyle"):
                return self.send(400, {"error": f"{model['name']} can't restyle images"})
            if mode == "edit" and not model.get("supports_edit"):
                return self.send(400, {"error": f"{model['name']} can't edit images — use Qwen-Image 2.1"})
            if mode != "generate":
                if not images:
                    return self.send(400, {"error": f"{mode} needs at least one image"})
                if mode == "restyle":
                    images = images[:1]
                    strength = min(0.95, max(0.05, float(b.get("strength") if b.get("strength") is not None else 0.6)))
                elif len(images) > model.get("max_edit_images", 1):
                    return self.send(400, {"error": f"{model['name']} edits at most {model['max_edit_images']} images"})
                for p in images:
                    if not os.path.isabs(p) or not os.access(p, os.R_OK) or not image_size(p):
                        return self.send(400, {"error": f"can't read image {p}"})
            first = image_size(images[0]) if images else None
            if b.get("width") is None and b.get("height") is None and first:
                w, h = matched_size(*first)
            else:
                w = max(256, round(int(b.get("width") or 1024) / 16) * 16)
                h = max(256, round(int(b.get("height") or 1024) / 16) * 16)
            os.makedirs(inputs_dir(), exist_ok=True)
            copies = []
            for n, p in enumerate(images):
                dst = os.path.join(inputs_dir(), f"{jid}-{n}{os.path.splitext(p)[1].lower() or '.png'}")
                shutil.copyfile(p, dst)
                copies.append(dst)
            seed = b.get("seed")
            seed = int(seed) if seed is not None else random.randint(0, 2**31 - 1)
            with QUEUE_CV:
                JOBS[jid] = {"id": jid, "status": "queued", "model": model["id"], "prompt": prompt,
                             "width": w, "height": h, "count": count, "image_index": 0, "step": 0,
                             "total_steps": int(b.get("steps") or model["default_steps"]),
                             "download_progress": None, "images": [], "error": None,
                             "created": time.time(), "started": None, "finished": None,
                             "seeds": [seed + i for i in range(count)],
                             "steps": int(b.get("steps") or model["default_steps"]),
                             "negative_prompt": b.get("negative_prompt"),
                             "mode": mode, "inputs": copies or None, "strength": strength}
                QUEUE.append(jid)
                QUEUE_CV.notify()
            return self.send(200, {"job_id": jid})
        if u.path.startswith("/jobs/") and u.path.endswith("/cancel"):
            jid = u.path.split("/")[2]
            with QUEUE_CV:
                job = JOBS.get(jid)
                if not job:
                    return self.send(404, {"error": "no such job"})
                CANCEL.add(jid)
                if jid in QUEUE:
                    QUEUE.remove(jid)
                    job["status"] = "cancelled"; job["finished"] = time.time()
            return self.send(200, {"ok": True})
        if ARGS.api >= 3 and u.path in ("/vectorize", "/palette", "/brandkit"):
            try:
                b = self.body()
            except Exception:  # noqa: BLE001
                return self.send(400, {"error": "invalid JSON"})
            if u.path == "/brandkit":
                try:
                    return self.send(200, make_brand_kit(b))
                except ValueError as e:
                    return self.send(400, {"error": str(e)})
            path = b.get("path") or ""
            if not os.path.isabs(path) or not os.path.isfile(path) or not image_size(path):
                return self.send(400, {"error": f"can't read image {path}"})
            if u.path == "/palette":
                return self.send(200, {"colors": dominant_colors(path, int(b.get("count") or 6))})
            preset = b.get("preset") or "logo"
            if preset not in ("logo", "detailed"):
                return self.send(400, {"error": f"unknown preset {preset!r}"})
            time.sleep(0.8 * ARGS.speed)
            svg, n = write_svg(path, preset)
            return self.send(200, {"svg": svg, "bytes": n})
        if u.path == "/unload":
            with LOCK:
                STATE["loaded_model"] = None
            return self.send(200, {"ok": True})
        if u.path == "/shutdown":
            self.send(200, {"ok": True})
            threading.Thread(target=lambda: (time.sleep(0.2), os._exit(0)), daemon=True).start()
            return
        self.send(404, {"error": "not found"})


def inputs_dir():
    return os.path.join(ARGS.dir, "Inputs")


def brands_dir():
    return os.path.join(ARGS.dir, "Brands")


def seed_images():
    if any(n.endswith(".png") for n in os.listdir(ARGS.dir)):
        return
    samples = [("Misty pine forest at dawn, volumetric light, 35mm film", "z-image-turbo", 1184, 896),
               ("A ceramic teapot on a linen tablecloth, soft window light, product shot", "flux2-klein", 1024, 1024),
               ("Portrait of an old fisherman, cinematic rim light, shallow depth of field", "z-image-turbo", 896, 1184),
               ("Cozy isometric reading room with plants and a cat, pastel palette", "z-image-turbo", 1344, 768)]
    for i, (p, mid, w, h) in enumerate(samples):
        m = model_by_id(mid)
        write_image(p, m, 1000 + i * 77, w, h, m["default_steps"], None, 18.2)
        side = os.path.join(ARGS.dir, sorted(n for n in os.listdir(ARGS.dir) if n.endswith(".json"))[-1])
        with open(side) as f:
            d = json.load(f)
        d["created"] = time.time() - (len(samples) - i) * 3600
        with open(side, "w") as f:
            json.dump(d, f, indent=2)
        time.sleep(1.05)  # distinct timestamps in filenames


def main():
    global ARGS
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7862)
    ap.add_argument("--dir", default=os.path.join(tempfile.gettempdir(), "atelier-mock"))
    ap.add_argument("--speed", type=float, default=1.0, help="multiplier on all delays")
    ap.add_argument("--no-seed", action="store_true")
    ap.add_argument("--quiet", action="store_true")
    ap.add_argument("--api", type=int, default=3, choices=(1, 2, 3),
                    help="1 = hide all image-input fields, 2 = hide the Brand Kit endpoints")
    ARGS = ap.parse_args()
    if ARGS.port == 7861:
        raise SystemExit("refusing to use 7861 (reserved for the real server)")
    os.makedirs(ARGS.dir, exist_ok=True)
    if not ARGS.no_seed:
        seed_images()
    threading.Thread(target=worker, daemon=True).start()
    srv = ThreadingHTTPServer(("127.0.0.1", ARGS.port), Handler)
    print(f"mock atelier server on http://127.0.0.1:{ARGS.port}  images -> {ARGS.dir}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
