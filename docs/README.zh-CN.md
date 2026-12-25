# Godot ML Upscaler

[English](../README.md) | 简体中文 | [日本語](README.ja.md)

把 XeSS、FSR 3.1、FSR 4 和 DLSS 超分带到 Godot 的插件：Windows 支持全部四种，Linux 上支持 FSR 3.1，macOS 上支持 FSR 3.1 和 Godot 自带的 MetalFX Temporal。当不可用时，回退到 Godot 内置的 FSR 2。

![运动画面，720p 放大到 1080p：Godot 的 FSR 2、FSR 3.1、FSR 4、XeSS 和超采样参考图](../demo/comparison.png)

## 要求

Godot 4.7 及以上版本，Forward+ 渲染器。同一套项目和脚本适用于所有平台：

|系统 | 超分 |
|---|---|
| Windows x86_64，Vulkan 或 Direct3D 12 | 所选后端，不可用时回退到 FSR 3.1 |
| Linux 及其他系统 | 始终使用 FSR 3.1。Intel、AMD 和 NVIDIA 没有为这些系统提供桌面版的 XeSS、FSR 4 或 DLSS 库。 |
| macOS | MetalFX Temporal 或 FSR 3.1，取决于所选后端。如果这台 Mac 或当前渲染比例不支持 MetalFX Temporal，则回退到 FSR 3.1。 |

Windows 上的 FSR 3.1 使用 AMD 官方库。在其他系统上，或者官方库无法运行时，改用 Godot 直接运行 AMD 的着色器源码，在演示场景中画质相同，速度相近。着色器版要求设备支持图像的 32 位原子操作，不支持时回退到 FSR 2。

Windows 上的额外要求：

- Vulkan 下的 XeSS：支持 `VK_EXT_mutable_descriptor_type` 的显卡驱动
- FSR 4：AMD 官方支持 FSR 4 的显卡
- DLSS：NVIDIA RTX 显卡和 `nvngx_dlss.dll`（不随插件提供，请从 [TechPowerUp](https://www.techpowerup.com/download/nvidia-dlss-dll/) 或 NVIDIA DLSS SDK 下载，放进 `addons/ml_upscaler/bin/`）

不支持 VR、正交相机和偏心投影相机，这些情况会回退到 FSR 2。

## 演示

克隆仓库时需要包含子模块（`git clone --recurse-submodules`），用 Godot 4.7 及以上版本打开一次项目，然后运行。

![Storm 演示场景](../demo/storm.png)

![街道演示场景](../demo/street.png)

面板上可以切换超分算法、渲染目标和源分辨率的百分比、场景（`Simple`、`Complex`、`Storm`）、后两个场景里的引擎特效（泛光、景深、SSR、SSIL、自动曝光、体积雾）、透明遮罩、FSR 自动曝光、DLSS 预设、锐度、垂直同步和全屏，并显示超分的 GPU 耗时。

面板会列出系统上能用的超分，以及用来对比的引擎自带模式：FSR 2、MetalFX Spatial（macOS）、双线性和原生分辨率。按键：`1` 到 `9` 按面板上的编号选择模式，`H` 显示或隐藏面板，`Space` 暂停，`.` 前进一帧，`F11` 全屏，`F3` 性能图表。命令行选项（`-- --scene=complex`、`-- --scene=storm` 等）列在 `demo/demo.gd` 的开头。

## 安装

把 `addons/ml_upscaler` 复制到项目里，用编辑器打开一次。然后在脚本中：

```gdscript
var upscaler := MLUpscaler.new()

func _ready() -> void:
	var viewport := get_viewport()
	viewport.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR2 # 必须设置，使用 XeSS 时也是如此
	viewport.scaling_3d_scale = 0.667 # 范围约为 0.33 到 1.0

	upscaler.backend = MLUpscaler.Backend.FSR3 # 或 XESS、FSR4、DLSS、METALFX；不设置则使用系统默认值
	upscaler.attach(viewport)

	var compositor := Compositor.new()
	compositor.compositor_effects = [upscaler.transparency_mask, upscaler] # 顺序不能变
	$Camera3D.compositor = compositor
```

启动时，以及切换后端、分辨率或缩放比例后，超分需要短暂加载，期间会先使用 FSR 2。

## 选项

| | |
|---|---|
| `backend` | `XESS`、`FSR3`、`FSR4`、`DLSS` 或 `METALFX`。支持 MetalFX 的系统默认为 `METALFX`，其他默认为 `XESS`。可以随时切换。所选后端不可用时回退到 FSR 3.1。在 macOS 上，FSR 3.1 每帧都要重建渲染缓冲，会有额外的 GPU 开销。 |
| `dlss_preset` | 仅用于 DLSS，默认 `MLUpscaler.DLSSPreset.DEFAULT`（`0`）。可以使用 `DLSSPreset` 常量（`DEFAULT`、`E`、`F`、`J`、`K`、`L`、`M`），也可以直接填写任意正整数的 NGX 预设编号，因此无需更新插件就能使用新版 `nvngx_dlss.dll` 带来的新预设；不支持的值会回退到 `Default`。 |
| `MLUpscaler.dlss_preset_from_name(name)` | 把 `"DEFAULT"`、`"A"`–`"Z"`（不区分大小写）或数字字符串转换成 NGX 预设编号。 |
| `active` | 设为 `false` 时切换到 Godot 的 FSR 2。 |
| `transparency_mask` | 减少粒子和玻璃后方的拖影。会占用少量 GPU 时间，不需要时可以不加入 `compositor_effects`。 |
| `fsr_auto_exposure` | 仅用于 FSR 3.1 和 FSR 4，默认 `true`。在演示场景中，设为 `false` 效果略好；极亮或极暗的场景尚未测试。 |
| `cut_distance`、`cut_angle` | 相机在一帧内的移动或转动超过该值时，视为镜头切换。 |
| `reset_history()` | 上面两项未能识别出镜头切换时，手动调用。 |
| `is_running(viewport)` | 所选后端当前是否正在运行。已回退到其他后端时为 `false`。 |
| `current_name(viewport)` | 当前实际使用的超分，例如 `"XeSS 2.0.2"`、`"FSR 3.1.4"`、`"MetalFX Temporal"` 或 `"FSR 2"`。 |
| `MLUpscaler.unavailable_reason(backend)` | 后端不可用的原因，可用时为 `""`。对于 `FSR4`，需要将 `backend` 设为它，再等几帧后才能得到最终结果。 |
| `MLUpscaler.available_backends()` | 返回所有可用的后端（即 `unavailable_reason()` 为 `""`），类型为 `Array[Backend]`。 |
| `MLUpscaler.metalfx_supported()` | 当前系统和渲染器是否支持 Godot 的 MetalFX Temporal。 |
| `probe_backend(backend, callback)` | 在工作线程上尝试创建上下文，完成后在主线程调用 `callback(ok: bool, message: String)`。 |
| `MLUpscaler.version(backend)` | 后端的名称和版本。 |
| `MLUpscaler.diagnostics()` | 诊断信息，用于反馈问题。 |

视口的 `fsr_sharpness` 对 FSR 3.1、FSR 4 和 MetalFX 有效：0 为最锐利，2 为关闭。XeSS 和 DLSS 不提供锐化。

Godot 没有向 MetalFX 提供透明物体的信息，也不会对输出做锐化，因此雨等粒子会在多帧之间糊在一起。使用 `backend = METALFX` 时，插件会补上这两点。`fsr_auto_exposure` 对 MetalFX 无效。

Godot 4.7 告诉 MetalFX 的每帧像素内偏移也是错的（[godot#125680](https://github.com/godotengine/godot/pull/125680)，4.8 已修复），连静止画面都会变糊。在 macOS 上，插件自带的一个小型原生库会纠正它：storm 场景静止时，720p 放大到 1080p 的 PSNR 从 29.9 dB 提高到 33.8 dB。设置环境变量 `ML_UPSCALER_KEEP_JITTER=1` 可以对比纠正前的画面。

![玻璃后方的拖影：使用与不使用透明遮罩的对比](../demo/comparison_mask.png)

## 如何选择

- **XeSS** 噪点和闪烁最少，但画面偏软，耗时约为 FSR 3.1 的 1.5 倍。
- **FSR 3.1** 更锐利。亮度突变（例如闪电）后，细线边缘会短暂残留淡淡的轮廓。
- **FSR 4** 尚未在官方支持的显卡上测试。本页第一张图和下方的数据，是在不受支持的显卡上强制运行得到的。

在演示场景中，720p 放大到 1080p：

| | PSNR，街道 | PSNR，风暴 | 杂散像素 |
|---|---|---|---|
| XeSS | 25.8 dB | 29.4 dB | 0.05 % |
| FSR 4 | 25.4 dB | 29.4 dB | 0.20 % |
| FSR 3.1 | 24.9 dB | 28.2 dB | 0.15 % |
| Godot 的 FSR 2 | 24.4 dB | 26.8 dB | 0.18 % |

PSNR 以超采样画面为参考，越高越好。在性能较低的 GPU 上，超分的耗时可能超过降低分辨率节省的时间，请以目标硬件上的实测为准。

## 已知限制

- 快速移动的透明物体没有运动矢量，画面会比其他部分粗糙。
- 插件利用了 Godot 原本仅供苹果系统使用的 MetalFX 模式，未来的 Godot 版本可能导致其失效。目前已测试 4.7.2 和 4.8。
- 在 Direct3D 12 下，插件会在游戏自身的进程内挂钩（hook）命令列表。游戏内覆盖层、截帧工具和反作弊软件也有类似行为，尚未测试与它们的兼容性。挂钩失效时会回退到着色器版 FSR 3.1。
- Linux 和 macOS 上的测试远少于 Windows。
- 在 Linux 上，Godot 4.7 每次启动都会输出 “No GDExtension library found”，导出到 Linux 时也会出现警告。两者均无影响，4.8 中不会出现。
- 导出到 Windows：Godot 会把插件的 DLL 放到游戏 `.exe` 所在的文件夹，请勿移动。其中不包括 `nvngx_dlss.dll`，如需使用 DLSS，请自行将它放到同一文件夹；缺少该文件时游戏仍可运行，DLSS 会回退到 FSR 3.1。
- 导出到搭载 Apple 芯片的 Mac：需要启用项目设置 `rendering/textures/vram_compression/import_etc2_astc`。

如果游戏无法启动，可以用命令行参数 `--no-ml-upscaler` 或环境变量 `ML_UPSCALER_OFF=1` 关闭插件。

如需在 Windows 上预览 Linux 下的效果，请设置环境变量 `ML_UPSCALER_NO_LIBRARY=1`。

## 编译

仓库中已包含编译好的 DLL。如需重新编译，请安装 Visual Studio 2022 和 Vulkan SDK，然后运行 `addons\ml_upscaler\native\build.bat`。macOS 的库也已包含，安装 Apple 命令行工具后可用 `native/build_macos.sh` 重新编译。

## 许可

插件使用 MIT 许可，见 [LICENSE](../LICENSE)。实现思路基于 [godot-fsr-upscaler](https://github.com/W3ltraumaff3/godot-fsr-upscaler)（MIT）。

`libxess.dll` 属于 Intel，只能原样分发，不得修改。四个 `amd_fidelityfx_*.dll` 文件和 `internal/fsr3.glsl` 中的着色器属于 AMD，使用 MIT 许可；着色器的 Godot 适配来自 [godotengine/godot#111631](https://github.com/godotengine/godot/pull/111631)。发布游戏时请附上 `addons/ml_upscaler/licenses/`。

`nvngx_dlss.dll` 属于 NVIDIA，不包含在本仓库中。请自行从 NVIDIA DLSS SDK 下载，随游戏分发时须遵守 NVIDIA 的许可条款。

AI 使用声明：部分代码和文档在 AI 工具的协助下完成。
