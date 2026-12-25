# Godot ML Upscaler

[English](../README.md) | [简体中文](README.zh-CN.md) | 日本語

XeSS、FSR 3.1、FSR 4、DLSS によるアップスケーリングを Godot で使えるようにするアドオン。Windows では 4 種類すべて、Linux では FSR 3.1、macOS では FSR 3.1 と Godot 標準の MetalFX Temporal を利用できる。どれも動作しない環境では、Godot 内蔵の FSR 2 が代わりに描画する。

![動きのある画面を 720p から 1080p に拡大した比較。Godot の FSR 2、FSR 3.1、FSR 4、XeSS、スーパーサンプリングの参照画像](../demo/comparison.png)

## 動作環境

Godot 4.7 以降、Forward+ レンダラー。プロジェクトもスクリプトも、全プラットフォーム共通で使える。

| 環境 | 使用するアップスケーラー |
|---|---|
| Windows x86_64、Vulkan または Direct3D 12 | 選択したバックエンド。使えない場合は FSR 3.1 |
| Linux など | 常に FSR 3.1。XeSS、FSR 4、DLSS のデスクトップ向けライブラリは、Intel、AMD、NVIDIA のいずれからも提供されていない。 |
| macOS | MetalFX Temporal と FSR 3.1 のうち、選択したほう。Mac の機種やレンダースケールの都合で MetalFX Temporal が使えない場合は FSR 3.1。 |

Windows の FSR 3.1 は AMD のライブラリ。それ以外の環境や、ライブラリが動かないときは、AMD が公開しているシェーダーを Godot 上で実行する。デモシーンで比べた限り画質は同じで、速度もほぼ変わらない。シェーダー版には画像の 32 ビットアトミック操作に対応したデバイスが必要で、非対応なら FSR 2 になる。

Windows で各アップスケーラーに必要なもの：

- Vulkan での XeSS：`VK_EXT_mutable_descriptor_type` に対応したグラフィックスドライバー
- FSR 4：AMD が FSR 4 対応としているグラフィックスカード
- DLSS：NVIDIA RTX グラフィックスカードと `nvngx_dlss.dll`（同梱なし。[TechPowerUp](https://www.techpowerup.com/download/nvidia-dlss-dll/) または NVIDIA DLSS SDK から入手し、`addons/ml_upscaler/bin/` に置く）

VR、平行投影、中心をずらした投影のカメラは非対応で、FSR 2 になる。

## デモ

サブモジュールごとクローンし（`git clone --recurse-submodules`）、Godot 4.7 以降で一度プロジェクトを開いてから実行する。

![Storm デモシーン](../demo/storm.png)

![街角のデモシーン](../demo/street.png)

画面上のパネルで、アップスケーラー、レンダーターゲットと元解像度の割合、シーン（`Simple`、`Complex`、`Storm`）、透明マスク、FSR の自動露出、DLSS のプリセット、シャープネス、垂直同期、フルスクリーンを切り替えられる。`Complex` と `Storm` ではエンジン側のエフェクト（ブルーム、被写界深度、SSR、SSIL、自動露出、ボリュメトリックフォグ）も選択可能。アップスケーリングの GPU 時間も表示される。

一覧に並ぶのは、実行中のシステムで動くアップスケーラーと、比較用のエンジン標準モード（FSR 2、macOS の MetalFX Spatial、バイリニア、ネイティブ）。キー操作は、`1`～`9` がモード選択（番号はパネルの表示順）、`H` がパネルの表示切り替え、`Space` が一時停止、`.` がコマ送り、`F11` がフルスクリーン、`F3` がパフォーマンスグラフ。コマンドラインオプション（`-- --scene=complex`、`-- --scene=storm` など）は `demo/demo.gd` の冒頭にまとめてある。

## 導入方法

`addons/ml_upscaler` をプロジェクトにコピーし、一度エディターで開く。あとはスクリプトに次のように書く。

```gdscript
var upscaler := MLUpscaler.new()

func _ready() -> void:
	var viewport := get_viewport()
	viewport.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR2 # 必須。XeSS でも同じ
	viewport.scaling_3d_scale = 0.667 # 0.33～1.0 程度

	upscaler.backend = MLUpscaler.Backend.FSR3 # または XESS、FSR4、DLSS、METALFX。省略時はシステムの既定値
	upscaler.attach(viewport)

	var compositor := Compositor.new()
	compositor.compositor_effects = [upscaler.transparency_mask, upscaler] # 順番は変えないこと
	$Camera3D.compositor = compositor
```

起動直後や、バックエンド、解像度、スケールを変えた直後は、アップスケーラーを読み込むまで一時的に FSR 2 で表示する。

## オプション

| | |
|---|---|
| `backend` | `XESS`、`FSR3`、`FSR4`、`DLSS`、`METALFX` のいずれか。既定値は MetalFX 対応システムなら `METALFX`、それ以外は `XESS`。実行中でも変更できる。選んだものが使えない環境では FSR 3.1 に切り替わる。macOS の FSR 3.1 は毎フレーム描画バッファーを作り直すため、GPU 時間が余分にかかる。 |
| `dlss_preset` | DLSS 専用。既定値は `MLUpscaler.DLSSPreset.DEFAULT`（`0`）。`DLSSPreset` の定数（`DEFAULT`、`E`、`F`、`J`、`K`、`L`、`M`）のほか、正の整数なら NGX プリセット ID を直接指定できる。新しい `nvngx_dlss.dll` でプリセットが増えても、アドオンの更新は不要。非対応の値は `Default` になる。 |
| `MLUpscaler.dlss_preset_from_name(name)` | `"DEFAULT"`、`"A"`～`"Z"`（大文字小文字は問わない）、または数字の文字列を NGX プリセット ID に変換。 |
| `active` | `false` で Godot の FSR 2 に切り替え。 |
| `transparency_mask` | パーティクルやガラス越しの残像を減らす。GPU 時間を少し使うので、不要なら `compositor_effects` から外す。 |
| `fsr_auto_exposure` | FSR 3.1 と FSR 4 専用。既定値は `true`。デモシーンでは `false` のほうがわずかに良好だった。極端に明るいシーンや暗いシーンは未検証。 |
| `cut_distance`、`cut_angle` | 1 フレームの移動量や回転量がこの値を超えたら、カメラのカットとみなす。 |
| `reset_history()` | 上の 2 つで検出できないカットのときに呼び出す。 |
| `is_running(viewport)` | 選択したバックエンドが今動いているかどうか。別のもので代用中なら `false`。 |
| `current_name(viewport)` | 実際に使っているアップスケーラーの名前。例：`"XeSS 2.0.2"`、`"FSR 3.1.4"`、`"MetalFX Temporal"`、`"FSR 2"`。 |
| `MLUpscaler.unavailable_reason(backend)` | バックエンドが使えない理由。使えるなら `""`。`FSR4` だけは、`backend` に設定して数フレーム経つまで確定しない。 |
| `MLUpscaler.available_backends()` | 使えるバックエンド（`unavailable_reason()` が `""` のもの）を `Array[Backend]` で返す。 |
| `MLUpscaler.metalfx_supported()` | 今のシステムとレンダラーで Godot の MetalFX Temporal が使えるかどうか。 |
| `probe_backend(backend, callback)` | ワーカースレッドでコンテキストの作成を試し、メインスレッドで `callback(ok: bool, message: String)` を呼び出す。 |
| `MLUpscaler.version(backend)` | バックエンドの名前とバージョン。 |
| `MLUpscaler.diagnostics()` | 不具合報告に添える診断情報。 |

ビューポートの `fsr_sharpness` は FSR 3.1、FSR 4、MetalFX で有効。0 が最もシャープで、2 でオフ。XeSS と DLSS にシャープ化の機能はない。

Godot は MetalFX に透明オブジェクトの情報を渡さず、シャープ化もしない。そのため雨などのパーティクルが数フレーム分にじむ。`backend = METALFX` なら、アドオンが両方を補う。`fsr_auto_exposure` は MetalFX では無効。

Godot 4.7 は、フレームごとのピクセル内オフセットも誤った値で MetalFX に渡すため（[godot#125680](https://github.com/godotengine/godot/pull/125680)、4.8 で修正済み）、静止画でもぼやける。macOS ではアドオン付属の小さなネイティブライブラリーがこれを正す。storm シーンの静止画（720p から 1080p）で、PSNR は 29.9 dB から 33.8 dB に上がる。環境変数 `ML_UPSCALER_KEEP_JITTER=1` を設定すると、修正前の画と比べられる。

![ガラス越しの残像を、透明マスクの有無で比較](../demo/comparison_mask.png)

## どれを選ぶか

- **XeSS** はノイズとちらつきが最少。ただし画はやや甘く、処理時間は FSR 3.1 の約 1.5 倍。
- **FSR 3.1** のほうがシャープ。稲妻などで明るさが急に変わると、細い線のまわりに薄い輪郭が一瞬残る。
- **FSR 4** は対応グラフィックスカードでは未検証。冒頭の画像と下の数値は、非対応のカードで強制的に動かして得たもの。

デモシーンでの測定結果（720p → 1080p）：

| | PSNR、街角 | PSNR、嵐 | 不正なピクセル |
|---|---|---|---|
| XeSS | 25.8 dB | 29.4 dB | 0.05 % |
| FSR 4 | 25.4 dB | 29.4 dB | 0.20 % |
| FSR 3.1 | 24.9 dB | 28.2 dB | 0.15 % |
| Godot の FSR 2 | 24.4 dB | 26.8 dB | 0.18 % |

PSNR はスーパーサンプリングの参照画像との比較で、高いほど良い。遅い GPU では、解像度を下げて浮いた時間よりアップスケーリングの時間のほうが長くなることもある。ターゲットのハードウェアで実測すること。

## 既知の制限

- 高速で動く透明オブジェクトは、モーションベクターがない分、ほかより粗く見える。
- 本来は Apple 専用の、Godot の MetalFX モードを利用している。Godot の更新で動かなくなる可能性がある。動作確認済みは 4.7.2 と 4.8。
- Direct3D 12 では、ゲームのプロセス内でコマンドリストをフックする。オーバーレイ、キャプチャーツール、アンチチートも似た仕組みを使うが、併用は未検証。フックが外れたら、シェーダー版の FSR 3.1 に切り替わる。
- Linux と macOS は、Windows ほどテストできていない。
- Linux の Godot 4.7 は、起動のたびに「No GDExtension library found」と出力する。Linux 向けにエクスポートするときも警告が出るが、どちらも無害。4.8 では出ない。
- Windows 向けのエクスポート：アドオンの DLL は Godot がゲームの `.exe` と同じフォルダーに置く。そこから動かさないこと。`nvngx_dlss.dll` は対象外なので、DLSS を使うなら自分で同じフォルダーに入れる。なくてもゲームは動き、DLSS は FSR 3.1 に切り替わる。
- Apple シリコンの Mac 向けのエクスポート：プロジェクト設定 `rendering/textures/vram_compression/import_etc2_astc` を有効にする。

ゲームが起動しないときは、コマンドライン引数 `--no-ml-upscaler` か環境変数 `ML_UPSCALER_OFF=1` でアドオンを無効にできる。

Linux での見え方を Windows で確かめるには、環境変数 `ML_UPSCALER_NO_LIBRARY=1` を設定する。

## ビルド

ビルド済みの DLL を同梱している。自分でビルドする場合は、Visual Studio 2022 と Vulkan SDK を入れて `addons\ml_upscaler\native\build.bat` を実行する。macOS 用のライブラリーも同梱しており、Apple のコマンドラインツールがあれば `native/build_macos.sh` でビルドし直せる。

## ライセンス

アドオン本体は MIT ライセンス（[LICENSE](../LICENSE)）。[godot-fsr-upscaler](https://github.com/W3ltraumaff3/godot-fsr-upscaler)（MIT）の手法をもとにしている。

`libxess.dll` は Intel のもので、配布できるのは無改変の場合だけ。4 つの `amd_fidelityfx_*.dll` と `internal/fsr3.glsl` のシェーダーは AMD のもので、MIT ライセンス。シェーダーの Godot への移植は [godotengine/godot#111631](https://github.com/godotengine/godot/pull/111631) による。ゲームを配布するときは `addons/ml_upscaler/licenses/` を同梱すること。

`nvngx_dlss.dll` は NVIDIA のもので、このリポジトリには入っていない。NVIDIA DLSS SDK から各自ダウンロードし、ゲームに同梱するときは NVIDIA のライセンス条項に従うこと。

AI の利用について：コードとドキュメントの一部は AI ツールの助けを借りて書いた。
