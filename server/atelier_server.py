#!/usr/bin/env python3
"""Atelier local generation server.

Single-file, stdlib-HTTP server that runs open image models locally via mflux (MLX).
Run with the mflux uv-tool interpreter:

    ~/.local/share/uv/tools/mflux/bin/python -I ~/.local/share/atelier/server.py

The HTTP contract lives in ~/Desktop/DEV/Atelier/SPEC.md. In short:
  GET  /health                 server state
  GET  /models                 catalog + custom models
  POST /generate               queue a job -> {"job_id"}; mode generate | restyle | edit
                               (restyle/edit take input image paths, copied to Inputs/)
  GET  /jobs/<id>              job status / progress / images
  POST /jobs/<id>/cancel       cancel a queued or running job
  GET  /images?limit=50        newest-first gallery records (from sidecars)
  POST /unload                 free the loaded model
  POST /shutdown               exit the process
  POST /vectorize              PNG -> SVG next to it (vtracer, in the tools venv)
  POST /palette                dominant colours of an image's opaque pixels
  POST /brandkit               one mark -> icon / favicon / OG brand folder in Brands/

Design notes
  * Every MLX operation (load / generate / unload) happens on ONE worker thread. HTTP
    threads only read/modify plain Python state under STATE_LOCK.
  * At most one model is resident. Switching models unloads first (32 GB machine).
  * Downloads go through huggingface_hub.snapshot_download into ~/Atelier/Models/hub
    (HF_HUB_CACHE is set below, before huggingface_hub / mflux are imported).
  * Progress and cancellation hook into mflux's CallbackRegistry: call_in_loop runs
    inside each denoise step's try/except KeyboardInterrupt, so raising
    KeyboardInterrupt there makes mflux raise StopImageGenerationException.
"""

from __future__ import annotations

import os
import sys

# --------------------------------------------------------------------------------------
# Paths & environment. Must happen before huggingface_hub / mflux are imported anywhere.
# --------------------------------------------------------------------------------------
HOME = os.path.expanduser("~")
ATELIER_ROOT = os.environ.get("ATELIER_ROOT", os.path.join(HOME, "Atelier"))
MODELS_DIR = os.path.join(ATELIER_ROOT, "Models")
HUB_DIR = os.path.join(MODELS_DIR, "hub")
CUSTOM_DIR = os.path.join(MODELS_DIR, "custom")
IMAGES_DIR = os.environ.get("ATELIER_IMAGES_DIR") or os.path.join(ATELIER_ROOT, "Images")
INPUTS_DIR = os.environ.get("ATELIER_INPUTS_DIR") or os.path.join(ATELIER_ROOT, "Inputs")
BRANDS_DIR = os.environ.get("ATELIER_BRANDS_DIR") or os.path.join(ATELIER_ROOT, "Brands")
# Separate venv with vtracer (+ Pillow); the mflux tool env stays untouched.
TOOLS_PYTHON = os.environ.get("ATELIER_TOOLS_PYTHON") or os.path.join(HOME, ".local/share/atelier/tools-venv/bin/python")

os.environ["HF_HUB_CACHE"] = HUB_DIR
os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")
os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")  # keep the log readable

import gc
import importlib
import inspect
import json
import logging
import queue
import random
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import traceback
import uuid
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HOST = "127.0.0.1"
PORT = int(os.environ.get("ATELIER_PORT", "7861"))
API_VERSION = 3
IDLE_MINUTES = float(os.environ.get("ATELIER_IDLE_MINUTES", "5"))
MIN_SIDE, MAX_SIDE = 128, 2048
MAX_COUNT = 4
MAX_FINISHED_JOBS = 200
MODES = ("generate", "restyle", "edit")
STRENGTH_MIN, STRENGTH_MAX, STRENGTH_DEFAULT = 0.05, 0.95, 0.6
TARGET_MEGAPIXELS_SIDE = 1024  # sizes derived from an input image aim at ~1024x1024 pixels of area

try:
    sys.stdout.reconfigure(line_buffering=True)
    sys.stderr.reconfigure(line_buffering=True)
except Exception:
    pass

logging.basicConfig(
    stream=sys.stdout,
    level=logging.INFO,
    format="%(asctime)s [atelier] %(levelname)s %(message)s",
    datefmt="%Y-%m-%d %H:%M:%S",
)
log = logging.getLogger("atelier")
for _noisy in ("httpx", "httpcore", "huggingface_hub", "filelock"):
    logging.getLogger(_noisy).setLevel(logging.WARNING)


# ======================================================================================
# CATALOG — the one place to add / tune built-in models.
# ======================================================================================
# Fields:
#   id, name, family, description       what /models shows
#   cls        "module:Class" of the mflux txt2img model class
#   config     ModelConfig factory name (ModelConfig.<config>())
#   weights    "module:Class" of the mflux WeightDefinition (download patterns + tokenizers)
#   steps      default num_inference_steps   (mflux.cli.defaults.MODEL_INFERENCE_STEPS)
#   guidance   default guidance, or None when the model is guidance-distilled and the
#              user's value is ignored; then `fixed_guidance` is what gets passed.
#   cfg_guidance  guidance used when a negative prompt is given but guidance would be
#              <= 1 (CFG off) — only for models whose negative branch needs guidance > 1.
#   negative   True if the model honours a negative prompt (with default/auto guidance)
#   quantize   default bits (fits 32 GB unified memory with headroom)
#   download_gb  bytes of the files mflux downloads (HF metadata at the pinned revision)
#   gated      HF repo needs an accepted license + `hf auth login`
#   vae_tiling decode the VAE in 512-px tiles (Qwen's VAE decode otherwise spikes ~+14 GB at 1024²)
#   restyle    the txt2img class's generate_image takes image_path/image_strength (img2img). Every
#              family in the catalog does (mflux 0.24 runs them all through the shared
#              init_time_step / sigma-interpolation code).
#   edit_cls   "module:Class" of the mflux instruction-edit variant (same weights), or absent
#   max_edit_images  reference-image limit of edit_cls (QwenImage21Edit.MAX_REFERENCES)
CATALOG: list[dict] = [
    dict(
        id="z-image-turbo", name="Z-Image Turbo", family="Z-Image",
        description="Fast 6B model from Tongyi-MAI, great photorealism & legible text. 8–9 steps, no negative prompt.",
        cls="mflux.models.z_image.variants.z_image:ZImage", config="z_image_turbo",
        weights="mflux.models.z_image.weights.z_image_weight_definition:ZImageWeightDefinition",
        steps=9, guidance=None, fixed_guidance=None, negative=False, quantize=8,
        download_gb=32.9, gated=False, restyle=True,
    ),
    dict(
        id="z-image", name="Z-Image", family="Z-Image",
        description="Non-distilled Z-Image base (6B). Slower (50 steps) but supports CFG and negative prompts.",
        cls="mflux.models.z_image.variants.z_image:ZImage", config="z_image",
        weights="mflux.models.z_image.weights.z_image_weight_definition:ZImageWeightDefinition",
        steps=50, guidance=4.0, negative=True, quantize=8, scheduler="flow_match_euler_discrete",
        download_gb=20.5, gated=False, restyle=True,
    ),
    dict(
        id="qwen-image-2.1-turbo", name="Qwen-Image 2.1 Turbo", family="Qwen-Image",
        description="Distilled 8-step Qwen-Image 2.1. Excellent prompt following and text rendering; no CFG / negative prompt.",
        cls="mflux.models.qwen21.variants.txt2img.qwen_image_21:QwenImage21", config="qwen_image_21_turbo",
        weights="mflux.models.qwen21.weights.qwen_image21_weight_definition:QwenImage21WeightDefinition",
        steps=8, guidance=None, fixed_guidance=1.0, negative=False, quantize=4,
        download_gb=32.5, gated=False, restyle=True, vae_tiling=True,
        edit_cls="mflux.models.qwen21.variants.edit.qwen_image_21_edit:QwenImage21Edit", max_edit_images=10,
    ),
    dict(
        id="qwen-image-2.1", name="Qwen-Image 2.1", family="Qwen-Image",
        description="Qwen-Image 2.1 base. 40 steps; a negative prompt switches on CFG (guidance 2.5, ~2x slower).",
        cls="mflux.models.qwen21.variants.txt2img.qwen_image_21:QwenImage21", config="qwen_image_21",
        weights="mflux.models.qwen21.weights.qwen_image21_weight_definition:QwenImage21WeightDefinition",
        steps=40, guidance=1.0, cfg_guidance=2.5, negative=True, quantize=4,
        download_gb=33.1, gated=False, restyle=True, vae_tiling=True,
        edit_cls="mflux.models.qwen21.variants.edit.qwen_image_21_edit:QwenImage21Edit", max_edit_images=10,
    ),
    dict(
        id="qwen-image", name="Qwen-Image (2512)", family="Qwen-Image",
        description="Qwen-Image 20B (2512 release) with true CFG. Very heavy on 32 GB: 4-bit transformer + 7B bf16 text encoder (~27 GB). Close other apps.",
        cls="mflux.models.qwen.variants.txt2img.qwen_image:QwenImage", config="qwen_image",
        weights="mflux.models.qwen.weights.qwen_weight_definition:QwenWeightDefinition",
        steps=20, guidance=3.5, negative=True, quantize=4,
        download_gb=57.7, gated=False, restyle=True, vae_tiling=True,
    ),
    dict(
        id="flux2-klein-4b", name="FLUX.2 Klein 4B", family="FLUX.2",
        description="Small, fast distilled FLUX.2 (4B). 4 steps; no negative prompt.",
        cls="mflux.models.flux2.variants.txt2img.flux2_klein:Flux2Klein", config="flux2_klein_4b",
        weights="mflux.models.flux2.weights.flux2_weight_definition:Flux2KleinWeightDefinition",
        steps=4, guidance=None, fixed_guidance=1.0, negative=False, quantize=8,
        download_gb=16.0, gated=False, restyle=True,
    ),
    dict(
        id="flux2-klein-9b", name="FLUX.2 Klein 9B", family="FLUX.2",
        description="Distilled FLUX.2 (9B), higher quality than 4B. 4 steps; no negative prompt. Gated on Hugging Face.",
        cls="mflux.models.flux2.variants.txt2img.flux2_klein:Flux2Klein", config="flux2_klein_9b",
        weights="mflux.models.flux2.weights.flux2_weight_definition:Flux2KleinWeightDefinition",
        steps=4, guidance=None, fixed_guidance=1.0, negative=False, quantize=8,
        download_gb=34.7, gated=True, restyle=True,
    ),
    dict(
        id="ernie-image-turbo", name="ERNIE-Image Turbo", family="ERNIE-Image",
        description="Baidu's distilled ERNIE-Image (8B). 8 steps; no negative prompt.",
        cls="mflux.models.ernie_image.variants.txt2img.ernie_image:ErnieImage", config="ernie_image_turbo",
        weights="mflux.models.ernie_image.weights.ernie_weight_definition:ErnieWeightDefinition",
        steps=8, guidance=None, fixed_guidance=1.0, negative=False, quantize=8,
        download_gb=24.0, gated=False, restyle=True,
    ),
    dict(
        id="krea-2", name="Krea 2 Turbo", family="Krea",
        description="Aesthetic-first 12B model for stylized, painterly & concept art. 8 steps (er_sde sampler). Gated on Hugging Face.",
        cls="mflux.models.krea2.variants.txt2img.krea2:Krea2", config="krea2",
        weights="mflux.models.krea2.weights.krea2_weight_definition:Krea2WeightDefinition",
        steps=8, guidance=1.0, negative=False, quantize=4,
        download_gb=35.7, gated=True, restyle=True, vae_tiling=True,
    ),
    dict(
        id="schnell", name="FLUX.1 Schnell", family="FLUX.1",
        description="FLUX.1 [schnell] (12B), Apache-2.0, 4 steps; no negative prompt. Gated on Hugging Face.",
        cls="mflux.models.flux.variants.txt2img.flux:Flux1", config="schnell",
        weights="mflux.models.flux.weights.flux_weight_definition:FluxWeightDefinition",
        steps=4, guidance=None, fixed_guidance=3.5, negative=False, quantize=8,
        download_gb=33.7, gated=True, restyle=True,
    ),
]
# Optional per-model quantize override without editing the file, e.g.
#   ATELIER_QUANTIZE='{"qwen-image-2.1-turbo": 4}'
try:
    for _mid, _q in json.loads(os.environ.get("ATELIER_QUANTIZE") or "{}").items():
        for _e in CATALOG:
            if _e["id"] == _mid and _q in (3, 4, 5, 6, 8):
                _e["quantize"] = _q
except Exception:
    pass
CATALOG_BY_ID = {e["id"]: e for e in CATALOG}
DEFAULT_MODEL_ID = "z-image-turbo"

MODELS_README = """\
Atelier models folder
=====================

hub/     Models from Atelier's built-in catalog. Atelier downloads them here itself
         (it is a Hugging Face cache: HF_HUB_CACHE points at this folder). Don't
         rename things inside; delete a "models--<org>--<name>" folder to remove a
         model (the shared "blobs" folder is cleaned up by `hf cache prune`).

custom/  Your own models. Put each model in its own folder:

             custom/<folder>/            (diffusers layout or an `mflux-save` output)
             custom/<folder>/atelier.json   (optional)

         atelier.json:
             {"name": "My Qwen finetune", "base_model": "qwen-image", "quantize": 4}

         - name:        shown in the app (default: the folder name)
         - base_model:  catalog id of the architecture it is built on, e.g.
                        z-image-turbo, z-image, qwen-image, qwen-image-2.1,
                        qwen-image-2.1-turbo, flux2-klein-4b, flux2-klein-9b,
                        ernie-image-turbo, krea-2, schnell
         - quantize:    3, 4, 5, 6 or 8 bits (default: the base model's default;
                        ignored for already-quantized mflux saves)

         Without atelier.json Atelier guesses base_model from the folder name
         (e.g. "z-image-turbo-my-style") and skips the folder if it can't.
         Custom models show up with the id "custom/<folder>".
"""


# ======================================================================================
# Small utilities
# ======================================================================================
def now() -> float:
    return time.time()


def ensure_dirs() -> None:
    for d in (HUB_DIR, CUSTOM_DIR, IMAGES_DIR, INPUTS_DIR):
        os.makedirs(d, exist_ok=True)
    readme = os.path.join(MODELS_DIR, "README.txt")
    try:
        if not os.path.exists(readme) or open(readme, encoding="utf-8").read() != MODELS_README:
            with open(readme, "w", encoding="utf-8") as f:
                f.write(MODELS_README)
    except OSError as e:
        log.warning("could not write %s: %s", readme, e)


def import_attr(spec: str):
    mod, _, attr = spec.partition(":")
    return getattr(importlib.import_module(mod), attr)


def slugify(text: str, max_len: int = 40) -> str:
    words = re.findall(r"[a-z0-9]+", text.lower())
    slug = ""
    for w in words:
        cand = f"{slug}-{w}" if slug else w
        if len(cand) > max_len:
            break
        slug = cand
    return slug or "image"


def dir_size_bytes(path: str) -> int:
    total = 0
    for root, _dirs, files in os.walk(path):
        for f in files:
            try:
                total += os.path.getsize(os.path.join(root, f))
            except OSError:
                pass
    return total


def mlx_memory_gb() -> dict:
    mx = sys.modules.get("mlx.core")
    if mx is None:
        return {"active_gb": 0.0, "cache_gb": 0.0, "peak_gb": 0.0}
    try:
        return {
            "active_gb": round(mx.get_active_memory() / 1e9, 2),
            "cache_gb": round(mx.get_cache_memory() / 1e9, 2),
            "peak_gb": round(mx.get_peak_memory() / 1e9, 2),
        }
    except Exception:
        return {}


# ======================================================================================
# mflux lazy import (keeps /health instant at startup)
# ======================================================================================
_MFLUX_LOCK = threading.Lock()
_MFLUX_READY = False


def mflux_ready() -> None:
    """Import mflux pieces once (thread-safe) and install the download hooks."""
    global _MFLUX_READY
    if _MFLUX_READY:
        return
    with _MFLUX_LOCK:
        if _MFLUX_READY:
            return
        t0 = now()
        import mlx.core  # noqa: F401
        import mflux.models.common.resolution.path_resolution as pr
        import mflux.models.common.tokenizer.tokenizer_loader as tl

        _install_download_hooks([pr, tl])
        _install_restyle_hook()
        _MFLUX_READY = True
        log.info("mflux imported in %.1fs (HF_HUB_CACHE=%s)", now() - t0, HUB_DIR)


# Restyle strength. mflux's image_strength means "how much of the input to KEEP": img2img
# starts denoising at step init_time_step = max(1, int(steps * image_strength)) from
# (1 - sigma) * image + sigma * noise, sigma = scheduler.sigmas[init_time_step]. So higher
# image_strength = closer to the input. The API's `strength` is the opposite ("how much it
# changes"). Rather than a plain image_strength = 1 - strength (whose effect depends on how
# front-loaded each model's schedule is: Qwen-Image 2.1 Turbo's 8 nodes are 1.0 .98 .95 .93 .90
# .85 .70 .41), the server starts at the step whose noise level sigma is closest to
# RESTYLE_SIGMA(strength) = strength ** 0.4. Measured on Z-Image Turbo (768², ink-drawing prompt
# over a painting): sigma <= 0.6 changes almost nothing, 0.82 restyles while keeping the
# composition, 0.89+ mostly follows the prompt. The curve puts 0.3 -> 0.62 (subtle), 0.6 (the
# default) -> 0.82, 0.8 -> 0.91, 0.95 -> 0.98. Implemented by overriding Config.init_time_step
# while a restyle runs (worker thread only; every mflux img2img path reads that property and
# uses scheduler.sigmas[init_time_step] as the start noise).
RESTYLE_SIGMA_EXPONENT = 0.4


def restyle_sigma(strength: float) -> float:
    return float(strength) ** RESTYLE_SIGMA_EXPONENT


_RESTYLE = {"sigma": None, "start": None}


def _install_restyle_hook() -> None:
    from mflux.models.common.config.config import Config

    original = Config.init_time_step
    if getattr(original.fget, "_atelier", False):
        return

    def init_time_step(self):
        target = _RESTYLE["sigma"]
        if target is None or self._image_path is None or not self._image_strength:
            return original.fget(self)
        cached = getattr(self, "_atelier_init_step", None)
        if cached is not None:
            return cached
        n = int(self._num_inference_steps)
        if n < 2:
            return original.fget(self)
        try:
            sigmas = [float(x) for x in self.scheduler.sigmas.tolist()]
        except Exception:
            return original.fget(self)
        # start in [1, n-1]: skip at least the pure-noise step, run at least one step
        start = min(range(1, n), key=lambda i: (abs(sigmas[i] - target), i))
        self._atelier_init_step = start
        _RESTYLE["start"] = (start, n, round(sigmas[start], 3))
        return start

    init_time_step._atelier = True  # type: ignore[attr-defined]
    Config.init_time_step = property(init_time_step)


def restyle_image_strength(strength: float) -> float:
    """The plain mflux mapping, used for the image_strength argument itself (only its
    direction and >0 matter once the hook above picks the start step by sigma)."""
    return round(min(0.99, max(0.01, 1.0 - strength)), 4)


# ======================================================================================
# Hugging Face download / "downloaded" detection
# ======================================================================================
def entry_patterns(entry: dict) -> list[str]:
    """allow_patterns mflux uses for this model: weights + tokenizers (cached)."""
    if "_patterns" in entry:
        return entry["_patterns"]
    mflux_ready()
    wd = import_attr(entry["weights"])
    repo = entry_repo(entry)
    try:
        params = inspect.signature(wd.get_download_patterns).parameters
        pats = list(wd.get_download_patterns(repo) if params else wd.get_download_patterns())
    except Exception:
        pats = list(wd.get_download_patterns())
    try:
        for t in wd.get_tokenizers():
            pats += list(t.download_patterns or [f"{t.hf_subdir}/**"])
    except Exception:
        pass
    seen, out = set(), []
    for p in pats:
        if p not in seen:
            seen.add(p)
            out.append(p)
    entry["_patterns"] = out
    return out


def entry_config(entry: dict):
    mflux_ready()
    from mflux.models.common.config.model_config import ModelConfig

    return getattr(ModelConfig, entry["config"])()


def entry_repo(entry: dict) -> str:
    if "_repo" not in entry:
        entry["_repo"] = entry_config(entry).model_name
    return entry["_repo"]


def entry_aliases(entry: dict) -> list[str]:
    if "_aliases" not in entry:
        try:
            al = list(entry_config(entry).aliases)
        except Exception:
            al = []
        entry["_aliases"] = sorted({entry["id"], *[a.lower() for a in al]}, key=len, reverse=True)
    return entry["_aliases"]


def pinned_revision(repo: str) -> str | None:
    mflux_ready()
    from mflux.models.common.resolution.model_revisions import ModelRevisions

    return ModelRevisions.get(repo)


def repo_cache_dir(repo: str) -> str:
    return os.path.join(HUB_DIR, "models--" + repo.replace("/", "--"))


def _match(files: list[str], patterns: list[str]) -> list[str]:
    from huggingface_hub.utils import filter_repo_objects

    return list(filter_repo_objects(files, allow_patterns=patterns))


def _snapshot_for(repo: str, revision: str | None) -> tuple[str | None, str | None]:
    """(snapshot dir, commit hash) for the pinned revision, or the 'main' ref."""
    rdir = repo_cache_dir(repo)
    commit = revision
    if commit is None:
        try:
            commit = open(os.path.join(rdir, "refs", "main"), encoding="utf-8").read().strip()
        except OSError:
            return None, None
    snap = os.path.join(rdir, "snapshots", commit)
    return (snap if os.path.isdir(snap) else None), commit


_DOWNLOADED_CACHE: dict[str, tuple[float, bool]] = {}


def is_downloaded(entry: dict) -> bool:
    """Offline check: every file mflux needs is present (and full size) in the hub."""
    key = entry["id"]
    hit = _DOWNLOADED_CACHE.get(key)
    if hit and now() - hit[0] < 5:
        return hit[1]
    result = False
    try:
        repo = entry_repo(entry)
        patterns = entry_patterns(entry)
        snap, commit = _snapshot_for(repo, pinned_revision(repo))
        if snap:
            tree_file = os.path.join(repo_cache_dir(repo), "trees", f"{commit}.json")
            if os.path.isfile(tree_file):
                tree = json.load(open(tree_file, encoding="utf-8")).get("files", {})
                needed = _match(list(tree), patterns)
                result = bool(needed) and all(
                    os.path.exists(os.path.join(snap, f))
                    and os.path.getsize(os.path.join(snap, f)) == tree[f].get("size", -1)
                    for f in needed
                )
            else:  # older cache without a tree listing: use mflux's own completeness test
                from mflux.models.common.resolution.path_resolution import PathResolution

                result = PathResolution._find_complete_cached_snapshot(repo, patterns) is not None
    except Exception as e:
        log.warning("downloaded check failed for %s: %s", key, e)
        result = False
    _DOWNLOADED_CACHE[key] = (now(), result)
    return result


def _repo_bytes_on_disk(repo: str, revision: str | None, sizes: dict[str, int]) -> int:
    """Bytes already present for the expected files + bytes in *.incomplete files."""
    rdir = repo_cache_dir(repo)
    total = 0
    snap, _ = _snapshot_for(repo, revision)
    if snap:
        for f, size in sizes.items():
            p = os.path.join(snap, f)
            try:
                if os.path.exists(p) and os.path.getsize(p) == size:
                    total += size
            except OSError:
                pass
    blobs = os.path.join(rdir, "blobs")
    try:
        for name in os.listdir(blobs):
            if name.endswith(".incomplete"):
                try:
                    st = os.stat(os.path.join(blobs, name))
                    total += min(st.st_size, st.st_blocks * 512)  # don't count sparse preallocation
                except OSError:
                    pass
    except OSError:
        pass
    return total


def _friendly_hf_error(repo: str, exc: Exception) -> str:
    name = type(exc).__name__
    text = str(exc)
    if name in ("GatedRepoError",) or "gated" in text.lower() or " 401" in text or " 403" in text:
        return (
            f"This model is gated — accept its license at https://huggingface.co/{repo} "
            f"and run `hf auth login`"
        )
    if name in ("RepositoryNotFoundError",):
        return f"Hugging Face repo {repo} was not found (or needs a login)."
    if "Connection" in name or "Timeout" in name or "resolve" in text.lower():
        return f"Could not reach Hugging Face to download {repo}: {text[:200]}"
    return f"Download of {repo} failed: {name}: {text[:300]}"


_ACTIVE_DOWNLOADS: dict[str, threading.Thread] = {}
_ACTIVE_DOWNLOADS_LOCK = threading.Lock()
_REAL_SNAPSHOT_DOWNLOAD = None


def tracked_download(repo: str, patterns: list[str] | None, revision: str | None, job: "Job | None") -> str:
    """snapshot_download in a helper thread while this thread reports progress on `job`.

    Cancelling the job stops waiting (the download keeps going in the background and is
    picked up again by the next request for the same repo)."""
    from huggingface_hub import HfApi, snapshot_download

    real = _REAL_SNAPSHOT_DOWNLOAD or snapshot_download
    sizes: dict[str, int] = {}
    try:
        info = HfApi().model_info(repo, revision=revision, files_metadata=True)
        allf = {s.rfilename: int(s.size or 0) for s in (info.siblings or [])}
        sizes = {f: allf[f] for f in (_match(list(allf), patterns) if patterns else list(allf))}
    except Exception as e:
        raise RuntimeError(_friendly_hf_error(repo, e)) from e
    expected = sum(sizes.values()) or 1
    have = _repo_bytes_on_disk(repo, revision, sizes)
    missing = max(0, expected - have)
    free = shutil.disk_usage(HUB_DIR).free
    if missing > free - 2e9:
        raise RuntimeError(
            f"Not enough disk space to download {repo}: needs {missing / 1e9:.1f} GB more, "
            f"{free / 1e9:.1f} GB free."
        )
    log.info("download %s rev=%s: %.2f GB expected, %.2f GB present", repo, revision, expected / 1e9, have / 1e9)

    result: dict = {}

    def run():
        try:
            result["path"] = real(repo_id=repo, allow_patterns=patterns, revision=revision)
        except BaseException as e:  # noqa: BLE001
            result["error"] = e
        finally:
            with _ACTIVE_DOWNLOADS_LOCK:
                _ACTIVE_DOWNLOADS.pop(repo, None)
            _DOWNLOADED_CACHE.clear()

    with _ACTIVE_DOWNLOADS_LOCK:
        th = _ACTIVE_DOWNLOADS.get(repo)
        joined_existing = th is not None
        if th is None:
            th = threading.Thread(target=run, name=f"download-{repo}", daemon=True)
            _ACTIVE_DOWNLOADS[repo] = th
            th.start()
    t0 = now()
    last_log = 0.0
    while th.is_alive():
        th.join(timeout=1.0)
        frac = min(0.999, _repo_bytes_on_disk(repo, revision, sizes) / expected)
        if job is not None:
            job.download_progress = round(frac, 4)
            if job.cancel_requested:
                raise JobCancelled()
        if now() - last_log > 30:
            last_log = now()
            log.info("download %s: %.1f%%", repo, frac * 100)
    if joined_existing:
        # The thread that did the work stored its result in its own closure; re-run the
        # (now cached, fast) snapshot_download to get the path / surface errors.
        return real(repo_id=repo, allow_patterns=patterns, revision=revision)
    if "error" in result:
        raise RuntimeError(_friendly_hf_error(repo, result["error"])) from result["error"]
    if job is not None:
        job.download_progress = 1.0
    log.info("download %s finished in %.0fs", repo, now() - t0)
    return result["path"]


def _install_download_hooks(modules) -> None:
    """Route mflux's own (non-local) snapshot_download calls through tracked_download so
    any extra files mflux fetches while loading also show up as `downloading`."""
    global _REAL_SNAPSHOT_DOWNLOAD
    import huggingface_hub

    _REAL_SNAPSHOT_DOWNLOAD = huggingface_hub.snapshot_download

    def hooked(repo_id, *args, **kwargs):
        if kwargs.get("local_files_only") or args:
            return _REAL_SNAPSHOT_DOWNLOAD(repo_id, *args, **kwargs)
        job = WORKER.current_job
        extra = {k: v for k, v in kwargs.items() if k not in ("allow_patterns", "revision")}
        if extra:
            return _REAL_SNAPSHOT_DOWNLOAD(repo_id, **kwargs)
        prev = job.status if job else None
        if job:
            job.status = "downloading"
            set_state("downloading")
        try:
            return tracked_download(repo_id, kwargs.get("allow_patterns"), kwargs.get("revision"), job)
        finally:
            if job and prev:
                job.status = prev
                set_state(prev if prev in ("loading", "generating") else "loading")

    for m in modules:
        if getattr(m, "snapshot_download", None) is not None:
            m.snapshot_download = hooked


# ======================================================================================
# Custom models
# ======================================================================================
def guess_base(folder: str) -> str | None:
    low = folder.lower().replace("_", "-").replace(" ", "-")
    best, best_len = None, 0
    for e in CATALOG:
        for alias in entry_aliases(e):
            if alias and alias in low and len(alias) > best_len:
                best, best_len = e["id"], len(alias)
    return best


def scan_custom() -> list[dict]:
    out = []
    try:
        names = sorted(os.listdir(CUSTOM_DIR))
    except OSError:
        return out
    for folder in names:
        path = os.path.join(CUSTOM_DIR, folder)
        if folder.startswith(".") or not os.path.isdir(path):
            continue
        meta = {}
        meta_path = os.path.join(path, "atelier.json")
        if os.path.isfile(meta_path):
            try:
                meta = json.load(open(meta_path, encoding="utf-8"))
                if not isinstance(meta, dict):
                    meta = {}
            except Exception as e:
                log.warning("custom/%s: bad atelier.json (%s)", folder, e)
        base_id = meta.get("base_model")
        if base_id and base_id not in CATALOG_BY_ID:
            # accept mflux aliases too (e.g. "zimage-turbo")
            base_id = next((e["id"] for e in CATALOG if str(base_id).lower() in entry_aliases(e)), None)
        if not base_id:
            base_id = guess_base(folder)
        if not base_id:
            log.info("custom/%s: skipped (no base_model in atelier.json and none guessable)", folder)
            continue
        base = CATALOG_BY_ID[base_id]
        q = meta.get("quantize", base["quantize"])
        if q not in (None, 3, 4, 5, 6, 8):
            q = base["quantize"]
        # A folder whose atelier.json lists "loras" is a LoRA preset: the base model's own
        # downloaded weights with those adapters on top (unless "weights": "folder").
        loras = []
        for item in meta.get("loras") or []:
            item = {"file": item} if isinstance(item, str) else item
            if not isinstance(item, dict) or not item.get("file"):
                continue
            lora_path = os.path.join(path, os.path.expanduser(str(item["file"])))
            if not os.path.isfile(lora_path):
                log.warning("custom/%s: LoRA file not found: %s", folder, lora_path)
                continue
            try:
                scale = float(item.get("scale", 1.0))
            except (TypeError, ValueError):
                scale = 1.0
            loras.append((lora_path, scale))
        if meta.get("loras") and not loras:
            log.info("custom/%s: skipped (none of its LoRA files exist)", folder)
            continue
        entry = dict(base)
        for k in ("_patterns", "_repo", "_aliases"):
            entry.pop(k, None)
        if loras:
            entry.update(loras=loras, base_weights=meta.get("weights") != "folder")
        entry.update(
            id=f"custom/{folder}",
            name=str(meta.get("name") or folder),
            description=str(meta.get("description") or f"Custom model in Models/custom/{folder} (based on {base['name']})."),
            quantize=q,
            source="custom",
            path=path,
            base_model=base_id,
            download_gb=None,
            gated=False,
        )
        out.append(entry)
    return out


_CUSTOM_SIZE_CACHE: dict[str, tuple[float, float]] = {}


def custom_size_gb(path: str) -> float:
    try:
        mtime = os.stat(path).st_mtime
    except OSError:
        return 0.0
    hit = _CUSTOM_SIZE_CACHE.get(path)
    if hit and hit[0] == mtime:
        return hit[1]
    gb = round(dir_size_bytes(path) / 1e9, 1)
    _CUSTOM_SIZE_CACHE[path] = (mtime, gb)
    return gb


def find_model(model_id: str) -> dict | None:
    if model_id in CATALOG_BY_ID:
        return CATALOG_BY_ID[model_id]
    if model_id.startswith("custom/"):
        for e in scan_custom():
            if e["id"] == model_id:
                return e
    return None


def model_record(e: dict, loaded_id: str | None) -> dict:
    custom = e.get("source") == "custom"
    return {
        "id": e["id"],
        "name": e["name"],
        "family": e["family"],
        "description": e["description"],
        "source": "custom" if custom else "catalog",
        "downloaded": is_downloaded(CATALOG_BY_ID[e["base_model"]]) if e.get("base_weights")
                      else True if custom else is_downloaded(e),
        "download_gb": custom_size_gb(e["path"]) if custom else e["download_gb"],
        "default_steps": e["steps"],
        "default_quantize": e["quantize"],
        "default_guidance": e["guidance"],
        "supports_negative_prompt": bool(e["negative"]),
        "loaded": e["id"] == loaded_id,
        "gated": bool(e.get("gated")),
        "base_model": e.get("base_model"),
        "supports_restyle": bool(e.get("restyle")),
        "supports_edit": bool(e.get("edit_cls")),
        "max_edit_images": int(e["max_edit_images"]) if e.get("edit_cls") else None,
    }


# ======================================================================================
# Jobs
# ======================================================================================
class JobCancelled(Exception):
    pass


class Job:
    def __init__(self, req: dict, entry: dict):
        self.id = str(uuid.uuid4())
        self.status = "queued"
        self.model = entry["id"]
        self.model_name = entry["name"]
        self.prompt = req["prompt"]
        self.negative_prompt = req.get("negative_prompt")
        self.width = req["width"]
        self.height = req["height"]
        self.count = req["count"]
        self.steps = req.get("steps")
        self.seed = req.get("seed")
        self.guidance = req.get("guidance")
        self.mode = req.get("mode", "generate")
        self.strength = req.get("strength")
        self.sources = list(req.get("images") or [])  # caller's original paths
        self.source_mask = req.get("mask")
        self.inputs: list[str] | None = None  # copies in INPUTS_DIR (set before queueing)
        self.mask: str | None = None
        self.image_index = 0
        self.step = 0
        self.total_steps = req.get("steps") or entry["steps"]
        self.download_progress = None
        self.images: list[dict] = []
        self.error = None
        self.created = now()
        self.started = None
        self.finished = None
        self.cancel_requested = False

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "status": self.status,
            "model": self.model,
            "prompt": self.prompt,
            "width": self.width,
            "height": self.height,
            "count": self.count,
            "image_index": self.image_index,
            "step": self.step,
            "total_steps": self.total_steps,
            "download_progress": self.download_progress,
            "mode": self.mode,
            "inputs": list(self.inputs) if self.inputs is not None else None,
            "strength": self.strength,
            "mask": self.mask,
            "images": list(self.images),
            "error": self.error,
            "created": self.created,
            "started": self.started,
            "finished": self.finished,
        }


STATE_LOCK = threading.RLock()
JOBS: dict[str, Job] = {}
STATE = {"state": "idle"}


def set_state(s: str) -> None:
    STATE["state"] = s


def prune_jobs() -> None:
    with STATE_LOCK:
        done = [j for j in JOBS.values() if j.finished]
        if len(done) > MAX_FINISHED_JOBS:
            done.sort(key=lambda j: j.finished)
            for j in done[: len(done) - MAX_FINISHED_JOBS]:
                JOBS.pop(j.id, None)


class ProgressCallback:
    """Registered on every loaded model; reports to whatever job is running."""

    def __init__(self, worker: "Worker"):
        self.worker = worker

    @staticmethod
    def _peak(phase: str) -> None:
        import mlx.core as mx

        log.info("  memory after %s: active %.1f GB, peak %.1f GB", phase,
                 mx.get_active_memory() / 1e9, mx.get_peak_memory() / 1e9)
        mx.reset_peak_memory()

    def call_before_loop(self, seed, prompt, latents, config, **kw):  # noqa: ARG002
        self._peak("prompt encoding")

    def call_in_loop(self, t, seed, prompt, latents, config, time_steps):  # noqa: ARG002
        import mlx.core as mx

        mx.eval(latents)  # make the step really finish so progress is honest
        job = self.worker.current_job
        if job is None:
            return
        start = getattr(config, "init_time_step", 0) or 0
        job.step = int(t) - int(start) + 1
        job.total_steps = int(config.num_inference_steps) - int(start)
        if job.cancel_requested:
            raise KeyboardInterrupt  # mflux turns this into StopImageGenerationException

    def call_after_loop(self, seed, prompt, latents, config):  # noqa: ARG002
        self._peak("denoising")
        job = self.worker.current_job
        if job is not None:
            job.status = "decoding"


# ======================================================================================
# Worker — owns the model. Only this thread touches MLX.
# ======================================================================================
class Worker(threading.Thread):
    def __init__(self):
        super().__init__(name="atelier-worker", daemon=True)
        self.q: queue.Queue[str] = queue.Queue()
        self.model = None
        self.loaded_id: str | None = None
        self.loaded_quantize = None
        self.loaded_entry: dict | None = None
        self.loaded_variant: str | None = None  # "txt2img" | "edit"
        self.current_job: Job | None = None
        self.last_used = now()
        self.unload_event = threading.Event()
        self.unloaded_event = threading.Event()

    # ---- model lifecycle ------------------------------------------------------------
    def unload(self, reason: str) -> None:
        if self.model is None:
            return
        import mlx.core as mx

        before = mlx_memory_gb().get("active_gb")
        mid = self.loaded_id
        try:
            if getattr(self.model, "prompt_cache", None) is not None:
                self.model.prompt_cache.clear()
        except Exception:
            pass
        self.model = None
        self.loaded_id = None
        self.loaded_entry = None
        self.loaded_variant = None
        self.loaded_quantize = None
        gc.collect()
        mx.clear_cache()
        gc.collect()
        after = mlx_memory_gb().get("active_gb")
        log.info("unloaded %s (%s): MLX active memory %.2f GB -> %.2f GB", mid, reason, before or 0, after or 0)

    def ensure_model(self, entry: dict, job: Job, variant: str = "txt2img") -> None:
        if self.model is not None and self.loaded_id == entry["id"] and self.loaded_variant == variant:
            return
        if self.model is not None:
            self.unload(f"switching to {entry['id']} ({variant})")
        mflux_ready()
        custom = entry.get("source") == "custom"
        # LoRA presets run on the base model's catalog weights, so those may need downloading.
        weights_entry = CATALOG_BY_ID[entry["base_model"]] if entry.get("base_weights") else entry
        if (not custom or entry.get("base_weights")) and not is_downloaded(weights_entry):
            job.status = "downloading"
            job.download_progress = 0.0
            set_state("downloading")
            repo = entry_repo(weights_entry)
            tracked_download(repo, entry_patterns(weights_entry), pinned_revision(repo), job)
            _DOWNLOADED_CACHE.clear()
        if job.cancel_requested:
            raise JobCancelled()
        job.status = "loading"
        set_state("loading")
        # The edit variant (QwenImage21Edit) loads the same checkpoint with the same ModelConfig
        # as the txt2img class — what mflux's qwen21 edit CLI resolves for this model id.
        cls = import_attr(entry["edit_cls"] if variant == "edit" else entry["cls"])
        cfg = entry_config(entry)
        model_path = entry["path"] if custom and not entry.get("base_weights") else None
        lora_kwargs = {}
        if entry.get("loras"):
            lora_kwargs = dict(lora_paths=[p for p, _ in entry["loras"]], lora_scales=[s for _, s in entry["loras"]])
        t0 = now()
        log.info("loading %s [%s] (q=%s%s%s)", entry["id"], variant, entry["quantize"],
                 f", path={model_path}" if model_path else "",
                 f", loras={[(os.path.basename(p), s) for p, s in entry['loras']]}" if entry.get("loras") else "")
        model = cls(model_config=cfg, quantize=entry["quantize"], model_path=model_path, **lora_kwargs)
        # mflux loads lazily; materialise the weights now so "loading" covers the real cost
        # and the first denoise step isn't 10x slower than the rest.
        import mlx.core as mx

        mx.eval(model.parameters())
        if entry.get("vae_tiling"):
            from mflux.models.common.vae.tiling_config import TilingConfig

            if TilingConfig.may_tile_implicitly(model):
                model.tiling_config = TilingConfig(vae_decode_tile_size=512)
        model.callbacks.register(ProgressCallback(self))
        self.model = model
        self.loaded_id = entry["id"]
        self.loaded_entry = entry
        self.loaded_variant = variant
        self.loaded_quantize = getattr(model, "bits", entry["quantize"])
        log.info("loaded %s [%s] in %.1fs; MLX memory %s", entry["id"], variant, now() - t0, mlx_memory_gb())

    # ---- generation -----------------------------------------------------------------
    def _resolve_params(self, entry: dict, job: Job) -> tuple:
        neg = job.negative_prompt if entry["negative"] else None
        if neg is not None and not str(neg).strip():
            neg = None
        if entry["guidance"] is None:  # distilled: guidance is fixed
            guidance_used = entry.get("fixed_guidance")
            guidance_record = None
        else:
            guidance_used = float(job.guidance) if job.guidance is not None else float(entry["guidance"])
            if neg and guidance_used <= 1.0 and job.guidance is None and entry.get("cfg_guidance"):
                guidance_used = float(entry["cfg_guidance"])
            guidance_record = guidance_used
        kwargs = {}
        params = inspect.signature(type(self.model).generate_image).parameters
        if neg is not None and "negative_prompt" in params:
            kwargs["negative_prompt"] = neg
        elif neg is not None:
            neg = None
        if entry.get("scheduler") and "scheduler" in params:
            kwargs["scheduler"] = entry["scheduler"]
        return guidance_used, guidance_record, kwargs, neg

    @staticmethod
    def _restyle_source(path: str, width: int, height: int) -> tuple[str, str | None]:
        """mflux stretches the start image to the output size. When the aspect ratios differ
        (explicit width/height), center-crop to the output aspect instead -> (path, temp file)."""
        from PIL import Image, ImageOps

        with Image.open(path) as im:
            im = ImageOps.exif_transpose(im)
            w, h = im.size
            target = width / height
            if abs((w / h) - target) / target <= 0.01:
                return path, None
            if w / h > target:
                cw, ch = max(1, round(h * target)), h
            else:
                cw, ch = w, max(1, round(w / target))
            left, top = (w - cw) // 2, (h - ch) // 2
            cropped = im.crop((left, top, left + cw, top + ch))
            if cropped.mode not in ("RGB", "RGBA"):
                cropped = cropped.convert("RGBA" if "A" in cropped.getbands() else "RGB")
            fd, tmp = tempfile.mkstemp(prefix="atelier-restyle-", suffix=".png")
            os.close(fd)
            cropped.save(tmp)
        log.info("restyle: center-cropped %dx%d input to %dx%d for a %dx%d output", w, h, cw, ch, width, height)
        return tmp, tmp

    def run_job(self, job: Job) -> None:
        entry = find_model(job.model)
        if entry is None:
            raise RuntimeError(f"Model {job.model} is no longer available.")
        job.started = now()
        variant = "edit" if job.mode == "edit" else "txt2img"
        self.ensure_model(entry, job, variant)
        steps = int(job.steps or entry["steps"])
        guidance_used, guidance_record, kwargs, neg = self._resolve_params(entry, job)
        temp_input = None
        if job.mode == "edit":
            # QwenImage21Edit, CLI defaults: output_resolution 1024 (reference-image area budget),
            # KV cache on, linear schedule (Turbo maps it to its own 8 sigma nodes), strength 1.
            kwargs.update(image_paths=list(job.inputs or []), output_resolution=1024, use_kv_cache=True)
            if job.mask:
                kwargs["mask_image"] = job.mask
            if guidance_used is not None and guidance_used > 1 and neg is None:
                kwargs["negative_prompt"] = ""  # mflux needs a (possibly empty) negative prompt for CFG
        elif job.mode == "restyle":
            src, temp_input = self._restyle_source((job.inputs or [None])[0], job.width, job.height)
            kwargs.update(image_path=src, image_strength=restyle_image_strength(job.strength))
        base_seed = job.seed if job.seed is not None else random.randint(0, 2**31 - 1)
        job.seed = base_seed
        from mflux.utils.exceptions import StopImageGenerationException

        try:
            for i in range(job.count):
                if job.cancel_requested:
                    raise JobCancelled()
                seed = base_seed + i
                job.image_index = i
                job.step = 0
                job.total_steps = steps
                job.status = "generating"
                set_state("generating")
                t0 = now()
                if job.mode == "restyle":
                    _RESTYLE["sigma"], _RESTYLE["start"] = restyle_sigma(job.strength), None
                try:
                    gen = self.model.generate_image(
                        seed=seed,
                        prompt=job.prompt,
                        width=job.width,
                        height=job.height,
                        num_inference_steps=steps,
                        guidance=guidance_used,
                        **kwargs,
                    )
                except StopImageGenerationException:
                    raise JobCancelled()
                except KeyboardInterrupt:
                    raise JobCancelled()
                finally:
                    _RESTYLE["sigma"] = None
                duration = now() - t0
                ProgressCallback._peak("decoding")
                path = self._save(gen, job, entry, seed, steps, guidance_record, neg, duration)
                w, h = gen.image.size
                job.images.append({"path": path, "seed": seed, "width": w, "height": h})
                self.last_used = now()
                extra = ""
                if job.mode == "restyle" and _RESTYLE["start"]:
                    st, n, sig = _RESTYLE["start"]
                    extra = (f" restyle strength={job.strength} (target sigma {restyle_sigma(job.strength):.3f})"
                             f" -> start step {st}/{n} (sigma {sig}), {n - st} steps run")
                elif job.mode == "edit":
                    extra = f" edit refs={len(job.inputs or [])}{' +mask' if job.mask else ''}"
                log.info("job %s image %d/%d seed=%d %dx%d %d steps in %.1fs%s -> %s",
                         job.id[:8], i + 1, job.count, seed, w, h, steps, duration, extra, path)
        finally:
            if temp_input:
                try:
                    os.remove(temp_input)
                except OSError:
                    pass

    def _save(self, gen, job, entry, seed, steps, guidance_record, neg, duration) -> str:
        created = now()
        stamp = time.strftime("%Y%m%d-%H%M%S", time.localtime(created))
        base = f"{stamp}-{slugify(job.prompt)}-{seed}"
        path = os.path.join(IMAGES_DIR, base + ".png")
        n = 2
        while os.path.exists(path):
            path = os.path.join(IMAGES_DIR, f"{base}-{n}.png")
            n += 1
        try:
            gen.save(path=path, export_json_metadata=False, overwrite=True)
        except Exception as e:
            log.warning("GeneratedImage.save failed (%s); saving with PIL", e)
            gen.image.save(path)
        if not os.path.exists(path):
            gen.image.save(path)
        w, h = gen.image.size
        sidecar = {
            "path": path,
            "prompt": job.prompt,
            "negative_prompt": neg,
            "model": entry["id"],
            "model_name": entry["name"],
            "seed": seed,
            "width": w,
            "height": h,
            "steps": steps,
            "guidance": guidance_record,
            "quantize": self.loaded_quantize,
            "created": created,
            "duration_s": round(duration, 2),
            "mode": job.mode,
            "inputs": list(job.inputs) if job.inputs is not None else None,
            "strength": job.strength,
            "mask": job.mask,
        }
        tmp = path[:-4] + ".json.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(sidecar, f, indent=2)
        os.replace(tmp, path[:-4] + ".json")
        return path

    # ---- loop -----------------------------------------------------------------------
    def run(self) -> None:
        try:
            mflux_ready()
        except Exception:
            log.error("mflux import failed:\n%s", traceback.format_exc())
        while True:
            try:
                job_id = self.q.get(timeout=1.0)
            except queue.Empty:
                job_id = None
            if job_id is None:
                self._housekeeping()
                continue
            with STATE_LOCK:
                job = JOBS.get(job_id)
            if job is None or job.status != "queued":
                continue
            self.current_job = job
            try:
                self.run_job(job)
                job.status = "done"
            except JobCancelled:
                job.status = "cancelled"
                log.info("job %s cancelled", job.id[:8])
            except Exception as e:
                job.status = "error"
                job.error = f"{type(e).__name__}: {e}" if not isinstance(e, RuntimeError) else str(e)
                log.error("job %s failed:\n%s", job.id[:8], traceback.format_exc())
                if isinstance(e, MemoryError) or "memory" in str(e).lower():
                    self.unload("error recovery")
            finally:
                job.finished = now()
                self.current_job = None
                self.last_used = now()
                try:  # give the MLX buffer cache back between jobs (weights stay resident)
                    import mlx.core as mx

                    mx.clear_cache()
                except Exception:
                    pass
                set_state("idle")
                prune_jobs()
            self._housekeeping()

    def _housekeeping(self) -> None:
        if self.unload_event.is_set():
            self.unload_event.clear()
            self.unload("requested")
            self.unloaded_event.set()
        if self.model is not None and self.q.empty() and now() - self.last_used > IDLE_MINUTES * 60:
            self.unload(f"idle {IDLE_MINUTES:g} min")


WORKER = Worker()


# ======================================================================================
# Brand kit (API 3) — /vectorize, /palette, /brandkit. CPU only (Pillow + numpy from the
# mflux env, vtracer in TOOLS_PYTHON); safe to run on HTTP threads next to a generation.
# ======================================================================================
VECTORIZE_TIMEOUT_S = 180
PALETTE_DEFAULT, PALETTE_MAX = 6, 16
PADDING_DEFAULT, PADDING_MIN, PADDING_MAX = 0.18, 0.0, 0.4
MARK_MAX_SIDE = 2048
# Mark must fit inside a centred circle of this diameter (fraction of the icon side): the PWA
# maskable safe zone (radius 40 %), which also sits well inside iOS's rounded-rect mask and the
# circle of Apple's icon grid, so one rule covers both.
SAFE_CIRCLE = 0.8
FONT_CANDIDATES = (  # (path, ttc index or None for SF Pro's variable font)
    ("/System/Library/Fonts/SFNS.ttf", None),
    ("/System/Library/Fonts/HelveticaNeue.ttc", 1),  # Helvetica Neue Bold
    ("/System/Library/Fonts/Helvetica.ttc", 1),
)

# vtracer presets. `quantize` = colours the server reduces the image to before tracing (None =
# leave it to vtracer's own clustering). Tuned on AI logo marks (flat fills + soft glow):
#   logo      alpha cut at 75 % (traces the solid shape, not its glow); pre-quantizing to <= 6
#             dominant colours (glow / anti-alias blends dropped) and a 5x5 mode filter remove the
#             gradient noise that otherwise becomes dozens of thin ring layers; colour_precision 8
#             keeps those exact colours; filter_speckle 8 (patches < 8x8 px) drops leftover crumbs;
#             length_threshold 6 + 10 iterations give long smooth splines; corner_threshold 70
#             keeps the real corners of bold marks crisp without making curves faceted.
#   detailed  vtracer's own clustering, finer layers, smaller speckles kept.
VECTORIZE_PRESETS = {
    "logo": dict(quantize=6, mode_filter=5, alpha_cut=192, params=dict(
        colormode="color", hierarchical="stacked", mode="spline", filter_speckle=8,
        color_precision=8, layer_difference=16, corner_threshold=70, length_threshold=6.0,
        max_iterations=10, splice_threshold=45, path_precision=2)),
    "detailed": dict(quantize=None, mode_filter=None, alpha_cut=128, params=dict(
        colormode="color", hierarchical="stacked", mode="spline", filter_speckle=4,
        color_precision=7, layer_difference=12, corner_threshold=60, length_threshold=4.0,
        max_iterations=10, splice_threshold=45, path_precision=2)),
}
VECTORIZE_MIN_SIDE = 1024  # small inputs are upscaled before tracing (smoother curves)

# Runs inside TOOLS_PYTHON with -I; paths and settings come in as argv, never via the code string.
_VTRACER_SCRIPT = (
    "import json, sys\n"
    "import vtracer\n"
    "vtracer.convert_image_to_svg_py(sys.argv[1], sys.argv[2], **json.loads(sys.argv[3]))\n"
)


def parse_hex_color(field: str, value) -> tuple[int, int, int]:
    if not isinstance(value, str):
        raise ValueError(f"{field} must be a colour string like \"#14234A\"")
    v = value.strip().lstrip("#")
    if re.fullmatch(r"[0-9a-fA-F]{3}", v):
        v = "".join(c * 2 for c in v)
    if not re.fullmatch(r"[0-9a-fA-F]{6}", v):
        raise ValueError(f"{field}: not a #RRGGBB colour: {value!r}")
    return int(v[0:2], 16), int(v[2:4], 16), int(v[4:6], 16)


def hex_color(rgb) -> str:
    return "#{:02X}{:02X}{:02X}".format(*(int(round(c)) for c in rgb[:3]))


def rel_luminance(rgb) -> float:
    def lin(c):
        c = c / 255.0
        return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4

    r, g, b = (lin(c) for c in rgb[:3])
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def contrast_ratio(a, b) -> float:
    la, lb = sorted((rel_luminance(a), rel_luminance(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)


def darken_for_dark_mode(rgb) -> tuple[int, int, int]:
    """Default dark_background: the background scaled toward black until it is clearly dark
    (luminance <= 0.02), at most 35 % of the original — navy stays navy, white becomes ~#282828."""
    f = 0.35
    while f > 0.02 and rel_luminance([c * f for c in rgb]) > 0.02:
        f *= 0.85
    return tuple(int(round(c * f)) for c in rgb)  # type: ignore[return-value]


def _open_rgba(path: str):
    from PIL import Image, ImageOps

    with Image.open(path) as im:
        im = ImageOps.exif_transpose(im)
        has_alpha = "A" in im.getbands() or "transparency" in im.info
        rgba = im.convert("RGBA")
    if has_alpha and rgba.getchannel("A").getextrema()[0] == 255:
        has_alpha = False  # alpha channel present but fully opaque
    return rgba, has_alpha


def resize_rgba(im, size: tuple[int, int]):
    """High-quality resize without dark fringes: LANCZOS on premultiplied alpha."""
    from PIL import Image

    if im.size == size:
        return im.copy()
    if im.mode == "RGBA":
        return im.convert("RGBa").resize(size, Image.LANCZOS).convert("RGBA")
    return im.resize(size, Image.LANCZOS)


def _lab(rgb_u8):
    """sRGB uint8 (..., 3) -> CIELAB (D65), for perceptual colour distances."""
    import numpy as np

    c = rgb_u8.astype(np.float64) / 255.0
    c = np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)
    xyz = c @ np.array([[0.4124, 0.3576, 0.1805], [0.2126, 0.7152, 0.0722], [0.0193, 0.1192, 0.9505]]).T
    xyz /= np.array([0.95047, 1.0, 1.08883])
    f = np.where(xyz > 0.008856, np.cbrt(xyz), 7.787 * xyz + 16 / 116)
    return np.stack([116 * f[..., 1] - 16, 500 * (f[..., 0] - f[..., 1]), 200 * (f[..., 1] - f[..., 2])], -1)


def dominant_colors(rgba, count: int, merge_de: float = 14.0, min_share: float = 0.004) -> list[tuple]:
    """Most prominent colours of the opaque pixels -> [(r, g, b), ...] (largest share first).

    Median-cut into many small clusters, then greedily merge clusters closer than `merge_de`
    (CIE76 ΔE) into the bigger one, drop slivers under `min_share` and minor blends of two
    stronger colours (anti-aliasing, glow)."""
    import numpy as np
    from PIL import Image

    im = rgba.copy()
    im.thumbnail((256, 256), Image.NEAREST)  # nearest: no new blended colours
    a = np.asarray(im)
    px = a[a[..., 3] >= 200][:, :3]
    if len(px) < 16:
        px = a[a[..., 3] > 0][:, :3]
    if len(px) == 0:
        return []
    strip = Image.fromarray(px.reshape(1, -1, 3).astype(np.uint8), "RGB")
    q = strip.quantize(colors=min(48, max(8, count * 6)), method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE)
    pal = q.getpalette()[: 3 * 256]
    clusters = sorted(((n, tuple(pal[3 * i: 3 * i + 3])) for n, i in q.getcolors(256)), reverse=True)
    total = float(sum(n for n, _ in clusters))
    kept: list[list] = []  # [count, rgb, lab]
    for n, rgb in clusters:
        lab = _lab(np.array(rgb, dtype=np.uint8))
        for k in kept:
            if float(np.linalg.norm(k[2] - lab)) < merge_de:
                k[0] += n
                break
        else:
            kept.append([n, rgb, lab])
    kept.sort(key=lambda k: k[0], reverse=True)
    kept = [k for k in kept if k[0] / total >= min_share] or kept[:1]
    # Drop blends: a colour lying on the line between two more prominent ones (anti-aliasing, a
    # glow fading into the background) — unless it is nearly as common as those two (orange between
    # red and yellow), which doesn't protect it from a dominant background (>= 40 %: big glow halos
    # outnumber the thin mark). Checked in sRGB, where compositing is linear (in Lab it's curved).
    backdrop = kept[0][0] / total >= 0.4
    out: list[list] = []
    for k in kept:
        blend = False
        c = np.array(k[1], np.float64)
        for i in range(len(out)):
            for j in range(i + 1, len(out)):
                a_, b_ = np.array(out[i][1], np.float64), np.array(out[j][1], np.float64)
                ab = b_ - a_
                t = float(np.dot(c - a_, ab) / max(float(np.dot(ab, ab)), 1e-6))
                if 0.04 < t < 0.96 and float(np.linalg.norm(c - (a_ + t * ab))) < 22 \
                        and (k[0] < 0.6 * min(out[i][0], out[j][0]) or (i == 0 and backdrop)):
                    blend = True
        if not blend:
            out.append(k)
    return [tuple(k[1]) for k in out[:count]]


def check_output_dir(path: str) -> None:
    d = os.path.dirname(path)
    if not os.access(d, os.W_OK):
        raise ValueError(f"cannot write next to the input (folder not writable): {d}")


def vectorize_file(src: str, dst: str, preset: str = "logo") -> dict:
    """Trace `src` into `dst` (SVG) with vtracer in TOOLS_PYTHON -> {"svg", "bytes", "paths", "colors"}.

    The server prepares the raster first: soft pixels take the nearest solid colour and alpha is
    binarised (preset alpha_cut; vtracer keys out only alpha == 0, so soft edges would otherwise
    become dark rims), small images are upscaled, and the logo preset reduces it to its dominant
    colours. Transparent pixels stay transparent."""
    from PIL import Image, ImageFilter

    cfg = VECTORIZE_PRESETS[preset]
    if not os.path.isfile(TOOLS_PYTHON):
        raise RuntimeError(f"vectorizer not installed: {TOOLS_PYTHON} is missing (vtracer tools venv)")
    rgba, has_alpha = _open_rgba(src)
    if has_alpha:
        rgba = bleed_edge_colors(rgba)
    w0, h0 = rgba.size
    scale = max(1.0, VECTORIZE_MIN_SIDE / max(w0, h0))
    if scale > 1:
        rgba = resize_rgba(rgba, (round(w0 * scale), round(h0 * scale)))
    cut = cfg["alpha_cut"]
    alpha = rgba.getchannel("A").point(lambda v: 255 if v >= cut else 0)
    if cfg["mode_filter"]:
        alpha = alpha.filter(ImageFilter.MedianFilter(3))
    rgb = rgba.convert("RGB")
    colors = None
    if cfg["quantize"]:
        colors = dominant_colors(rgba, cfg["quantize"], merge_de=18.0, min_share=0.01)
        pal = [c for rgb_ in colors for c in rgb_]
        pal += pal[:3] * (256 - len(colors))  # pad with a real colour so nothing maps to black
        pimg = Image.new("P", (1, 1))
        pimg.putpalette(pal)
        q = rgb.quantize(palette=pimg, dither=Image.Dither.NONE)
        if cfg["mode_filter"]:
            q = q.filter(ImageFilter.ModeFilter(cfg["mode_filter"]))
        rgb = q.convert("RGB")
    prepared = rgb.copy()
    prepared.putalpha(alpha)
    fd, tmp_png = tempfile.mkstemp(prefix="atelier-vec-", suffix=".png")
    os.close(fd)
    tmp_svg = dst + ".tmp"
    t0 = now()
    try:
        prepared.save(tmp_png)
        try:
            proc = subprocess.run(
                [TOOLS_PYTHON, "-I", "-c", _VTRACER_SCRIPT, tmp_png, tmp_svg, json.dumps(cfg["params"])],
                capture_output=True, text=True, timeout=VECTORIZE_TIMEOUT_S,
            )
        except subprocess.TimeoutExpired:
            raise RuntimeError(f"vectorizing timed out after {VECTORIZE_TIMEOUT_S}s")
        if proc.returncode != 0 or not os.path.isfile(tmp_svg):
            tail = (proc.stderr or proc.stdout or "").strip().splitlines()[-1:] or ["no output"]
            raise RuntimeError(f"vtracer failed (exit {proc.returncode}): {tail[0][:300]}")
        svg = open(tmp_svg, encoding="utf-8").read()
        # Scalable output: viewBox in traced pixels, width/height = the source image's size.
        tw, th = prepared.size
        svg = re.sub(r'<svg([^>]*?)\swidth="[^"]*"\s+height="[^"]*"',
                     lambda m: f'<svg{m.group(1)} width="{w0}" height="{h0}" viewBox="0 0 {tw} {th}"',
                     svg, count=1)
        if "viewBox" not in svg:
            svg = svg.replace("<svg ", f'<svg viewBox="0 0 {tw} {th}" ', 1)
        with open(tmp_svg, "w", encoding="utf-8") as f:
            f.write(svg)
        os.replace(tmp_svg, dst)
    finally:
        for p in (tmp_png, tmp_svg):
            try:
                os.remove(p)
            except OSError:
                pass
    n_paths = svg.count("<path")
    size = os.path.getsize(dst)
    log.info("vectorize %s preset=%s%s -> %s (%d paths, %d colours, %.0f KB) in %.1fs",
             os.path.basename(src), preset, f" x{scale:.2f}" if scale > 1 else "", dst, n_paths,
             len(set(re.findall(r'fill="(#[0-9A-Fa-f]{6})"', svg))), size / 1024, now() - t0)
    return {"svg": dst, "bytes": size, "paths": n_paths,
            "colors": [hex_color(c) for c in colors] if colors else None}


def api_vectorize(body: dict) -> dict:
    if not isinstance(body, dict):
        raise ValueError("body must be a JSON object")
    src, _ = check_input_image("path", body.get("path"))
    preset = body.get("preset") or "logo"
    if preset not in VECTORIZE_PRESETS:
        raise ValueError(f"unknown preset {preset!r} (expected one of: {', '.join(VECTORIZE_PRESETS)})")
    dst = os.path.splitext(src)[0] + ".svg"
    check_output_dir(dst)
    try:
        r = vectorize_file(src, dst, preset)
    except RuntimeError as e:
        raise ValueError(str(e)) from e
    return {"svg": r["svg"], "bytes": r["bytes"], "paths": r["paths"]}


def api_palette(body: dict) -> dict:
    if not isinstance(body, dict):
        raise ValueError("body must be a JSON object")
    src, _ = check_input_image("path", body.get("path"))
    count = body.get("count", PALETTE_DEFAULT)
    if count is None:
        count = PALETTE_DEFAULT
    if isinstance(count, bool) or not isinstance(count, (int, float)) or int(count) != count or not 1 <= count <= PALETTE_MAX:
        raise ValueError(f"count must be an integer between 1 and {PALETTE_MAX}")
    rgba, _ = _open_rgba(src)
    return {"colors": [hex_color(c) for c in dominant_colors(rgba, int(count))]}


# ---- mark preparation ------------------------------------------------------------------
def _pull_push_fill(rgb, w):
    """Fill every pixel with the colour of the nearest pixels where w > 0 (float HxWx3, HxW).
    Pull-push: average the known colours down a 2x pyramid, then fill holes from coarser levels."""
    import numpy as np
    from PIL import Image

    levels = [(rgb * w[..., None], w)]
    while min(levels[-1][1].shape) > 1:
        c, wt = levels[-1]
        h, wd = wt.shape
        if h % 2 or wd % 2:  # pad to even by repeating the last row / column
            c = np.pad(c, ((0, h % 2), (0, wd % 2), (0, 0)), mode="edge")
            wt = np.pad(wt, ((0, h % 2), (0, wd % 2)), mode="edge")
        h2, w2 = wt.shape[0] // 2, wt.shape[1] // 2
        levels.append((c.reshape(h2, 2, w2, 2, 3).sum((1, 3)), wt.reshape(h2, 2, w2, 2).sum((1, 3))))
    c, wt = levels[-1]
    fill = c / np.maximum(wt, 1e-6)[..., None]
    for c, wt in reversed(levels[:-1]):
        h, wd = wt.shape
        # bilinear upsampling, so fills far from any known pixel don't show 2^n blocks
        up = np.dstack([np.asarray(Image.fromarray(np.ascontiguousarray(fill[..., i]), "F").resize((wd, h), Image.BILINEAR))
                        for i in range(3)])
        cov = np.minimum(wt, 1.0)[..., None]
        fill = c / np.maximum(wt, 1e-6)[..., None] * cov + up * (1 - cov)
    return fill


def bleed_edge_colors(rgba, solid_alpha: int = 230):
    """Give every soft pixel (alpha < solid_alpha) the colour of the nearest solid area, keeping
    its alpha. A cutout's soft edge / glow often still carries the old background in its RGB
    (navy-tinted yellow), which shows as a dark rim on other backgrounds and as rings when traced."""
    import numpy as np
    from PIL import Image

    a = np.asarray(rgba).astype(np.float32)
    alpha = a[..., 3]
    solid_px = alpha >= solid_alpha
    if solid_px.all() or not solid_px.any():
        return rgba
    rgb = np.where(solid_px[..., None], a[..., :3], _pull_push_fill(a[..., :3], solid_px.astype(np.float32)))
    out = np.dstack([rgb, alpha]).clip(0, 255).round().astype(np.uint8)
    return Image.fromarray(out, "RGBA")


def _border_key(rgba):
    """Opaque mark on a near-uniform border colour K -> (RGBA with K unmixed out, K), or
    (None, None) when the border isn't uniform (photo, full-bleed art).

    Each pixel is modelled as alpha * F + (1 - alpha) * K, where F is the colour of the nearest
    "core" pixel (inside the mark and far from K: at least half the typical mark distance) and
    alpha is the projection of P - K onto F - K. So a glow fading into the background becomes
    translucent mark colour instead of an opaque dark ring, and anti-aliased edges lose their
    background tint."""
    import numpy as np
    from PIL import Image, ImageFilter

    a = np.asarray(rgba.convert("RGB")).astype(np.float32)
    border = np.concatenate([a[0], a[-1], a[:, 0], a[:, -1]])
    key = np.median(border, axis=0)
    if (np.linalg.norm(border - key, axis=1) < 30).mean() < 0.9:
        return None, None
    diff = a - key
    dist = np.linalg.norm(diff, axis=-1)
    fg = dist[dist > 30]
    if fg.size == 0:
        return None, None
    core = dist >= max(48.0, 0.5 * float(np.percentile(fg, 95)))
    # interior only (3x3 erosion): anti-aliased edge pixels are unmixed too, not kept as-is
    core = np.asarray(Image.fromarray(core.astype(np.uint8) * 255).filter(ImageFilter.MinFilter(3))) > 0
    if not core.any():
        return None, None
    F = _pull_push_fill(a, core.astype(np.float32))
    fk = F - key
    proj = (diff * fk).sum(-1) / np.maximum((fk * fk).sum(-1), 1.0)
    alpha = np.where(core, 1.0, np.clip((proj - 0.08) / 0.92, 0, 1))  # floor: background noise -> 0
    rgb = np.where(core[..., None], a, F)
    out = np.dstack([rgb.clip(0, 255), alpha * 255]).round().astype(np.uint8)
    return Image.fromarray(out, "RGBA"), tuple(int(round(c)) for c in key)


def prepare_mark(path: str) -> dict:
    """Load the mark -> {"image": trimmed RGBA (<= MARK_MAX_SIDE), "has_alpha", "alpha": how the
    transparency was obtained ("alpha" | "border-key" | "none"), "key": border rgb or None}."""
    rgba, has_alpha = _open_rgba(path)
    key = None
    if has_alpha:
        how = "alpha"
        rgba = bleed_edge_colors(rgba)
    else:
        keyed, key = _border_key(rgba)
        if keyed is not None:
            rgba, how = keyed, "border-key"
        else:
            how = "none"
    bbox = rgba.getchannel("A").point(lambda v: 255 if v > 8 else 0).getbbox()
    if bbox is None:
        raise ValueError(f"mark is fully transparent: {path}")
    rgba = rgba.crop(bbox)
    w, h = rgba.size
    if max(w, h) > MARK_MAX_SIDE:
        s = MARK_MAX_SIDE / max(w, h)
        rgba = resize_rgba(rgba, (max(1, round(w * s)), max(1, round(h * s))))
    return {"image": rgba, "has_alpha": has_alpha, "alpha": how, "key": key}


def _mark_radius(mark) -> float:
    """Distance from the mark's centre to its farthest visible pixel, in mark pixels."""
    import numpy as np

    w, h = mark.size
    s = min(1.0, 512 / max(w, h))
    small = mark.getchannel("A").resize((max(1, round(w * s)), max(1, round(h * s))))
    ys, xs = np.nonzero(np.asarray(small) > 32)
    if len(xs) == 0:
        return max(w, h) / 2
    sw, sh = small.size
    dx = np.abs(xs + 0.5 - sw / 2) + 0.5
    dy = np.abs(ys + 0.5 - sh / 2) + 0.5
    return float(np.sqrt(dx * dx + dy * dy).max()) / s


def place_mark(mark, side: int, padding: float, safe_circle: float | None = SAFE_CIRCLE, radius: float | None = None):
    """Transparent side x side canvas with the mark centred inside the padded box and (if given)
    inside the centred safe circle (diameter = safe_circle * side)."""
    from PIL import Image

    w, h = mark.size
    box = side * (1 - 2 * padding)
    s = min(box / w, box / h)
    if safe_circle:
        r = radius if radius is not None else _mark_radius(mark)
        s = min(s, safe_circle * side / 2 / r)
    nw, nh = max(1, round(w * s)), max(1, round(h * s))
    canvas = Image.new("RGBA", (side, side), (0, 0, 0, 0))
    canvas.alpha_composite(resize_rgba(mark, (nw, nh)), ((side - nw) // 2, (side - nh) // 2))
    return canvas


def silhouette(mark, rgb):
    from PIL import Image

    out = Image.new("RGBA", mark.size, tuple(rgb) + (255,))
    out.putalpha(mark.getchannel("A"))
    return out


def tinted_mark(mark):
    """Light grayscale version for iOS's tinted appearance: luminance stretched into 140..255 so a
    one-colour mark becomes a white silhouette and multi-tone marks keep their inner detail."""
    import numpy as np
    from PIL import Image

    a = np.asarray(mark).astype(np.float32)
    lum = a[..., :3] @ np.array([0.2126, 0.7152, 0.0722], np.float32)
    vis = a[..., 3] > 128
    lo, hi = (np.percentile(lum[vis], 2), np.percentile(lum[vis], 98)) if vis.any() else (0, 255)
    g = np.full(lum.shape, 255.0) if hi - lo < 24 else 140 + 115 * np.clip((lum - lo) / (hi - lo), 0, 1)
    out = np.dstack([g, g, g, a[..., 3]]).astype(np.uint8)
    return Image.fromarray(out, "RGBA")


def rounded_mask(side: int, radius_frac: float):
    """Anti-aliased rounded-square alpha mask (drawn at 4x, downsampled)."""
    from PIL import Image, ImageDraw

    big = Image.new("L", (side * 4, side * 4), 0)
    ImageDraw.Draw(big).rounded_rectangle((0, 0, side * 4 - 1, side * 4 - 1), radius=round(side * 4 * radius_frac), fill=255)
    return big.resize((side, side), Image.LANCZOS)


def circle_mask(side: int):
    from PIL import Image, ImageDraw

    big = Image.new("L", (side * 4, side * 4), 0)
    ImageDraw.Draw(big).ellipse((0, 0, side * 4 - 1, side * 4 - 1), fill=255)
    return big.resize((side, side), Image.LANCZOS)


def solid(side_or_size, rgb):
    from PIL import Image

    size = (side_or_size, side_or_size) if isinstance(side_or_size, int) else side_or_size
    return Image.new("RGBA", size, tuple(rgb) + (255,))


def load_font(size: int, weight: int = 700):
    from PIL import ImageFont

    for path, index in FONT_CANDIDATES:
        try:
            if index is None:
                f = ImageFont.truetype(path, size)
                try:  # SF Pro variable axes: Width, Optical Size, GRAD, Weight
                    axes = {a["name"]: a for a in f.get_variation_axes()}
                    vals = []
                    for a in f.get_variation_axes():
                        n = a["name"]
                        vals.append(weight if n == b"Weight" else min(a["maximum"], max(a["minimum"], size))
                                    if n == b"Optical Size" else a["default"])
                    if b"Weight" in axes:
                        f.set_variation_by_axes(vals)
                except Exception:
                    pass
                return f
            if weight < 600:
                index = 0
            return ImageFont.truetype(path, size, index=index)
        except OSError:
            continue
    return ImageFont.load_default(size)


def _fit_text(draw, text: str, max_w: int, start: int, minimum: int, weight: int = 700):
    size = start
    while True:
        font = load_font(size, weight)
        if draw.textlength(text, font=font) <= max_w or size <= minimum:
            break
        size = max(minimum, int(size * 0.92))
    while draw.textlength(text, font=font) > max_w and len(text) > 2:
        text = text[:-2].rstrip() + "…"
    return font, text


def og_image(mark, name: str, bg, text_rgb):
    """1200x630 social card: mark left, name right, the pair centred."""
    from PIL import Image, ImageDraw

    W, H, margin, gap = 1200, 630, 90, 56
    canvas = solid((W, H), bg)
    w, h = mark.size
    s = min(340 / h, 420 / w)
    mw, mh = max(1, round(w * s)), max(1, round(h * s))
    scaled = resize_rgba(mark, (mw, mh))
    draw = ImageDraw.Draw(canvas)
    font, text = _fit_text(draw, name, W - 2 * margin - mw - gap, 150, 44)
    l, t, r, b = draw.textbbox((0, 0), text, font=font)
    group = mw + gap + (r - l)
    x0 = (W - group) // 2
    canvas.alpha_composite(scaled, (x0, (H - mh) // 2))
    draw.text((x0 + mw + gap - l, (H - (b - t)) // 2 - t), text, font=font, fill=tuple(text_rgb) + (255,))
    return canvas.convert("RGB")


def _source_info(mark_path: str) -> dict:
    """prompt/model/seed of the mark from its sidecar; a cutout's gaps are filled from its original."""

    def sidecar(p):
        try:
            rec = json.load(open(os.path.splitext(p)[0] + ".json", encoding="utf-8"))
            return rec if isinstance(rec, dict) else {}
        except Exception:
            return {}

    keys = ("prompt", "negative_prompt", "model", "model_name", "seed")
    rec = sidecar(mark_path)
    info = {k: rec.get(k) for k in keys}
    original = None
    if rec.get("mode") == "cutout" and isinstance(rec.get("inputs"), list) and rec["inputs"]:
        original = rec["inputs"][0]
        orig = sidecar(original) if isinstance(original, str) else {}
        for k in keys:
            if info[k] is None:
                info[k] = orig.get(k)
    return {"image": mark_path, "original": original, "has_sidecar": bool(rec), **info}


def safe_folder_name(name: str) -> str:
    s = re.sub(r"[^\w\- .&+()]+", "", name, flags=re.UNICODE).strip(" .")
    return re.sub(r"\s+", " ", s)[:64] or "Brand"


# ---- the kit ---------------------------------------------------------------------------
def parse_brandkit(body: dict) -> dict:
    if not isinstance(body, dict):
        raise ValueError("body must be a JSON object")
    name = body.get("name")
    if not isinstance(name, str) or not name.strip():
        raise ValueError("name is required")
    name = name.strip()[:80]
    mark, _ = check_input_image("mark", body.get("mark"))
    icon = None
    if body.get("icon") is not None:
        icon, _ = check_input_image("icon", body.get("icon"))
    bg = parse_hex_color("background", body["background"]) if body.get("background") is not None else None
    dark = parse_hex_color("dark_background", body["dark_background"]) if body.get("dark_background") is not None else None
    palette = body.get("palette")
    if palette is not None:
        if not isinstance(palette, list) or len(palette) > PALETTE_MAX:
            raise ValueError(f"palette must be a list of up to {PALETTE_MAX} #RRGGBB colours")
        palette = [parse_hex_color(f"palette[{i}]", c) for i, c in enumerate(palette)]
    padding = body.get("padding")
    if padding is None:
        padding = PADDING_DEFAULT
    if isinstance(padding, bool) or not isinstance(padding, (int, float)) or not PADDING_MIN <= padding <= PADDING_MAX:
        raise ValueError(f"padding must be a number between {PADDING_MIN} and {PADDING_MAX} (fraction of the icon side)")
    return {"name": name, "mark": mark, "icon": icon, "background": bg, "dark_background": dark,
            "palette": palette, "padding": float(padding)}


def api_brandkit(body: dict) -> dict:
    req = parse_brandkit(body)
    t0 = now()
    stamp = time.strftime("%Y%m%d-%H%M%S")
    root = os.path.join(BRANDS_DIR, safe_folder_name(req["name"]))
    out_dir = os.path.join(root, stamp)
    n = 2
    while os.path.exists(out_dir):
        out_dir = os.path.join(root, f"{stamp}-{n}")
        n += 1
    try:
        os.makedirs(out_dir)
    except OSError as e:
        raise ValueError(f"cannot create {out_dir}: {e.strerror or e}") from e
    try:
        result = build_brandkit(req, out_dir)
    except BaseException:
        shutil.rmtree(out_dir, ignore_errors=True)
        try:
            os.rmdir(root)  # only if no earlier kit lives there
        except OSError:
            pass
        raise
    log.info("brandkit %r -> %s (%d files, mark alpha=%s%s) in %.1fs", req["name"], out_dir,
             len(result["files"]), result["mark_alpha"],
             f", {len(result['warnings'])} warning(s)" if result["warnings"] else "", now() - t0)
    return result


def build_brandkit(req: dict, out: str) -> dict:
    from PIL import Image

    warnings: list[str] = []
    written: list[str] = []

    def save(img, rel: str, **kw) -> str:
        p = os.path.join(out, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        img.save(p, **kw)
        written.append(rel)
        return p

    def write_json(obj, rel: str) -> None:
        p = os.path.join(out, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8") as f:
            json.dump(obj, f, indent=2)
            f.write("\n")
        written.append(rel)

    m = prepare_mark(req["mark"])
    mark = m["image"]
    radius = _mark_radius(mark)
    if not m["has_alpha"]:
        if m["alpha"] == "border-key":
            warnings.append(f"The mark has no transparency; its plain {hex_color(m['key'])} background was keyed out "
                            "automatically. Use Remove Background for a cleaner cutout.")
        else:
            warnings.append("The mark has no transparency and no plain background, so it is used as an opaque tile "
                            "(no silhouettes; the tinted icon is a grey square). Use Remove Background first.")
    bg = req["background"] or (m["key"] if m["key"] else (255, 255, 255))
    dark = req["dark_background"] or darken_for_dark_mode(bg)
    palette = req["palette"] or dominant_colors(mark, PALETTE_DEFAULT)
    pad = req["padding"]
    art = None
    if req["icon"]:
        art_rgba, _ = _open_rgba(req["icon"])
        w, h = art_rgba.size
        side = min(w, h)
        art = art_rgba.crop(((w - side) // 2, (h - side) // 2, (w - side) // 2 + side, (h - side) // 2 + side))
        if w != h:
            warnings.append(f"icon art is {w}x{h}; centre-cropped to a square.")

    def icon_on(side: int, rgb, src=None, padding=pad, circle=SAFE_CIRCLE):
        """Opaque square icon: full-bleed art if given (src), else the mark placed on rgb."""
        if src is not None:
            return resize_rgba(Image.alpha_composite(solid(src.size, rgb), src), (side, side))
        c = solid(side, rgb)
        c.alpha_composite(place_mark(mark, side, padding, circle, radius))
        return c

    # -- mark/
    save(mark, "mark/mark.png", optimize=True)
    try:
        vectorize_file(os.path.join(out, "mark/mark.png"), os.path.join(out, "mark/mark.svg"), "logo")
        written.append("mark/mark.svg")
    except Exception as e:  # the raster kit is still useful without the SVG
        log.warning("brandkit: vectorize failed: %s", e)
        warnings.append(f"mark.svg was not created: {e}")
    if m["alpha"] != "none":
        save(silhouette(mark, (255, 255, 255)), "mark/mark-white.png", optimize=True)
        save(silhouette(mark, (0, 0, 0)), "mark/mark-black.png", optimize=True)
    else:
        warnings.append("mark-white.png / mark-black.png skipped (the mark has no transparency).")

    # -- ios/  (App Store icons must be opaque RGB; dark / tinted follow Xcode's appearances)
    light = icon_on(1024, bg, art)
    dark_icon = icon_on(1024, dark)
    tinted = solid(1024, (0, 0, 0))
    tinted.alpha_composite(place_mark(tinted_mark(mark), 1024, pad, SAFE_CIRCLE, radius))
    set_dir = "ios/AppIcon.appiconset"
    save(light.convert("RGB"), f"{set_dir}/AppIcon-1024.png", optimize=True)
    save(dark_icon.convert("RGB"), f"{set_dir}/AppIcon-1024-dark.png", optimize=True)
    save(tinted.convert("L").convert("RGB"), f"{set_dir}/AppIcon-1024-tinted.png", optimize=True)
    img = {"idiom": "universal", "platform": "ios", "size": "1024x1024"}
    write_json({
        "images": [
            {"filename": "AppIcon-1024.png", **img},
            {"appearances": [{"appearance": "luminosity", "value": "dark"}], "filename": "AppIcon-1024-dark.png", **img},
            {"appearances": [{"appearance": "luminosity", "value": "tinted"}], "filename": "AppIcon-1024-tinted.png", **img},
        ],
        "info": {"author": "xcode", "version": 1},
    }, f"{set_dir}/Contents.json")
    save(place_mark(mark, 1024, pad, SAFE_CIRCLE, radius), "ios/layers/icon-foreground.png", optimize=True)
    save(solid(1024, bg).convert("RGB"), "ios/layers/icon-background.png", optimize=True)

    # -- web/
    fav_pad = min(0.12, max(0.04, pad * 0.5))  # tiny sizes: the mark fills more of the tile

    def tile(side: int, padding=fav_pad, radius_frac=0.2):
        """Rounded-square tile (transparent corners) for favicons and purpose "any" icons."""
        c = icon_on(side, bg, art, padding, None)
        c.putalpha(rounded_mask(side, radius_frac))
        return c

    fav = {s: tile(s) for s in (16, 32, 48)}
    save(fav[48], "web/favicon.ico", format="ICO", sizes=[(16, 16), (32, 32), (48, 48)],
         append_images=[fav[16], fav[32]])
    save(fav[32], "web/favicon-32.png", optimize=True)
    save(icon_on(180, bg, art).convert("RGB"), "web/apple-touch-icon.png", optimize=True)  # iOS rounds it
    any_pad = max(0.06, pad * 0.6)
    for s in (192, 512):
        save(tile(s, any_pad, 0.2237), f"web/icon-{s}.png", optimize=True)
    for s in (192, 512):  # full bleed, mark inside the 80 % circle
        save(icon_on(s, bg, art).convert("RGB"), f"web/icon-maskable-{s}.png", optimize=True)
    text_rgb = max(((255, 255, 255), (11, 11, 15)), key=lambda c: contrast_ratio(c, bg))
    save(og_image(mark, req["name"], bg, text_rgb), "web/og-image.png", optimize=True)
    write_json({
        "icons": [
            {"src": "icon-192.png", "sizes": "192x192", "type": "image/png", "purpose": "any"},
            {"src": "icon-512.png", "sizes": "512x512", "type": "image/png", "purpose": "any"},
            {"src": "icon-maskable-192.png", "sizes": "192x192", "type": "image/png", "purpose": "maskable"},
            {"src": "icon-maskable-512.png", "sizes": "512x512", "type": "image/png", "purpose": "maskable"},
        ],
        "theme_color": hex_color(bg),
        "background_color": hex_color(bg),
    }, "web/manifest-icons.json")

    # -- preview.png
    save(contact_sheet(req["name"], mark, bg, dark, palette, out, m, warnings, art is not None), "preview.png", optimize=True)

    files = sorted(written) + ["brand.json"]
    write_json({
        "name": req["name"],
        "created": now(),
        "api": API_VERSION,
        "background": hex_color(bg),
        "dark_background": hex_color(dark),
        "palette": [hex_color(c) for c in palette],
        "og_text_color": hex_color(text_rgb),
        "padding": pad,
        "mark": req["mark"],
        "icon": req["icon"],
        "mark_has_alpha": m["has_alpha"],
        "mark_alpha": m["alpha"],
        "source": _source_info(req["mark"]),
        "files": files,
        "warnings": warnings,
    }, "brand.json")
    return {
        "dir": out,
        "files": [os.path.join(out, f) for f in files],
        "preview": os.path.join(out, "preview.png"),
        "mark_has_alpha": m["has_alpha"],
        "mark_alpha": m["alpha"],
        "background": hex_color(bg),
        "dark_background": hex_color(dark),
        "palette": [hex_color(c) for c in palette],
        "warnings": warnings,
    }


def contact_sheet(name, mark, bg, dark, palette, out, m, warnings, art: bool = False):
    """preview.png: iOS icons (light / dark / tinted, system mask) + maskable circle crop +
    apple-touch; the mark on light / dark / brand backgrounds and the silhouettes; the OG card;
    favicons at 1x and zoomed on light and dark tabs; palette swatches and notes."""
    from PIL import Image, ImageDraw

    W, H, M = 1800, 1300, 60
    ink, sub = (17, 17, 20), (110, 110, 118)
    sheet = solid((W, H), (242, 242, 245))
    d = ImageDraw.Draw(sheet)
    f_title, f_label, f_small = load_font(54, 700), load_font(22, 600), load_font(18, 400)

    def open_(rel, size=None):
        p = os.path.join(out, rel)
        if not os.path.exists(p):
            return None
        with Image.open(p) as im:
            if size:  # pick one entry of the .ico
                im.size = size
            return im.convert("RGBA")

    def label(x, y, text, font=f_label, fill=sub):
        d.text((x, y), text, font=font, fill=fill)

    def paste(img, x, y, mask=None):
        if mask is not None:
            img = img.copy()
            img.putalpha(Image.composite(img.getchannel("A"), Image.new("L", img.size, 0), mask))
        sheet.alpha_composite(img, (int(x), int(y)))

    # header + palette swatches
    d.text((M, 44), name, font=f_title, fill=ink)
    alpha_note = {"alpha": "transparent mark", "border-key": "opaque mark, plain background keyed out",
                  "none": "opaque mark (no transparency)"}[m["alpha"]]
    label(M, 112, f"Brand kit · {time.strftime('%Y-%m-%d %H:%M')} · {alpha_note}", f_small)
    label(M, 140, f"Background {hex_color(bg)}  ·  Dark {hex_color(dark)}", f_small)
    sw, x = 56, W - M + 30
    for c in reversed(palette):
        x -= sw + 30
        d.rounded_rectangle((x, 40, x + sw, 40 + sw), radius=12, fill=tuple(c), outline=(210, 210, 216), width=1)
        hx = hex_color(c)
        d.text((x + sw / 2 - d.textlength(hx, font=f_small) / 2, 104), hx, font=f_small, fill=sub)

    # row 1: iOS icons with the system's rounded mask, Android's circle crop of the maskable icon,
    # apple-touch-icon at 1x
    y, S, g = 196, 300, 42
    squircle = rounded_mask(S, 0.2237)
    items = [("iOS light", open_("ios/AppIcon.appiconset/AppIcon-1024.png"), squircle),
             ("iOS dark", open_("ios/AppIcon.appiconset/AppIcon-1024-dark.png"), squircle),
             ("iOS tinted", open_("ios/AppIcon.appiconset/AppIcon-1024-tinted.png"), squircle),
             ("Maskable, circle crop", open_("web/icon-maskable-512.png"), circle_mask(S))]
    for i, (t, img, mask) in enumerate(items):
        x = M + i * (S + g)
        if img is not None:
            paste(resize_rgba(img, (S, S)), x, y, mask)
        label(x, y + S + 10, t)
    if not art:  # safe-circle guide on the light icon (full-bleed icon art is the user's own layout)
        r = S * SAFE_CIRCLE / 2
        d.ellipse((M + S / 2 - r, y + S / 2 - r, M + S / 2 + r, y + S / 2 + r), outline=(255, 90, 90), width=1)
    ax = M + 4 * (S + g)
    at = open_("web/apple-touch-icon.png")
    if at is not None:
        paste(at, ax, y + S - 180, rounded_mask(180, 0.2237))
        label(ax, y + S + 10, "apple-touch 180")

    # row 2: the mark on light / dark / brand backgrounds, silhouettes
    y2, T, g2 = y + S + 64, 250, 28
    tiles = [("On white", (255, 255, 255), mark), ("On dark", (18, 18, 22), mark),
             ("On background", bg, mark), ("On dark bg", dark, mark)]
    white, black = open_("mark/mark-white.png"), open_("mark/mark-black.png")
    if white is not None and black is not None:
        tiles += [("mark-white", dark, white), ("mark-black", (255, 255, 255), black)]
    for i, (t, rgb, img) in enumerate(tiles):
        x = M + i * (T + g2)
        tile_ = solid(T, rgb)
        tile_.alpha_composite(place_mark(img, T, 0.14, None))
        tile_.putalpha(rounded_mask(T, 0.08))
        paste(tile_, x, y2)
        d.rounded_rectangle((x, y2, x + T - 1, y2 + T - 1), radius=round(T * 0.08), outline=(214, 214, 220), width=1)
        label(x, y2 + T + 10, t)

    # row 3: OG card | favicons on light and dark tabs (1x, then 16 at 4x and 32 at 3x) | notes
    y3 = y2 + T + 64
    og = open_("web/og-image.png")
    if og is not None:
        paste(resize_rgba(og, (600, 315)), M, y3)
        label(M, y3 + 325, "og-image 1200×630")
    fx, fw = M + 600 + 50, 470
    for row, stripe in enumerate(((255, 255, 255), (40, 40, 46))):
        sy = y3 + row * 160
        d.rounded_rectangle((fx, sy, fx + fw, sy + 140), radius=16, fill=stripe)
        cx = fx + 24
        for s in (16, 32, 48):
            fav = open_("web/favicon.ico", (s, s))
            if fav is not None:
                paste(fav, cx, sy + 70 - s // 2)
            cx += s + 22
        for s, z in ((16, 4), (32, 3)):
            fav = open_("web/favicon.ico", (s, s))
            if fav is not None:
                paste(fav.resize((s * z, s * z), Image.NEAREST), cx, sy + 70 - s * z // 2)
            cx += s * z + 22
    label(fx, y3 + 325, "favicon.ico 16 · 32 · 48 · zoomed")
    svg = os.path.join(out, "mark/mark.svg")
    notes = [f"mark.png {mark.size[0]}×{mark.size[1]} px (trimmed)",
             f"mark.svg {svg_path_count(svg)} paths, {os.path.getsize(svg) / 1024:.0f} KB" if os.path.exists(svg)
             else "mark.svg missing"]
    nx, ny = fx + fw + 50, y3
    for t in notes + warnings:
        for line in _wrap(d, t, f_small, W - M - nx):
            d.text((nx, ny), line, font=f_small, fill=ink if t in warnings else sub)
            ny += 26
        ny += 10
    return sheet.convert("RGB")


def svg_path_count(path: str) -> int:
    try:
        return open(path, encoding="utf-8").read().count("<path")
    except OSError:
        return 0


def _wrap(draw, text: str, font, max_w: int) -> list[str]:
    lines, cur = [], ""
    for word in text.split():
        cand = f"{cur} {word}".strip()
        if draw.textlength(cand, font=font) <= max_w or not cur:
            cur = cand
        else:
            lines.append(cur)
            cur = word
    return lines + ([cur] if cur else [])


# ======================================================================================
# HTTP
# ======================================================================================
def _models_with(flag: str) -> str:
    names = [e["name"] for e in CATALOG if e.get(flag)]
    return ", ".join(names) if names else "none"


def check_input_image(field: str, value) -> tuple[str, tuple[int, int]]:
    """Validate one input path -> (absolute path, (width, height) as the model will see it)."""
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"{field} must be a file path (string)")
    path = os.path.expanduser(value.strip())
    if not os.path.isabs(path):
        raise ValueError(f"{field} must be an absolute path, got {value!r}")
    if not os.path.exists(path):
        raise ValueError(f"{field}: file not found: {path}")
    if not os.path.isfile(path):
        raise ValueError(f"{field}: not a file: {path}")
    if not os.access(path, os.R_OK):
        raise ValueError(f"{field}: file is not readable (permissions): {path}")
    try:
        from PIL import Image

        with Image.open(path) as im:
            im.load()
            w, h = im.size
            try:
                if im.getexif().get(0x0112) in (5, 6, 7, 8):  # EXIF rotated 90°/270°
                    w, h = h, w
            except Exception:
                pass
    except Exception as e:
        raise ValueError(f"{field}: not a readable image ({type(e).__name__}): {path}") from e
    if w < 8 or h < 8:
        raise ValueError(f"{field}: image is too small ({w}x{h}): {path}")
    return path, (w, h)


def size_for_aspect(aspect: float, width: int | None, height: int | None, multiple: int) -> tuple[int, int]:
    """Output size following `aspect` (w/h): ~1 MP when both sides are open, else keep the given side."""

    def snap(v: float) -> int:
        v = int(round(v / multiple)) * multiple
        return max(MIN_SIDE, min(MAX_SIDE, v))

    if width is None and height is None:
        w = (TARGET_MEGAPIXELS_SIDE * TARGET_MEGAPIXELS_SIDE * aspect) ** 0.5
        return snap(w), snap(w / aspect)
    if width is None:
        return snap(height * aspect), height  # type: ignore[operator]
    if height is None:
        return width, snap(width / aspect)
    return width, height


def parse_generate(body: dict) -> tuple[dict, dict]:
    if not isinstance(body, dict):
        raise ValueError("body must be a JSON object")
    prompt = body.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        raise ValueError("prompt is required")
    mode = body.get("mode")
    if mode is None:
        mode = "generate"
    if not isinstance(mode, str) or mode not in MODES:
        raise ValueError(f"unknown mode {mode!r} (expected one of: {', '.join(MODES)})")
    model_id = body.get("model") or WORKER.loaded_id or DEFAULT_MODEL_ID
    if not isinstance(model_id, str):
        raise ValueError("model must be a string")
    entry = find_model(model_id)
    if entry is None:
        raise ValueError(f"unknown model {model_id!r}")
    if mode == "restyle" and not entry.get("restyle"):
        raise ValueError(f"{entry['name']} does not support restyle (image-to-image). Models that do: {_models_with('restyle')}")
    if mode == "edit" and not entry.get("edit_cls"):
        raise ValueError(f"{entry['name']} does not support edit mode. Use one of: {_models_with('edit_cls')}")
    multiple = 32 if mode == "edit" else 16  # Qwen-Image 2.1 edit needs multiples of 32

    def int_field(name, default, lo, hi):
        v = body.get(name)
        if v is None:
            return default
        if isinstance(v, bool) or not isinstance(v, (int, float)) or int(v) != v:
            raise ValueError(f"{name} must be an integer")
        v = int(v)
        if not lo <= v <= hi:
            raise ValueError(f"{name} must be between {lo} and {hi}")
        return v

    def side(name):
        v = body.get(name)
        if v is None:
            return None
        if isinstance(v, bool) or not isinstance(v, (int, float)):
            raise ValueError(f"{name} must be a number")
        v = int(round(float(v) / multiple)) * multiple
        if not MIN_SIDE <= v <= MAX_SIDE:
            raise ValueError(f"{name} must be between {MIN_SIDE} and {MAX_SIDE}")
        return v

    guidance = body.get("guidance")
    if guidance is not None and (isinstance(guidance, bool) or not isinstance(guidance, (int, float)) or not 0 <= guidance <= 30):
        raise ValueError("guidance must be a number between 0 and 30")
    neg = body.get("negative_prompt")
    if neg is not None and not isinstance(neg, str):
        raise ValueError("negative_prompt must be a string")
    steps = int_field("steps", None, 1, 200)

    images: list[str] = []
    sizes: list[tuple[int, int]] = []
    strength = None
    mask = None
    if mode in ("restyle", "edit"):
        raw = body.get("images")
        if isinstance(raw, str):
            raw = [raw]
        if not isinstance(raw, list) or not raw:
            raise ValueError(f"mode {mode!r} needs \"images\": a non-empty list of absolute image paths")
        if mode == "restyle":
            raw = raw[:1]  # only the first entry is the starting image
        else:
            limit = int(entry.get("max_edit_images") or 1)
            if len(raw) > limit:
                raise ValueError(f"too many images: {entry['name']} takes at most {limit} reference images, got {len(raw)}")
        for i, v in enumerate(raw):
            p, sz = check_input_image(f"images[{i}]", v)
            images.append(p)
            sizes.append(sz)
        if mode == "restyle":
            sv = body.get("strength")
            if sv is None:
                strength = STRENGTH_DEFAULT
            elif isinstance(sv, bool) or not isinstance(sv, (int, float)) or not STRENGTH_MIN <= sv <= STRENGTH_MAX:
                raise ValueError(f"strength must be a number between {STRENGTH_MIN} and {STRENGTH_MAX}")
            else:
                strength = round(float(sv), 4)
        if mode == "edit" and body.get("mask") is not None:
            mask, _ = check_input_image("mask", body.get("mask"))
        min_steps = 2
        if steps is not None and steps < min_steps:
            raise ValueError(f"mode {mode!r} needs at least {min_steps} steps")

    width, height = side("width"), side("height")
    if images and (width is None or height is None):
        w0, h0 = sizes[0]
        width, height = size_for_aspect(w0 / h0, width, height, multiple)
    width = width if width is not None else 1024
    height = height if height is not None else 1024
    req = {
        "prompt": prompt.strip(),
        "width": width,
        "height": height,
        "steps": steps,
        "seed": int_field("seed", None, 0, 2**32 - 1 - MAX_COUNT),
        "count": int_field("count", 1, 1, MAX_COUNT),
        "negative_prompt": neg if neg and neg.strip() else None,
        "guidance": float(guidance) if guidance is not None else None,
        "mode": mode,
        "images": images,
        "strength": strength,
        "mask": mask,
    }
    return req, entry


def copy_inputs(job: "Job") -> None:
    """Copy the job's input images (and mask) into INPUTS_DIR; job.inputs/job.mask = the copies."""
    if job.mode == "generate":
        return
    os.makedirs(INPUTS_DIR, exist_ok=True)

    def one(src: str, tag: str) -> str:
        ext = os.path.splitext(src)[1].lower()
        if not re.fullmatch(r"\.[a-z0-9]{1,5}", ext or ""):
            ext = ".png"
        dst = os.path.join(INPUTS_DIR, f"{job.id}-{tag}{ext}")
        try:
            shutil.copyfile(src, dst)
        except OSError as e:
            raise ValueError(f"could not copy input {src} to {INPUTS_DIR}: {e.strerror or e}") from e
        return dst

    copies: list[str] = []
    try:
        for n, src in enumerate(job.sources, start=1):
            copies.append(one(src, str(n)))
        job.mask = one(job.source_mask, "mask") if job.source_mask else None
    except ValueError:
        for c in copies:
            try:
                os.remove(c)
            except OSError:
                pass
        raise
    job.inputs = copies


def list_images(limit: int) -> list[dict]:
    try:
        names = [n for n in os.listdir(IMAGES_DIR) if n.lower().endswith(".png")]
    except OSError:
        return []
    items = []
    for n in names:
        p = os.path.join(IMAGES_DIR, n)
        try:
            items.append((os.path.getmtime(p), p))
        except OSError:
            pass
    items.sort(reverse=True)
    out = []
    for mtime, p in items[:limit]:
        rec = None
        side = p[:-4] + ".json"
        if os.path.isfile(side):
            try:
                rec = json.load(open(side, encoding="utf-8"))
                rec["path"] = p
                rec.setdefault("mode", "generate")  # pre-API-2 sidecars
                rec.setdefault("inputs", None)
                rec.setdefault("strength", None)
                rec.setdefault("mask", None)
            except Exception:
                rec = None
        if rec is None:
            w = h = None
            try:
                from PIL import Image

                with Image.open(p) as im:
                    w, h = im.size
            except Exception:
                pass
            rec = {"path": p, "prompt": None, "negative_prompt": None, "model": None, "model_name": None,
                   "seed": None, "width": w, "height": h, "steps": None, "guidance": None,
                   "quantize": None, "created": mtime, "duration_s": None,
                   "mode": None, "inputs": None, "strength": None, "mask": None}
        out.append(rec)
    out.sort(key=lambda r: r.get("created") or 0, reverse=True)
    return out


class Handler(BaseHTTPRequestHandler):
    server_version = "Atelier/3"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # quieter: only non-polling requests
        if self.command == "GET" and (self.path.startswith("/jobs/") or self.path.startswith("/health")):
            return
        log.info("%s %s", self.command, self.path)

    def _send(self, code: int, obj) -> None:
        data = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _err(self, code: int, msg: str) -> None:
        self._send(code, {"error": msg})

    def _body(self) -> dict:
        n = int(self.headers.get("Content-Length") or 0)
        if n > 1_000_000:
            raise ValueError("body too large")
        raw = self.rfile.read(n) if n else b""
        if not raw.strip():
            return {}
        try:
            return json.loads(raw)
        except json.JSONDecodeError as e:
            raise ValueError(f"invalid JSON: {e}") from e

    def do_GET(self):  # noqa: N802
        try:
            u = urlparse(self.path)
            path = u.path.rstrip("/") or "/"
            if path == "/health":
                with STATE_LOCK:
                    queued = sum(1 for j in JOBS.values() if j.status == "queued")
                self._send(200, {
                    "ok": True, "api": API_VERSION, "state": STATE["state"],
                    "loaded_model": WORKER.loaded_id, "queue": queued,
                    "loaded_variant": WORKER.loaded_variant if WORKER.loaded_id else None,
                    "models_dir": MODELS_DIR, "images_dir": IMAGES_DIR, "inputs_dir": INPUTS_DIR,
                    "brands_dir": BRANDS_DIR,
                    "memory": mlx_memory_gb(), "pid": os.getpid(),
                })
            elif path == "/models":
                loaded = WORKER.loaded_id
                recs = [model_record(e, loaded) for e in CATALOG] + [model_record(e, loaded) for e in scan_custom()]
                self._send(200, recs)
            elif path == "/jobs":
                with STATE_LOCK:
                    jobs = sorted(JOBS.values(), key=lambda j: j.created, reverse=True)
                self._send(200, [j.to_dict() for j in jobs[:50]])
            elif path.startswith("/jobs/"):
                jid = path[len("/jobs/"):]
                with STATE_LOCK:
                    job = JOBS.get(jid)
                if job is None:
                    self._err(404, "no such job")
                else:
                    self._send(200, job.to_dict())
            elif path == "/images":
                qs = parse_qs(u.query)
                try:
                    limit = max(1, min(1000, int(qs.get("limit", ["50"])[0])))
                except ValueError:
                    return self._err(400, "limit must be an integer")
                self._send(200, list_images(limit))
            else:
                self._err(404, "not found")
        except BrokenPipeError:
            pass
        except Exception as e:
            log.error("GET %s failed:\n%s", self.path, traceback.format_exc())
            try:
                self._err(500, f"{type(e).__name__}: {e}")
            except Exception:
                pass

    def do_POST(self):  # noqa: N802
        try:
            path = urlparse(self.path).path.rstrip("/")
            try:
                body = self._body()
            except ValueError as e:
                return self._err(400, str(e))
            if path == "/generate":
                try:
                    req, entry = parse_generate(body)
                except ValueError as e:
                    return self._err(400, str(e))
                job = Job(req, entry)
                try:
                    copy_inputs(job)
                except ValueError as e:
                    return self._err(400, str(e))
                with STATE_LOCK:
                    JOBS[job.id] = job
                WORKER.q.put(job.id)
                log.info("queued job %s model=%s mode=%s %dx%d count=%d%s", job.id[:8], job.model, job.mode,
                         job.width, job.height, job.count,
                         f" inputs={len(job.inputs or [])} strength={job.strength}" if job.mode != "generate" else "")
                self._send(200, {"job_id": job.id})
            elif path.startswith("/jobs/") and path.endswith("/cancel"):
                jid = path[len("/jobs/"):-len("/cancel")]
                with STATE_LOCK:
                    job = JOBS.get(jid)
                    if job is None:
                        return self._err(404, "no such job")
                    job.cancel_requested = True
                    if job.status == "queued":
                        job.status = "cancelled"
                        job.finished = now()
                self._send(200, {"ok": True})
            elif path in ("/vectorize", "/palette", "/brandkit"):
                # CPU-only (Pillow / vtracer subprocess); runs on this HTTP thread, never touches MLX.
                fn = {"/vectorize": api_vectorize, "/palette": api_palette, "/brandkit": api_brandkit}[path]
                try:
                    result = fn(body)
                except ValueError as e:
                    return self._err(400, str(e))
                self._send(200, result)
            elif path == "/unload":
                busy = WORKER.current_job is not None
                WORKER.unloaded_event.clear()
                WORKER.unload_event.set()
                done = False if busy else WORKER.unloaded_event.wait(timeout=15)
                self._send(200, {"ok": True, "unloaded": bool(done), "deferred": busy})
            elif path == "/shutdown":
                self._send(200, {"ok": True})
                threading.Thread(target=shutdown, name="shutdown", daemon=True).start()
            else:
                self._err(404, "not found")
        except BrokenPipeError:
            pass
        except Exception as e:
            log.error("POST %s failed:\n%s", self.path, traceback.format_exc())
            try:
                self._err(500, f"{type(e).__name__}: {e}")
            except Exception:
                pass


HTTPD: ThreadingHTTPServer | None = None


def shutdown() -> None:
    log.info("shutdown requested")
    job = WORKER.current_job
    if job is not None:
        job.cancel_requested = True
    with STATE_LOCK:
        for j in JOBS.values():
            if j.status == "queued":
                j.status = "cancelled"
                j.finished = now()
    time.sleep(0.3)
    try:
        if HTTPD is not None:
            HTTPD.shutdown()
    finally:
        logging.shutdown()
        os._exit(0)


def port_in_use() -> bool:
    try:
        with socket.create_connection((HOST, PORT), timeout=0.5):
            return True
    except OSError:
        return False


def main() -> None:
    global HTTPD
    if port_in_use():
        print(f"[atelier] port {PORT} already in use; another server is running. Exiting.", flush=True)
        return
    ensure_dirs()
    try:
        ThreadingHTTPServer.allow_reuse_address = True
        ThreadingHTTPServer.daemon_threads = True
        HTTPD = ThreadingHTTPServer((HOST, PORT), Handler)
    except OSError as e:
        print(f"[atelier] cannot bind {HOST}:{PORT} ({e}); exiting.", flush=True)
        return
    log.info("Atelier server pid %d on http://%s:%d (models=%s images=%s inputs=%s brands=%s idle=%gmin)",
             os.getpid(), HOST, PORT, MODELS_DIR, IMAGES_DIR, INPUTS_DIR, BRANDS_DIR, IDLE_MINUTES)
    WORKER.start()
    try:
        HTTPD.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        log.info("server stopped")


if __name__ == "__main__":
    main()
