# Godot ML Upscaler

English | [简体中文](docs/README.zh-CN.md) | [日本語](docs/README.ja.md)

XeSS, FSR 3.1, FSR 4 and DLSS upscaling as a Godot addon: all four on Windows, FSR 3.1 on Linux, FSR 3.1 and Godot's MetalFX Temporal on macOS. Where none of them can run, Godot's built-in FSR 2 draws instead.

![Godot's FSR 2, FSR 3.1, FSR 4, XeSS and a supersampled reference, 720p to 1080p, in motion](demo/comparison.png)

## Requirements

Godot 4.7 or later, Forward+. The same project and script work on every platform:

| | Draws |
|---|---|
| Windows x86_64, Vulkan or Direct3D 12 | The chosen backend, else FSR 3.1 |
| Linux and others | FSR 3.1, whatever you choose. Intel, AMD and NVIDIA offer no desktop XeSS, FSR 4 or DLSS library here. |
| macOS | MetalFX Temporal or FSR 3.1, as chosen. FSR 3.1 also where Godot does not support MetalFX Temporal on that Mac or at that render scale. |

On Windows, FSR 3.1 comes from AMD's library. Everywhere else, and where the library cannot run, it is AMD's shader source run by Godot, with the same picture quality in the demo scenes and about the same speed. It needs a device with 32-bit atomic operations on images; without them FSR 2 draws.

On Windows:

- XeSS on Vulkan: a graphics driver with `VK_EXT_mutable_descriptor_type`
- FSR 4: a graphics card AMD supports for it
- DLSS: an NVIDIA RTX graphics card and `nvngx_dlss.dll` (not bundled; download it from [TechPowerUp](https://www.techpowerup.com/download/nvidia-dlss-dll/) or the NVIDIA DLSS SDK and place it in `addons/ml_upscaler/bin/`)

VR, orthogonal and off-centre cameras are not supported and get FSR 2.

## Demo

Clone with submodules (`git clone --recurse-submodules`), open the project once in Godot 4.7+, and run it.

![The storm demo scene](demo/storm.png)

![The street demo scene](demo/street.png)

The overlay lets you switch upscalers, render target and source resolution percentages, scenes (`Simple`, `Complex`, `Storm`), effects of the engine in the last two (bloom, depth of field, SSR, SSIL, auto exposure, volumetric fog), transparency mask, FSR auto-exposure, DLSS preset, sharpness, VSync, and fullscreen, while showing upscale GPU latency.

The overlay lists the upscalers that can run on your system, next to the engine's FSR 2, MetalFX Spatial (macOS), bilinear and native for comparison. Keys: `1` to `9` choose a mode by its number in the overlay, `H` toggle overlay, `Space` pause, `.` step one frame, `F11` fullscreen, `F3` performance graphs. Command-line options (`-- --scene=complex`, `-- --scene=storm`, etc.) are listed at the top of `demo/demo.gd`.

## Setup

Copy `addons/ml_upscaler` into your project and open it once in the editor. Then, in a script:

```gdscript
var upscaler := MLUpscaler.new()

func _ready() -> void:
	var viewport := get_viewport()
	viewport.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR2 # required, also for XeSS
	viewport.scaling_3d_scale = 0.667 # about 0.33 to 1.0

	upscaler.backend = MLUpscaler.Backend.FSR3 # or XESS, FSR4, DLSS, METALFX; leave it out for the system's default
	upscaler.attach(viewport)

	var compositor := Compositor.new()
	compositor.compositor_effects = [upscaler.transparency_mask, upscaler] # in this order
	$Camera3D.compositor = compositor
```

At the start and after a change of backend, resolution or scale, FSR 2 draws for a moment while the upscaler loads.

## Options

| | |
|---|---|
| `backend` | `XESS`, `FSR3`, `FSR4`, `DLSS` or `METALFX`. The default is `METALFX` where it is supported, else `XESS`. Can change at any time. Where the chosen one does not exist, FSR 3.1 draws. On macOS FSR 3.1 has to rebuild the render buffers in every frame, which costs extra GPU time. |
| `dlss_preset` | DLSS only, default `MLUpscaler.DLSSPreset.DEFAULT` (`0`). Accepts `DLSSPreset` constants (`DEFAULT`, `E`, `F`, `J`, `K`, `L`, `M`) or any positive NGX preset ID so newer `nvngx_dlss.dll` releases can use new presets without updating the addon; unsupported values fall back to `Default`. |
| `MLUpscaler.dlss_preset_from_name(name)` | Converts `"DEFAULT"`, `"A"`–`"Z"` (case-insensitive), or a numeric string to an NGX preset ID. |
| `active` | `false` switches to Godot's FSR 2. |
| `transparency_mask` | Reduces trails behind particles and glass. Leave it out of `compositor_effects` if you don't need it; it costs some GPU time. |
| `fsr_auto_exposure` | FSR 3.1 and 4 only, default `true`. `false` was slightly better in the demo scenes; very bright or dark scenes are untested. |
| `cut_distance`, `cut_angle` | A camera that moves or turns further than this in one frame counts as a cut. |
| `reset_history()` | Call it on a camera cut that those two miss. |
| `is_running(viewport)` | Whether the chosen backend is drawing right now. `false` when another one stands in for it. |
| `current_name(viewport)` | What draws right now, such as `"XeSS 2.0.2"`, `"FSR 3.1.4"`, `"MetalFX Temporal"` or `"FSR 2"`. |
| `MLUpscaler.unavailable_reason(backend)` | Why a backend cannot run, or `""`. For `FSR4` the answer is final only a few frames after `backend` is set to it. |
| `MLUpscaler.available_backends()` | Returns `Array[Backend]` of backends whose `unavailable_reason()` is `""`. |
| `MLUpscaler.metalfx_supported()` | Whether Godot's MetalFX Temporal upscaler is supported on this system and renderer. |
| `probe_backend(backend, callback)` | Probes context creation on a worker thread and calls `callback(ok: bool, message: String)` on the main thread. |
| `MLUpscaler.version(backend)` | Name and version. |
| `MLUpscaler.diagnostics()` | Text for a bug report. |

The viewport's `fsr_sharpness` works for FSR 3.1, FSR 4 and MetalFX: 0 is the sharpest, 2 turns it off. XeSS and DLSS have no sharpening.

Godot gives MetalFX no information about transparent things and does not sharpen its picture, so rain and other particles blur over several frames. With `backend = METALFX` the addon adds both. `fsr_auto_exposure` has no effect on MetalFX.

Godot 4.7 also tells MetalFX the wrong offset within the pixel for each frame ([godot#125680](https://github.com/godotengine/godot/pull/125680), fixed in 4.8), so that even a still picture gets softer. On macOS a small library of the addon corrects it: 33.8 instead of 29.9 dB PSNR in the storm scene standing still, 720p to 1080p. Set the environment variable `ML_UPSCALER_KEEP_JITTER=1` to see the difference.

![Trails behind glass with and without the transparency mask](demo/comparison_mask.png)

## Which one to use

- **XeSS** has the least noise and flicker, but is softer and takes about half again as long as FSR 3.1.
- **FSR 3.1** is sharper. After a sudden change of brightness, such as lightning, thin lines keep a faint outline for a moment.
- **FSR 4** has not been tested on a supported card yet. The first picture on this page and the numbers below come from forcing it to run on an unsupported one.

From the demo scenes, 720p to 1080p:

| | PSNR, street | PSNR, storm | Stray pixels |
|---|---|---|---|
| XeSS | 25.8 dB | 29.4 dB | 0.05 % |
| FSR 4 | 25.4 dB | 29.4 dB | 0.20 % |
| FSR 3.1 | 24.9 dB | 28.2 dB | 0.15 % |
| Godot's FSR 2 | 24.4 dB | 26.8 dB | 0.18 % |

PSNR compares with a supersampled reference; higher is better. On a slow GPU the upscaler can cost more time than the lower resolution saves, so measure on your target hardware.

## Known limits

- Fast-moving transparent objects look rougher than the rest, because they have no motion vectors.
- The addon uses Godot's MetalFX mode, which is otherwise only for Apple systems. A new Godot version may break it; 4.7.2 and 4.8 are tested.
- On Direct3D 12 the addon hooks the command list inside the game's own process. Overlays, capture tools and anti-cheat software do similar things and have not been tested with it. If the hook is lost, FSR 3.1 as shaders takes over.
- On Linux and macOS the addon has been tested much less than on Windows.
- Godot 4.7 prints "No GDExtension library found" at every start on Linux, and a warning when exporting for it. Both are harmless; 4.8 does not.
- Exporting for Windows: Godot puts the addon's DLLs beside the game's `.exe`, and they have to stay there. `nvngx_dlss.dll` is not among them. For DLSS, place it beside the `.exe` yourself; without it the game runs, and FSR 3.1 takes the place of DLSS.
- Exporting for macOS on Apple silicon needs the project setting `rendering/textures/vram_compression/import_etc2_astc`.

If the game does not start, turn the addon off with the command-line argument `--no-ml-upscaler` or the environment variable `ML_UPSCALER_OFF=1`.

To see on Windows what Linux gets, set the environment variable `ML_UPSCALER_NO_LIBRARY=1`.

## Building

The DLL is included. To rebuild it, run `addons\ml_upscaler\native\build.bat` with Visual Studio 2022 and the Vulkan SDK installed. The library for macOS is included too; `native/build_macos.sh` rebuilds it with Apple's command line tools.

## License

The addon is MIT, see [LICENSE](LICENSE). It is based on the technique of [godot-fsr-upscaler](https://github.com/W3ltraumaff3/godot-fsr-upscaler) (MIT).

`libxess.dll` is Intel's and may only be distributed unmodified. The four `amd_fidelityfx_*.dll` files and the shaders in `internal/fsr3.glsl` are AMD's, under MIT; the shaders were adapted for Godot in [godotengine/godot#111631](https://github.com/godotengine/godot/pull/111631). Ship `addons/ml_upscaler/licenses/` with your game.

`nvngx_dlss.dll` is NVIDIA's and is not included in this repository. Users must download it from the NVIDIA DLSS SDK and comply with NVIDIA's license terms when shipping it.

AI disclosure: parts of the code and documentation were written with the help of AI tools.
