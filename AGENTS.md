# AGENTS.md — Integrating `godot-ml-upscaler` into a Godot 4.7+ 3D Project

> Copy-paste this file (or prompt your coding agent with it) to integrate [`godot-ml-upscaler`](https://github.com/MILES-FAN/godot-ml-upscaler) (FSR 3.1, Intel XeSS, AMD FSR 4, NVIDIA DLSS, and enhanced MetalFX Temporal) into a Godot 4.7+ Forward+ 3D project cleanly and safely.

---

## 1. Mission & Pre-Flight Inspection

Your job is to install and integrate `godot-ml-upscaler` into this Godot project, respecting its existing architecture (settings system, camera setup, anti-aliasing, UI, and tests).

Before modifying any files, inspect the repository to determine:
1. **Godot version & renderer** (`project.godot`):
   - Requires **Godot 4.7+** and **Forward+** (`rendering/renderer/rendering_method` = `"forward_plus"` or unset default).
   - If the project uses Mobile or Compatibility, stop and inform the user — temporal ML upscalers require Forward+ (`RenderingDevice`).
2. **Existing graphics / settings architecture**:
   - Check whether the project already has a graphics settings manager/autoload, options resource/save file, and settings UI page.
   - If yes: integrate cleanly into the existing system rather than creating a parallel one.
   - If no: create a clean, self-contained Autoload controller (e.g. `UpscalerManager`) and expose a minimal API (and optional debug hotkey if appropriate) so the user can test and wire UI later.
3. **Cameras, `World3D`, and `SubViewport`s**:
   - Check if the game switches between multiple `Camera3D` nodes, swaps `World3D`, or uses auxiliary `SubViewport`s (icons, minimaps, reflections, shadow capture).
4. **Anti-aliasing & post-processing**:
   - Search for any code setting `msaa_3d`, `screen_space_aa`, `use_taa`, `scaling_3d_mode`, `scaling_3d_scale`, `fsr_sharpness`, or `camera.compositor`.
5. **Existing tests & export/CI scripts**:
   - Identify test runners and Windows/macOS/Linux export workflows so nothing breaks and export packaging stays valid.

---

## 2. Installing the Plugin (`addons/ml_upscaler`)

- **Repository**: `https://github.com/MILES-FAN/godot-ml-upscaler.git`
- Pick the installation workflow that matches the user's setup:

### Option A — Release Archive or Copy from Default Branch (`master`) *(most common for standalone projects)*
- **Recommended (Release ZIP)**: Download `ml-upscaler-addon-<version>.zip` from GitHub Releases and extract it into the project root. It already contains `addons/ml_upscaler/` with real Windows DLLs and `addons/ml_upscaler/licenses/ml_upscaler_LICENSE.txt`.
- **From Git (`master`)**: The default branch (`master`) contains the full demo project (`project.godot`, `demo/`, `addons/ml_upscaler/`).
  - **Do NOT** drop the whole repository (including its `project.godot`) into the game project — Godot ignores any subfolder containing a `project.godot`.
  - Clone with Git LFS and **copy ONLY `addons/ml_upscaler/`** plus the root `LICENSE` (e.g. into `addons/ml_upscaler/licenses/ml_upscaler_LICENSE.txt`):
    ```bash
    git clone https://github.com/MILES-FAN/godot-ml-upscaler.git /tmp/godot-ml-upscaler
    git -C /tmp/godot-ml-upscaler lfs pull   # required on Windows for real DLLs
    cp -r /tmp/godot-ml-upscaler/addons/ml_upscaler ./addons/ml_upscaler
    cp /tmp/godot-ml-upscaler/LICENSE ./addons/ml_upscaler/licenses/ml_upscaler_LICENSE.txt
    ```
- *(Warning: GitHub's "Download ZIP" / "Source code (zip)" buttons download ~130-byte LFS text pointers instead of the real Windows `.dll` files. On Windows, always use `ml-upscaler-addon-<version>.zip` from Releases or clone with `git-lfs`.)*

### Option B — Git Submodule via the `addon` Branch *(cleanest for Git-managed projects & CI)*
The **`addon` branch** contains **only** the plugin files at the repository root (including `LICENSE`, with no `project.godot` or `demo/`), so it can be mounted directly at `addons/ml_upscaler`:
```bash
git submodule add -b addon https://github.com/MILES-FAN/godot-ml-upscaler.git addons/ml_upscaler
```
*(CRITICAL: for a submodule at `addons/ml_upscaler`, always specify `-b addon` — never `master`.)*

### Platform binaries & Git LFS
- `addons/ml_upscaler/bin/` stores the 6 bundled Windows `.dll` files (~170 MB total: `ml_upscaler.dll`, `libxess.dll`, `amd_fidelityfx_loader_vk.dll`, `amd_fidelityfx_upscaler_vk.dll`, `amd_fidelityfx_loader_dx12.dll`, `amd_fidelityfx_upscaler_dx12.dll`) via **Git LFS** (`*.dll` in `.gitattributes`). `ml_upscaler_layer.json` and macOS `libml_upscaler.dylib` are regular files in `bin/`, not LFS pointers.
- **On Windows** (or when preparing a Windows export): pull the real binaries and verify they are not ~130-byte LFS text pointers:
  ```bash
  # For Option B (submodule):
  git -C addons/ml_upscaler lfs install --local
  git -C addons/ml_upscaler lfs pull
  ```
  Verify that no `addons/ml_upscaler/bin/*.dll` begins with `version https://git-lfs`.
- **On macOS / Linux** (if `git-lfs` is not needed for local runs):
  ```bash
  GIT_LFS_SKIP_SMUDGE=1 git submodule update --init addons/ml_upscaler
  ```
  (macOS uses `libml_upscaler.dylib` + MetalFX Temporal / FSR 3.1 compute shaders; Linux uses FSR 3.1 compute shaders.)
- **NVIDIA DLSS (`nvngx_dlss.dll`)**:
  - **NEVER** commit `nvngx_dlss.dll` to git or bundle it into distributed packages.
  - To enable DLSS locally, tell the user to place NVIDIA's `nvngx_dlss.dll` in `addons/ml_upscaler/bin/` (editor) or next to the exported `.exe` (release build).

### Registering the GDExtension
After adding `addons/ml_upscaler/`, run a headless import so Godot registers `ml_upscaler.gdextension`, imports `internal/fsr3.glsl`, and exposes `class_name MLUpscaler`:
```bash
godot --path . --headless --import
```
*(If the very first import crashes once right after adding the GDExtension, run `--import` a second time.)*

---

## 3. Exact `MLUpscaler` Public API Reference

Script path: `res://addons/ml_upscaler/ml_upscaler.gd` (`class_name MLUpscaler extends CompositorEffect`).
Do **not** invent methods or enum values outside this verified API:

### Enums
- `MLUpscaler.Backend`:
  - `Backend.XESS` — Intel XeSS (Windows Vulkan/D3D12)
  - `Backend.FSR3` — AMD FSR 3.1 (native library on Windows; compute shaders on macOS/Linux/fallback)
  - `Backend.FSR4` — AMD FSR 4 (supported AMD GPUs on Windows; AMD's library checks GPU support at startup in `unavailable_reason()`, and `probe_backend()` can verify context creation)
  - `Backend.DLSS` — NVIDIA DLSS (RTX GPUs on Windows + user-supplied `nvngx_dlss.dll`; GPU support requires `probe_backend()` or context creation)
  - `Backend.METALFX` — Apple MetalFX Temporal enhanced with transparency mask + sharpening (macOS/Apple Silicon)
- `MLUpscaler.DLSSPreset`: NGX render preset constants (`DEFAULT = 0`, `E = 5`, `F = 6`, `J = 10`, `K = 11`, `L = 12`, `M = 13`); any positive integer is passed through unchanged for newer DLSS DLLs. Helper: `MLUpscaler.dlss_preset_from_name(name: String) -> int`.

### Properties
- `backend: MLUpscaler.Backend` — active backend (defaults to `Backend.METALFX` where `metalfx_supported()` is `true`, otherwise `Backend.XESS`); may be changed at runtime (engine FSR 2 bridges the brief transition).
- `active: bool = true` — `false` yields back to Godot's built-in FSR 2.
- `transparency_mask: CompositorEffect` — built-in helper effect that identifies transparent geometry (particles, glass, rain, VFX) to prevent ghosting. Optional if you want to skip its GPU cost, but when included it **MUST be placed before the `MLUpscaler` instance in `Compositor.compositor_effects`.**
- `fsr_auto_exposure: bool = true` — auto-exposure for FSR 3.1 / FSR 4 (AMD-recommended default `true`).
- `dlss_preset: int = 0` — DLSS NGX preset hint (`DLSSPreset.DEFAULT = 0`).
- `cut_distance: float = 25.0`, `cut_angle: float = deg_to_rad(40.0)` — built-in camera discontinuity thresholds.

### Instance Methods
- `attach(viewport: Viewport) -> void` — registers the target viewport to upscale.
- `is_running(viewport: Viewport) -> bool` — `true` when the selected backend is actively drawing `viewport`. For non-MetalFX backends, returns `false` while initializing, during fallback, or on 2D scenes without a `Camera3D`. *(Note: for `Backend.METALFX`, this checks only whether MetalFX is enabled and fits the viewport's mode/scale, so it can remain `true` on 2D menus; check `viewport.get_camera_3d() != null` to detect whether a 3D scene is active.)*
- `current_name(viewport: Viewport) -> String` — human-readable active upscaler name & version (e.g. `"FSR 3.1.6"`, `"FSR 3.1.4"`, `"XeSS 2.0.2"`, `"DLSS ..."`, `"MetalFX Temporal"`, `"FSR 2"` during fallback, or `""` if viewport is not in FSR 2 mode).
- `reset_history() -> void` — flushes temporal history buffers on hard camera cuts, scene teleports, or sudden lighting jumps.
- `probe_backend(which: Backend, on_done: Callable = Callable()) -> void` — asynchronously tests whether `which` can create a context on the current GPU without disturbing the viewport. Calls `on_done.call(ok: bool, message: String)` on the main thread. If the GPU rejects `which` as unsupported, the addon permanently marks it unavailable for the rest of the process (removing it from `available_backends()`).

### Static Methods
- `MLUpscaler.unavailable_reason(which := Backend.XESS) -> String` — returns `""` if available, or an English explanation otherwise. *(Note: `FSR4` is already checked against the active GPU by AMD's library at startup; GPU-specific support for `DLSS` — and dev-forced `FSR4` — is finalized only after `probe_backend()` or context creation.)*
- `MLUpscaler.available_backends() -> Array[Backend]` — backends with empty `unavailable_reason()`.
- `MLUpscaler.metalfx_supported() -> bool`
- `MLUpscaler.version(which: Backend) -> String`
- `MLUpscaler.diagnostics() -> String` — detailed GPU, driver extension, and DLL version report for logs and debug overlays.

---

## 4. Core Integration Rules (MUST FOLLOW)

### 4.1 How the Viewport Must Be Configured
1. **Keep the viewport in `Viewport.SCALING_3D_MODE_FSR2`** whenever any `MLUpscaler` backend is active — **including at `scaling_3d_scale = 1.0`** (Native AA).
   - Why: Godot supplies camera jitter, resolved depth, and motion vectors only in FSR 2 mode, and built-in FSR 2 automatically fills any 1–3 frame initialization gap so the screen never goes black.
2. **Upscale ONLY the main 3D viewport (`get_tree().root`)**.
   - Never apply temporal upscaling to tiny auxiliary `SubViewport`s (inventory icons, reflections, shadow maps, minimaps).
3. **Use discrete vendor-standard scale tiers** (not a continuous slider):
   - `1.0` (Native / Native AA)
   - `0.77` (Ultra Quality — 1.3×)
   - `0.67` (Quality — 1.5×)
   - `0.59` (Balanced — 1.7×)
   - `0.50` (Performance — 2.0×)
   - `0.335` (Ultra Performance — ~3.0×; temporal upscalers only — **use `0.335`, NOT `0.33`**, because MetalFX, FSR 3.1 compute shaders, and DLSS all enforce a 3.0× maximum ratio and fall back to FSR 2 below 1/3).
   - Changing `scaling_3d_scale` rebuilds all 3D render buffers in Godot; discrete tiers prevent slider-drag hitches and match vendor quality presets.
4. **Diff before writing viewport properties**:
   - Every assignment to `scaling_3d_mode`, `scaling_3d_scale`, `fsr_sharpness`, `msaa_3d`, or `screen_space_aa` can trigger a full 3D buffer rebuild. Always compare against the current value before writing.
5. **Sharpness direction (`fsr_sharpness`)**:
   - Godot's `fsr_sharpness` is **inverted**: `0.0` = maximum sharpening, `2.0` = no sharpening.
   - Godot's default (`0.2`) often introduces shimmering/halos on foliage and detailed textures; **`1.0`** is a clean default for FSR 1 / FSR 2 / FSR 3.1 / FSR 4 / MetalFX Temporal. (XeSS and DLSS ignore `fsr_sharpness`.)

### 4.2 Compositor Attachment & Multi-Camera Following
1. **Mandatory effect order** (when using the transparency mask):
   ```gdscript
   var compositor := Compositor.new()
   compositor.compositor_effects = [upscaler.transparency_mask, upscaler]
   ```
   `transparency_mask` **must** precede `upscaler`.
2. **Attach to the active `Camera3D` via `RenderingServer.frame_pre_draw`** (recommended over `WorldEnvironment`):
   - **Why not `WorldEnvironment`?** If the game swaps `World3D` or shares a `World3D` with reflection/shadow/sky-cover `SubViewport`s, putting the compositor on `WorldEnvironment` either loses the upscaler on world swap or forces auxiliary viewports to compute motion vectors unnecessarily.
   - **Why not manual per-camera wiring?** Real games switch between multiple cameras (gameplay, FPS/TPS, cutscenes, UI inspection); new cameras are easily forgotten.
   - **Pattern**: Connect `RenderingServer.frame_pre_draw` on a persistent node (`process_mode = PROCESS_MODE_ALWAYS`). Each frame before draw, query `viewport.get_camera_3d()`:
     - If the active camera changed, clear `compositor` on the previous camera (only if `last_cam.compositor == _compositor`, so you never clobber custom compositors) and assign `_compositor` to the new camera.
     - Note: if a camera already uses custom `CompositorEffect`s, preserve them rather than blindly overwriting `camera.compositor`.
3. **Hard-cut detection (`reset_history()` / `cut_distance` / `cut_angle`)**:
   - `MLUpscaler` has built-in `cut_distance` (`25.0`) and `cut_angle` (`40°`) thresholds which you can tune directly.
   - For stricter thresholds or camera swaps, compare `camera.get_global_transform_interpolated()` and `camera.fov` against the previous frame:
     - Same camera moving `> 5.0m`, rotating `> 40°`, or FOV ratio `> 1.5` in one frame → call `reset_history()`.
     - Different camera (`swapped = true`) with displacement `> 0.5m`, rotation `> 10°`, or FOV ratio `> 1.1` → call `reset_history()`.
     - Smooth camera handoffs starting from the same pose (e.g. interpolated view transitions) → do **not** reset history.

### 4.3 Anti-Aliasing Coordination (CRITICAL)
1. Temporal upscalers provide temporal anti-aliasing natively. Whenever a temporal upscaler is active:
   - Set `viewport.msaa_3d = Viewport.MSAA_DISABLED`.
   - Set `viewport.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED` (at most FXAA; **never SMAA** — in Godot 4.7, SMAA combined with temporal upscaling causes noticeable blur).
2. **Strict switch ordering**:
   - Entering temporal upscaling: **disable MSAA first**, then enable `SCALING_3D_MODE_FSR2` + `MLUpscaler`.
   - Leaving temporal upscaling: **detach/disable `MLUpscaler` and switch viewport mode first**, then re-enable MSAA.
   - Enabling MSAA and MetalFX Temporal simultaneously causes engine errors.
3. **Do NOT use Godot's built-in `Viewport.SCALING_3D_MODE_METALFX_TEMPORAL` directly**:
   - Built-in MetalFX Temporal lacks transparency masks and sharpening, and has a jitter bug in Godot 4.7 (fixed in 4.8 via `godot#125680`, corrected on 4.7 by `libml_upscaler.dylib`). Always route MetalFX Temporal through `MLUpscaler.Backend.METALFX`.

### 4.4 Memory Cleanup & Headless / CI Safety
1. **Release when unused**:
   - Temporal history buffers consume **100+ MB of VRAM**. When switching to Native/Bilinear/Spatial upscaling, disconnect `frame_pre_draw`, remove `_compositor` from the active camera, and set `_compositor = null` and `_upscaler = null` so `MLUpscaler` frees its GPU resources immediately.
2. **Headless & missing-submodule resilience**:
   - Check `RenderingServer.get_rendering_device() != null` before loading or instantiating `MLUpscaler`.
   - If the project runs headless CI without initializing the `addons/ml_upscaler` submodule, load `res://addons/ml_upscaler/ml_upscaler.gd` dynamically via `load()` (avoiding a hard compile-time `MLUpscaler` type reference in core autoloads) so tests still compile and pass when the submodule is absent.

### 4.5 Settings UI, Async Hardware Probing & Graceful Fallback
If integrating into a player-facing Graphics Settings menu:
1. **Lazy async probing for `DLSS` (and optional verification for `FSR4`)**:
   - Do not probe all backends unconditionally on startup (loading vendor DLLs adds startup overhead).
   - Call `probe_backend()` when the player opens the graphics menu, or at startup *only* if the player's saved config specifically requests `DLSS` (or `FSR4`).
   - Keep `FSR4` and `DLSS` at the end of the option list so hiding/adding them after probing completes does not shift already-visible buttons.
2. **Silent fallback without corrupting saves**:
   - If a saved preference cannot run on the current machine (e.g. cloud save synced from an RTX PC to a Mac or non-RTX GPU), fall back at runtime along a sensible chain:
     - `DLSS → XeSS → FSR 3.1 → FSR 2 → FSR 1 / Bilinear`
     - `FSR 4 / XeSS / MetalFX Temporal → FSR 3.1 → FSR 2 → FSR 1 / Bilinear`
   - Do **not** overwrite the saved preference file on automatic fallback; if async probing later confirms the saved backend works (and the user hasn't manually changed it), switch back seamlessly.
3. **Live status & first-switch hint**:
   - Display `current_name(viewport)` in the settings UI or debug HUD so players know what is actually running (e.g. `"Now running: FSR 3.1.6"` vs `"Now running: FSR 2 (in place of XeSS)"`). Note that built-in FSR 2 returns the exact string `"FSR 2"`.
   - On 2D menus where `viewport.get_camera_3d() == null`, do not treat `is_running() == false` as a fallback (and do not rely on `is_running()` alone to detect a 3D scene, since `Backend.METALFX` may still report `true`).
   - The first time a player switches to a temporal mode in a 3D scene, Godot compiles motion-vector shader variants (which can pause for several seconds). Show a brief `"First switch, please wait"` label and await 2 `RenderingServer.frame_post_draw` frames before applying the mode so the message renders first.
4. **Dynamic Resolution Scaling (DRS) note**:
   - If the project implements DRS, **disable DRS for `Backend.METALFX`, `Backend.DLSS`, and shader-based `FSR 3.1`**:
     - `METALFX`: Apple recreates the MetalFX scaler on every resolution step, causing visible multi-frame stalls.
     - `DLSS`: the addon binds exact render dimensions per NGX feature and recreates it on a worker thread whenever render size changes, briefly falling back to FSR 2.
     - Shader-based `FSR 3.1` (macOS/Linux/fallback): recreates its texture set on every size change.
   - Preserve the user's DRS setting and explain why DRS is paused for these backends.

---

## 5. Export, Packaging & License Compliance

If the project has Windows/macOS/Linux export scripts or CI release workflows, update them with these checks:
1. **Windows DLL verification**:
   - `ml_upscaler.gdextension` declares `ml_upscaler.dll` under `[libraries]` plus 5 DLLs (`libxess.dll`, `amd_fidelityfx_loader_vk.dll`, `amd_fidelityfx_upscaler_vk.dll`, `amd_fidelityfx_loader_dx12.dll`, `amd_fidelityfx_upscaler_dx12.dll`) and `ml_upscaler_layer.json` under `[dependencies]`, which Godot copies next to the exported `.exe`.
   - Ensure the export pipeline pulls real LFS binaries before exporting and asserts all 6 `.dll` files are `> 10 KB` (not LFS pointers).
2. **Ship third-party licenses**:
   - Copy `addons/ml_upscaler/licenses/*` into the exported distribution (e.g. `licenses/ml_upscaler/`), plus the addon's own MIT license if it is not already inside `addons/ml_upscaler/licenses/` (`ml-upscaler-addon-*.zip` puts it at `addons/ml_upscaler/licenses/ml_upscaler_LICENSE.txt`; the `addon` branch submodule puts it at `addons/ml_upscaler/LICENSE`; `master` has it at repo root `LICENSE`).
   - `libxess.dll` is under the Intel Simplified Software License (must be distributed unmodified with its license files); `godot-ml-upscaler` and AMD FidelityFX SDK are MIT.
3. **NVIDIA DLSS**:
   - Never bundle `nvngx_dlss.dll` in the repository or release archive unless the project owner has explicitly handled NVIDIA's redistribution terms.
4. **macOS & Linux export notes**:
   - Exporting for macOS on Apple Silicon requires enabling `rendering/textures/vram_compression/import_etc2_astc` in `project.godot`.
   - On Godot 4.7, Linux startup and export print a harmless `"No GDExtension library found"` message (not present in 4.8).

---

## 6. Execution & Verification Checklist

Follow this exact sequence when completing the task:
1. **Inspect** `project.godot`, camera management, existing graphics settings/UI, AA code, and tests.
2. **Install** `addons/ml_upscaler` using either Option A (Release `ml-upscaler-addon-<version>.zip`, or clone `master` with LFS and copy `addons/ml_upscaler/` + `LICENSE`) or Option B (`git submodule add -b addon ... addons/ml_upscaler`), verify real Windows DLLs if on Windows, and run `godot --path . --headless --import`.
3. **Implement** the integration following Section 4:
   - Keep pure logic (available backends, scale tiers, fallback chain, cut detection) decoupled and unit-testable where possible.
   - Handle multi-camera following, `transparency_mask` ordering, MSAA/SMAA coordination, VRAM release on disable, and headless safety.
   - Wire into existing graphics settings & UI (or add a clean Autoload controller if none exists).
4. **Verify**:
   - Run headless compile check: `godot --path . --headless --quit` (zero script/parse errors).
   - Run the project's existing unit tests and smoke tests (and add unit tests for fallback/cut logic if the project has a test suite).
   - Confirm no `nvngx_dlss.dll` is tracked by git.
5. **Report back concisely**:
   - List all added/modified files.
   - State which backends are statically available on this machine and how to test switching modes in-game (and how to print `MLUpscaler.diagnostics()`).
   - Note any follow-up items (e.g., dropping `nvngx_dlss.dll` into `addons/ml_upscaler/bin/` for DLSS testing, or updating CI release scripts).
