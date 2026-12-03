# Atelier — local image generation studio (shared contract)

Atelier is a native macOS app + local server for running
open image models (Z-Image, Qwen-Image, FLUX.2, …) locally on Apple Silicon via
[mflux](https://pypi.org/project/mflux/) (MLX). Machine: M2 Pro, 32 GB unified memory, macOS 27, Xcode 27.

Everything here is the contract between the three components. Change it only by
updating this file.

## Paths

| What | Path |
|---|---|
| Source repo | `~/Desktop/DEV/Atelier/` (`server/`, `app/`, `install.sh`) |
| User-facing root | `~/Atelier/` |
| Models folder | `~/Atelier/Models/` |
| — downloaded catalog models | `~/Atelier/Models/hub/` (server sets `HF_HUB_CACHE` to this) |
| — user-dropped models | `~/Atelier/Models/custom/<folder>/` + optional `atelier.json` |
| Generated images | `~/Atelier/Images/` (`<YYYYMMDD-HHMMSS>-<slug>-<seed>.png` + same-name `.json` sidecar) |
| Installed runtime scripts | `~/.local/share/atelier/server.py`, `~/.local/share/atelier/mcp.py` |
| Python for the server | `~/.local/share/uv/tools/mflux/bin/python` (mflux 0.24.0 installed as a uv tool) |
| Server log | `~/Library/Logs/Atelier/server.log` |
| App bundle | `~/Applications/Atelier.app` |

`custom/<folder>/atelier.json` (optional): `{"name": "My Qwen finetune", "base_model": "qwen-image", "quantize": 4}`.
If absent, the server guesses `base_model` from the folder name and skips the folder if it can't.

## Starting the server (clients do this)

1. `GET http://127.0.0.1:7861/health` with ~1 s timeout.
2. If it fails, spawn detached (new session, stdout/stderr appended to the log):
   `~/.local/share/uv/tools/mflux/bin/python -I ~/.local/share/atelier/server.py`
3. Poll `/health` every 0.5 s for up to 30 s.

The server is single-instance (exit quietly if the port is taken), binds 127.0.0.1 only,
keeps **at most one model loaded** (switching models unloads the previous one — RAM is 32 GB),
runs jobs one at a time from a FIFO queue, and unloads the model after 15 idle minutes
(`ATELIER_IDLE_MINUTES`). The process itself stays up (it's tiny when unloaded).

## HTTP API — `http://127.0.0.1:7861`, JSON in/out

### `GET /health`
```json
{"ok": true, "api": 1, "state": "idle|downloading|loading|generating",
 "loaded_model": "z-image-turbo" | null, "queue": 0,
 "models_dir": "/Users/.../Atelier/Models", "images_dir": "/Users/.../Atelier/Images"}
```

### `GET /models`
```json
[{"id": "z-image-turbo", "name": "Z-Image Turbo", "family": "Z-Image",
  "description": "Fast 6B model, great photorealism & text. 8–9 steps.",
  "source": "catalog" | "custom", "downloaded": true, "download_gb": 31.0,
  "default_steps": 9, "default_quantize": 8, "default_guidance": null,
  "supports_negative_prompt": false, "loaded": true}]
```
`id` is what you pass to `/generate`. Custom models get id `custom/<folder>`.

### `POST /generate`
Request (only `prompt` required):
```json
{"prompt": "...", "model": "z-image-turbo", "width": 1024, "height": 1024,
 "steps": null, "seed": null, "count": 1, "negative_prompt": null, "guidance": null}
```
`width`/`height` are rounded to multiples of 16 and must end up within 128–2048; `count` 1–4
(consecutive seeds starting at `seed`, or random); `steps` 1–200. `null` means "model default".
`model` omitted → the currently loaded model, else `z-image-turbo`. A negative prompt / guidance is
silently ignored by models that don't support it (sidecar then records `null`). Response:
`{"job_id": "<uuid>"}`. 400 on bad input (`{"error": "..."}`).

### `GET /jobs/<id>`
```json
{"id": "...", "status": "queued|downloading|loading|generating|decoding|done|error|cancelled",
 "model": "z-image-turbo", "prompt": "...", "width": 1024, "height": 1024,
 "count": 2, "image_index": 0, "step": 3, "total_steps": 9,
 "download_progress": 0.42 | null,
 "images": [{"path": "/Users/.../Atelier/Images/....png", "seed": 123, "width": 1024, "height": 1024}],
 "error": null, "created": 1761600000.0, "started": ..., "finished": ...}
```
`images` fills in as each image finishes. `step` = steps completed for the current image.

### `POST /jobs/<id>/cancel` → `{"ok": true}` (queued → cancelled immediately; running → stops at next step)
### `GET /images?limit=50` → newest-first list of sidecar records (below), plus PNGs without sidecars (`prompt` = null).
### `POST /unload` → frees the model: `{"ok": true, "unloaded": bool, "deferred": bool}` (deferred = a job is running; it unloads after that job). `POST /shutdown` → exits the process.

### Server additions (optional for clients)
- `/health` also has `"memory": {"active_gb", "cache_gb", "peak_gb"}` (MLX) and `"pid"`.
- `/models` entries also have `"gated": bool` (HF license + `hf auth login` needed before download) and
  `"base_model"` (catalog id, custom models only; else null).
- `GET /jobs` → the 50 most recent jobs (same shape as `/jobs/<id>`).
- Errors from a job are human-readable in `error`, e.g. for gated repos: "This model is gated — accept its
  license at https://huggingface.co/<repo> and run `hf auth login`".
- Env: `ATELIER_PORT` (7861), `ATELIER_IDLE_MINUTES` (15), `ATELIER_QUANTIZE='{"<id>": 4}'` (per-model
  quantize override), `ATELIER_IMAGES_DIR` (`~/Atelier/Images`), `ATELIER_INPUTS_DIR` (`~/Atelier/Inputs`)
  (output / input-copy folders; for tests and alternate libraries — `/health` reports the effective paths).

### Sidecar `<image>.json`
```json
{"path": "...png", "prompt": "...", "negative_prompt": null, "model": "z-image-turbo",
 "model_name": "Z-Image Turbo", "seed": 123, "width": 1024, "height": 1024, "steps": 9,
 "guidance": null, "quantize": 8, "created": 1761600000.0, "duration_s": 21.4}
```

## Image input (API 2) — restyle & edit

Clients and server are on the same Mac, so inputs are passed as **absolute file paths** (no uploads).

### `POST /generate` — new optional fields
```json
{"mode": "generate" | "restyle" | "edit",
 "images": ["/Users/.../photo.png", "..."],
 "strength": 0.6,
 "mask": "/Users/.../mask.png"}
```
- `mode` defaults to `"generate"` (current behaviour). `images` (and `strength`, `mask`) are ignored for `"generate"`.
- **restyle** (image-to-image): exactly the first entry of `images` is used as the starting image (extra
  entries are ignored, not validated, not copied).
  `strength` = **how much the model changes it**, 0.05–0.95, default 0.6 (0 ≈ keep the input, 1 ≈ ignore it).
  The server maps this onto mflux's `image_strength` in whatever direction mflux defines it.
  (mflux: higher `image_strength` = closer to the input. The server instead picks the start step itself:
  the one whose noise level σ is closest to `strength ** 0.4` — 0.3 → σ≈0.62 (subtle), 0.6 → 0.82
  (restyled, composition kept), 0.8 → 0.91 (mostly the prompt), 0.95 → 0.98 — so a value means about the
  same on every model/schedule; tuned on Z-Image Turbo, where σ ≤ 0.6 barely changes anything. At least
  one step is always skipped and one run, so with few steps (FLUX.2 Klein: 4) strength is coarse.)
  Progress `total_steps` drops to the steps actually run once denoising starts. Needs `steps` ≥ 2.
  If explicit `width`/`height` have a different aspect ratio than the input, the input is center-cropped to
  the output aspect (not stretched).
  Works on any model whose `/models` entry has `supports_restyle: true` (all catalog models; custom models
  inherit their base's flags).
- **edit** (instruction editing): 1–`max_edit_images` reference images + an instruction as `prompt`
  ("make the sky purple", "put the character from image 1 in the scene from image 2"). `strength` is ignored.
  Only models with `supports_edit: true` (Qwen-Image 2.1 / 2.1 Turbo, via mflux's `QwenImage21Edit`,
  same weights). The edit variant counts as a separate loaded model (switching unloads the other);
  `/health.loaded_model` stays the model id and `/health.loaded_variant` says `"txt2img"` or `"edit"`.
  Edit sizes are multiples of **32** (Qwen-Image 2.1 requirement; explicit sizes are rounded to 32), `steps`
  ≥ 2, defaults as mflux's `mflux-generate-qwen21-edit` CLI (8 steps Turbo / 40 base, output_resolution 1024,
  KV cache on). Optional **`"mask": "/abs/path.png"`** (edit only): inpaint mask over the first reference
  (white = repaint, black = keep exactly); copied to `Inputs/<job_id>-mask.<ext>` and recorded as `"mask"`.
- If `width`/`height` are `null` and `images` is non-empty, the output size follows the **first input's
  aspect ratio** at ~1 megapixel (multiples of 16; 32 for edit; clamped to 128–2048). Explicit sizes still
  win; if only one side is given, the other follows the aspect. (EXIF orientation is applied.)
- Before running, the server copies each input to `~/Atelier/Inputs/<job_id>-<n>.<ext>` (`n` from 1, in
  `images` order; ext lowercased) so history survives the originals being moved; the copies' paths are what
  the job and sidecar record. The copy happens synchronously in `POST /generate`, so it's done when the
  `job_id` comes back.
- Paths must be absolute (`~` is expanded). 400 with a readable `error` for: unknown mode, mode unsupported
  by the model, missing `images`, missing/non-file/unreadable image (or mask), too many images, `strength`
  out of range (restyle), `steps` < 2 (restyle/edit).

### Response / record additions
- `/health`: `"api": 2`, `"inputs_dir": "/Users/.../Atelier/Inputs"`.
- `/models` entries: `"supports_restyle": bool`, `"supports_edit": bool`, `"max_edit_images": int | null`.
- `/health`: `"loaded_variant": "txt2img" | "edit" | null`.
- `/jobs/<id>` and sidecars: `"mode"`, `"inputs": [paths] | null`, `"strength": float | null` (restyle only),
  `"mask": path | null`. `/images` fills these in for pre-API-2 sidecars (`"mode": "generate"`, others null)
  and PNGs without sidecars (`"mode": null`).

## LoRA presets
A `custom/<folder>/atelier.json` with `"loras": [{"file": "<relative path>", "scale": 1.0}, ...]` is a LoRA
preset: it loads the `base_model` catalog weights from `hub/` (downloading them if missing) with those LoRAs
baked in (`lora_paths` / `lora_scales` on the mflux class, txt2img and edit variants alike), and inherits the
base's capabilities. `"weights": "folder"` uses the folder's own weights instead. `downloaded` = the base is
downloaded and at least one listed LoRA file exists. Note: baking into a q4 model re-quantizes the touched
layers at q8 (mflux keeps the LoRA delta above the quantization step), so presets use more memory than the base
(Qwen 2.1 Turbo + rank-128 LoRA: ~23 GB resident / ~29 GB peak for 1024² txt2img; edit ~20 GB peak).

## Brand Kit (API 3)

A unified way to turn one generated mark into a ready-to-ship brand folder for any app. Flow in the app:
generate with the **Z-Image Turbo · Logo** / **· App Icons** presets (LoRA presets in `custom/`) →
**Remove Background** (app-side) → **Export SVG** / **Make Brand Kit…** (server-side).

### Remove Background — app-side (Swift), no server call
- If the image's border is a near-uniform colour (typical for logo output on a plain background), colour-key it:
  flood-fill from the edges with a tolerance on colour distance, soft 1–2 px alpha edge, so same-coloured
  interior areas are kept. Otherwise use Vision `VNGenerateForegroundInstanceMaskRequest`.
- Save `<original-stem>-cutout.png` (RGBA) in the images dir with a sidecar:
  `{"mode": "cutout", "inputs": [original], "method": "colorkey"|"vision", ...prompt/model copied from the original}`.
- Recommended for colour-key: un-blend the key colour K instead of keeping the original RGB under a soft alpha —
  alpha from the distance to K (a ramp, not a hard cut), colour = (P − (1 − α)·K) / α. Logo output often has a
  soft glow; kept as-is, the glow becomes an opaque dark (navy-tinted) ring that shows on light backgrounds and
  in the SVG. The server softens fringes of cutouts it receives (soft pixels take the nearest solid colour) but
  cannot fix glow pixels the cutout made fully opaque.

### Server-side Brand Kit — common
- `/health`: `"api": 3`, `"brands_dir": "/Users/.../Atelier/Brands"` (env `ATELIER_BRANDS_DIR`). vtracer's
  interpreter can be overridden with `ATELIER_TOOLS_PYTHON`.
- All three endpoints are synchronous and CPU-only (Pillow/numpy in the server, vtracer in a subprocess): they
  never load or touch a model and don't go through the job queue (a kit takes ~1–3 s). Paths are absolute (`~` expanded), validated like `/generate` images.

### `POST /vectorize`
`{"path": "<png>", "preset": "logo" | "detailed"}` → `{"svg": "<path>.svg", "bytes": n, "paths": n}`.
Runs vtracer in `~/.local/share/atelier/tools-venv/bin/python` (subprocess; vtracer + Pillow installed there).
`logo` = few colours, smooth splines, speckle filtering (clean marks); `detailed` = more colours/layers.
Writes the SVG next to the input. Transparent pixels stay transparent.
- `preset` defaults to `"logo"`. The SVG is `<input stem>.svg` in the input's folder (overwritten if it exists),
  with a `viewBox` and `width`/`height` = the input's pixel size. `paths` = number of `<path>` elements.
- `logo` traces the solid shape (alpha ≥ 75 %, so soft glows aren't traced as rings) reduced to ≤ 6 dominant
  colours; `detailed` keeps vtracer's own colour clustering (alpha ≥ 50 %). Inputs under 1024 px are upscaled
  before tracing. Typical sizes: a flat 2-colour mark ≈ 3 paths / 6 KB; a glowing AI logo ≈ 10–50 paths /
  25–90 KB (`logo`) vs ≈ 550–600 paths / 400–550 KB (`detailed`).
- 400 for a bad path/preset, an unwritable folder, a missing tools venv, vtracer failing or taking > 180 s.

### `POST /palette`
`{"path": "<png>", "count": 6}` → `{"colors": ["#RRGGBB", ...]}` — dominant colours of the opaque pixels, most
prominent first (for the kit sheet's colour suggestions).
`count` 1–16 (default 6); fewer colours come back when the image has fewer. Near-identical shades are merged
(ΔE < 14), slivers < 0.4 % dropped, and so are blends of two stronger colours (anti-aliasing, a glow fading into
the background). For an opaque image the background colour is included (usually first).

### `POST /brandkit`
```json
{"name": "Uprights", "mark": "<transparent png>", "background": "#14234A", "dark_background": "#060A18",
 "palette": ["#F0BE1E", "#14234A"], "icon": null, "padding": 0.18}
```
`mark` should be a cutout (alpha); an opaque image is accepted and used as-is. `icon` optionally supplies
full-bleed square icon art instead of compositing the mark onto `background`. Writes
`~/Atelier/Brands/<Name>/<YYYYMMDD-HHMMSS>/` (override root with `ATELIER_BRANDS_DIR`) and returns
`{"dir": ..., "files": [...], "preview": "<dir>/preview.png"}`:
- `mark/` — `mark.png` (trimmed, ≤ 2048 px), `mark.svg`, `mark-white.png`, `mark-black.png` (silhouettes)
- `ios/AppIcon.appiconset/` — Xcode-ready `Contents.json` + 1024² universal icon, dark and tinted appearance
  variants (mark inside the safe area); `ios/layers/` — `icon-foreground.png` (transparent),
  `icon-background.png` for Icon Composer
- `web/` — `favicon.ico` (16/32/48), `favicon-32.png`, `apple-touch-icon.png` (180), `icon-192.png`,
  `icon-512.png`, `icon-maskable-192.png`, `icon-maskable-512.png` (mark within the 80 % safe zone),
  `og-image.png` (1200×630, mark + name), `manifest-icons.json` snippet
- `brand.json` — name, colours, files, and the source image's prompt/model/seed (from its sidecar)
- `preview.png` — a contact sheet of the kit (icons light/dark/tinted, favicon sizes, mark on light and dark)
Errors are 400 with a readable message.

Details (server behaviour, API 3):
- Only `name` and `mark` are required. `background` default: the keyed border colour of an opaque mark, else
  `#FFFFFF`. `dark_background` default: `background` darkened (scaled toward black to luminance ≤ 0.02, at most
  35 % of the original). `palette` default: `/palette` of the trimmed mark. `padding` 0–0.4 = margin on each side
  as a fraction of the icon side (default 0.18). `<Name>` is the name with path-unsafe characters removed; a
  second kit in the same second gets `-2`.
- **Opaque marks (deviation from "used as-is")**: if the border is a near-uniform colour K, the server keys it
  out itself (each pixel unmixed as α·F + (1−α)·K, F = nearest solid mark colour, so glows become translucent);
  `mark_alpha: "border-key"`. Otherwise the image is used as-is as an opaque tile (`"none"`): mark-white/black
  are skipped and the tinted icon is a grey square. Either way `mark_has_alpha: false` and a warning.
- Placement: transparent margins are trimmed (alpha > 8), the mark is scaled with LANCZOS (premultiplied
  alpha) to fit inside the padded box **and** inside the centred circle of 80 % diameter (PWA maskable safe
  zone; also inside iOS's squircle), then centred. Favicons / `icon-192|512` (purpose `any`) use tighter
  padding (padding/2, 4–12 %, resp. 60 %) on a rounded tile with transparent corners; `apple-touch-icon` and
  the maskable icons are full-bleed `background`.
- `ios/AppIcon.appiconset/`: `AppIcon-1024.png` (mark on `background`), `AppIcon-1024-dark.png` (mark on
  `dark_background`), `AppIcon-1024-tinted.png` (mark as a light grayscale silhouette — luminance mapped to
  140–255, one-colour marks pure white — on black); all opaque RGB. `Contents.json` = three
  `{"idiom": "universal", "platform": "ios", "size": "1024x1024"}` entries, the 2nd/3rd with
  `"appearances": [{"appearance": "luminosity", "value": "dark" | "tinted"}]` (compiles cleanly with `actool`).
  `ios/layers/icon-foreground.png` = the placed mark on transparent 1024², `icon-background.png` = solid
  `background`.
- `icon` art (centre-cropped to square) replaces the mark-on-background for `AppIcon-1024.png`, favicons,
  `apple-touch-icon`, `icon-*` and `icon-maskable-*`; the dark/tinted icons, layers, silhouettes and OG card
  still come from the mark.
- `og-image.png`: mark left, name right in SF Pro Bold (fallback Helvetica Neue Bold), shrunk to fit / ellipsised,
  on `background`; text white or near-black, whichever contrasts more.
- `web/manifest-icons.json`: `{"icons": [{src, sizes, type, purpose: "any" | "maskable"}, ...], "theme_color",
  "background_color"}` (paths relative to `web/`).
- Response also has `"mark_has_alpha"`, `"mark_alpha": "alpha" | "border-key" | "none"`, the effective
  `"background"`, `"dark_background"`, `"palette"`, and `"warnings": [str]` (e.g. opaque mark; `mark.svg` not
  created because vtracer failed — the rest of the kit is still written). `files` are absolute paths.
- `brand.json`: `name, created, api, background, dark_background, palette, og_text_color, padding, mark, icon,
  mark_has_alpha, mark_alpha, warnings, files` (relative to the kit folder) and `source: {image, original,
  has_sidecar, prompt, negative_prompt, model, model_name, seed}` — from the mark's sidecar; for a
  `mode: "cutout"` sidecar, missing fields are filled from the sidecar of `inputs[0]` (`original`).
- On an error nothing is left behind (the half-written kit folder is removed).
