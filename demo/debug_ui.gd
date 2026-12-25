# SPDX-License-Identifier: MIT
extends CanvasLayer
## Plain debug overlay for the upscaler demo. Emits signals up; receives state snapshots down.

signal mode_selected(mode: String)
signal driver_selected(driver: String)
signal output_scale_changed(output_scale: float)
signal scale_changed(scale_value: float)
signal scene_selected(scene_name: String)
signal glass_toggled(enabled: bool)
signal effect_toggled(effect: String, enabled: bool)
signal pause_toggled(paused: bool)
signal step_requested(frames: int)
signal reset_frame_requested
signal mask_toggled(enabled: bool)
signal auto_exposure_toggled(enabled: bool)
signal dlss_preset_changed(preset: int)
signal sharpness_changed(value: float)
signal vsync_toggled(enabled: bool)
signal fullscreen_toggled(enabled: bool)
signal reset_history_requested
signal diagnostics_requested

## Every mode there is, in the order of the panel. It shows those of them that apply_state() is given, and numbers them.
const MODES: Array[Array] = [
	["xess", "XeSS"],
	["fsr3", "FSR 3.1"],
	["fsr4", "FSR 4.1"],
	["fsr4_lite", "FSR 4.1 Lite"],
	["dlss", "DLSS"],
	["metalfx_temporal", "MetalFX Temp."],
	["metalfx_spatial", "MetalFX Spatial"],
	["fsr2", "FSR 2"],
	["bilinear", "Bilinear"],
	["native", "Native"],
	["reference", "Reference"],
]
const SCENES: Array[Array] = [
	["", "Simple"],
	["complex", "Complex"],
	["storm", "Storm"],
]
## The engine's effects that a scene may have.
const EFFECTS: Array[Array] = [
	["glow", "Bloom", "Glow"],
	["dof", "DoF", "Depth of field"],
	["ssr", "SSR", "Screen-space reflections"],
	["ssil", "SSIL", "Screen-space indirect lighting"],
	["exposure", "Auto Exposure", "The camera gets used to the brightness of the scene. This is not FSR's own exposure below."],
	["fog", "Vol. Fog", "Volumetric fog"],
]
const OUTPUT_PRESETS: Array[float] = [0.5, 0.667, 0.75, 1.0]
const SCALE_PRESETS: Array[float] = [0.5, 0.58, 0.667, 0.77, 1.0]
const MODE_TOOLTIPS: Dictionary[String, String] = {
	"fsr4": "FSR 4.1 (forced INT8). Relaunches demo when switching FSR 4 model.",
	"fsr4_lite": "FSR 4.1 Lite (forced Lite INT8). Relaunches demo when switching FSR 4 model.",
	"metalfx_spatial": "Godot's own MetalFX Spatial, without the addon. It does no antialiasing.",
	"reference": "Reference (2x + 8x MSAA)",
}
const DLSS_PRESETS: Array[Array] = [
	[0, "Default"],
	[5, "E (CNN)"],
	[6, "F (CNN)"],
	[10, "J (Transformer)"],
	[11, "K (Transformer)"],
	[12, "L (Ultra Perf)"],
	[13, "M (Perf)"],
]

var _header_label: Label
var _toggle_button: Button
var _header_box: HBoxContainer
var _scroll: ScrollContainer
var _body: VBoxContainer
var _status_label: Label
var _reason_label: Label
var _mode_title: Label
var _mode_grid: GridContainer
var _mode_group := ButtonGroup.new()
var _mode_buttons: Dictionary[String, Button] = {}
var _listed_modes: Array = []
var _driver_buttons: Dictionary[String, Button] = {}
var _scene_buttons: Dictionary[String, Button] = {}
var _output_value_label: Label
var _output_slider: HSlider
var _scale_value_label: Label
var _scale_slider: HSlider
var _scale_buttons: Array[Button] = []
var _glass_check: CheckBox
var _effect_box: VBoxContainer
var _effect_buttons: Dictionary[String, Button] = {}
var _pause_button: Button
var _frame_label: Label
var _mask_check: CheckBox
var _exposure_check: CheckBox
var _dlss_row: HBoxContainer
var _dlss_preset_option: OptionButton
var _dlss_preset_spin: SpinBox
var _vsync_check: CheckBox
var _fullscreen_check: CheckBox
var _sharpness_value_label: Label
var _sharpness_slider: HSlider
var _diag_fold: FoldableContainer
var _diag_text: TextEdit
var _current_scene := ""
var _storm_dialog: ConfirmationDialog


func _ready() -> void:
	layer = 10
	_build()
	get_viewport().size_changed.connect(_fit_scroll_height)
	_fit_scroll_height.call_deferred()


func toggle_panel() -> void:
	_scroll.visible = not _scroll.visible
	_toggle_button.text = "Hide [H]" if _scroll.visible else "Debug [H]"
	_fit_scroll_height.call_deferred()


func _fit_scroll_height() -> void:
	if not _scroll or not _scroll.visible:
		if _scroll:
			_scroll.custom_minimum_size.y = 0
		return
	var vh := get_viewport().get_visible_rect().size.y
	var max_h := maxf(vh - 40.0 - _header_box.size.y - 6.0, 80.0)
	var content_h := _body.get_combined_minimum_size().y
	_scroll.custom_minimum_size.y = minf(content_h, max_h)


func apply_state(state: Dictionary) -> void:
	var mode: String = state.get("mode", "xess")
	var scene: String = state.get("scene", "")
	_current_scene = scene
	var output_scale: float = state.get("output_scale", 1.0)
	var target_size: Vector2i = state.get("target_size", Vector2i.ZERO)
	var source_size: Vector2i = state.get("source_size", Vector2i.ZERO)
	var scale_val: float = state.get("scale", 0.667)
	var is_paused: bool = state.get("paused", false)
	var sharpness: float = state.get("sharpness", 0.2)

	var listed: Array = state.get("modes", [])
	if listed != _listed_modes:
		_list_modes(listed)
	for key: String in _mode_buttons:
		_mode_buttons[key].set_pressed_no_signal(key == mode)
	var notice: String = state.get("notice", "")
	_reason_label.text = notice
	_reason_label.visible = notice != ""
	var driver: String = state.get("driver", "vulkan")
	for key: String in _driver_buttons:
		_driver_buttons[key].set_pressed_no_signal(key == driver)
	for key: String in _scene_buttons:
		_scene_buttons[key].set_pressed_no_signal(key == scene)

	_output_slider.set_value_no_signal(output_scale)
	_output_value_label.text = "%d%% (%dx%d)" % [roundi(output_scale * 100.0), target_size.x, target_size.y]

	var scale_locked := mode in ["native", "reference"]
	_scale_slider.editable = not scale_locked
	_scale_slider.set_value_no_signal(1.0 if mode == "native" else scale_val)
	for button: Button in _scale_buttons:
		button.disabled = scale_locked
	var pct := 200 if mode == "reference" else (100 if mode == "native" else roundi(scale_val * 100.0))
	_scale_value_label.text = "%d%% (%dx%d)" % [pct, source_size.x, source_size.y]

	_glass_check.set_pressed_no_signal(state.get("glass", true))
	var effects: Array = state.get("effects", [])
	var scene_effects: Array = state.get("scene_effects", [])
	_effect_box.visible = not scene_effects.is_empty()
	for key: String in _effect_buttons:
		_effect_buttons[key].visible = key in scene_effects
		_effect_buttons[key].set_pressed_no_signal(key in effects)
	_pause_button.set_pressed_no_signal(is_paused)
	_pause_button.text = "Resume [Space]" if is_paused else "Pause [Space]"
	_mask_check.set_pressed_no_signal(state.get("mask", true))
	_exposure_check.set_pressed_no_signal(state.get("auto_exposure", true))
	var dlss_preset: int = state.get("dlss_preset", 0)
	var is_dlss := mode == "dlss"
	_dlss_preset_option.disabled = not is_dlss
	_dlss_preset_spin.editable = is_dlss
	_dlss_preset_spin.set_value_no_signal(dlss_preset)
	var preset_idx := _dlss_preset_option.get_item_index(dlss_preset)
	if preset_idx >= 0:
		_dlss_preset_option.select(preset_idx)
	else:
		_dlss_preset_option.select(-1)
		_dlss_preset_option.text = "Custom (%d)" % dlss_preset
	_vsync_check.set_pressed_no_signal(state.get("vsync", true))
	_fullscreen_check.set_pressed_no_signal(state.get("fullscreen", false))
	_sharpness_slider.set_value_no_signal(sharpness)
	_sharpness_value_label.text = "%.2f" % sharpness


func update_stats(requested: String, active_name: String, source_size: Vector2i, target_size: Vector2i,
		win_size: Vector2i, output_scale: float, source_scale: float, _fps: int, upscale_ms: float,
		sim_frame: int) -> void:
	var shown := active_name if active_name != "" else requested
	if upscale_ms >= 0.0:
		_header_label.text = "%s  |  %dx%d -> %dx%d  |  %.2f ms" % [shown, source_size.x, source_size.y, target_size.x, target_size.y, upscale_ms]
	else:
		_header_label.text = "%s  |  %dx%d -> %dx%d" % [shown, source_size.x, source_size.y, target_size.x, target_size.y]
	if not _scroll.visible:
		return
	var latency_text := ("%.2f ms" % upscale_ms) if upscale_ms >= 0.0 else "--"
	var lines := "Requested: %s   Active: %s\nSource Resolution: %dx%d (%d%%)\nRender Target: %dx%d" % [
		requested, shown, source_size.x, source_size.y, roundi(source_scale * 100.0), target_size.x, target_size.y
	]
	if target_size != win_size:
		lines += " (%d%% of %dx%d)" % [roundi(output_scale * 100.0), win_size.x, win_size.y]
	lines += "\nUpscale Latency: %s" % latency_text
	_status_label.text = lines
	_output_value_label.text = "%d%% (%dx%d)" % [roundi(output_scale * 100.0), target_size.x, target_size.y]
	_scale_value_label.text = "%d%% (%dx%d)" % [roundi(source_scale * 100.0), source_size.x, source_size.y]
	_frame_label.text = "t=%d" % sim_frame


func set_diagnostics_text(text: String) -> void:
	_diag_text.text = text


func _build() -> void:
	var margin := MarginContainer.new()
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	margin.theme = _build_theme()
	add_child(margin)

	var panel := PanelContainer.new()
	panel.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	panel.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	panel.custom_minimum_size = Vector2(320, 0)
	panel.custom_maximum_size = Vector2(360, -1)
	margin.add_child(panel)

	var root := VBoxContainer.new()
	panel.add_child(root)

	# Header bar (always visible).
	_header_box = HBoxContainer.new()
	root.add_child(_header_box)

	_header_label = Label.new()
	_header_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_header_label.focus_mode = Control.FOCUS_NONE
	_header_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS # a long name must not widen the panel
	_header_label.add_theme_font_size_override(&"font_size", 13)
	_header_box.add_child(_header_label)

	_toggle_button = _make_button("Hide [H]", toggle_panel)
	_header_box.add_child(_toggle_button)

	# Collapsible, scrollable panel body.
	_scroll = ScrollContainer.new()
	_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_scroll.focus_mode = Control.FOCUS_NONE
	root.add_child(_scroll)

	_body = VBoxContainer.new()
	_body.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_body.minimum_size_changed.connect(_fit_scroll_height) # the list of modes and the notice come and go
	_scroll.add_child(_body)

	_status_label = Label.new()
	_status_label.focus_mode = Control.FOCUS_NONE
	_status_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_status_label.add_theme_color_override(&"font_color", Color(0.84, 0.86, 0.9))
	_body.add_child(_status_label)

	_reason_label = Label.new()
	_reason_label.focus_mode = Control.FOCUS_NONE
	_reason_label.add_theme_color_override(&"font_color", Color(1.0, 0.78, 0.42))
	_reason_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_reason_label.visible = false
	_body.add_child(_reason_label)

	_body.add_child(HSeparator.new())
	_build_mode_section()
	_build_output_resolution_section()
	_build_scale_section()
	_body.add_child(HSeparator.new())
	_build_scene_section()
	_body.add_child(HSeparator.new())
	_build_options_section()
	_build_diagnostics_section()

	_storm_dialog = ConfirmationDialog.new()
	_storm_dialog.title = "Motion Warning"
	_storm_dialog.dialog_text = "The Storm scene has continuous ship and camera motion.\nOpen Storm scene?"
	_storm_dialog.ok_button_text = "Open Storm"
	_storm_dialog.cancel_button_text = "Cancel"
	_storm_dialog.confirmed.connect(_on_storm_confirmed)
	_storm_dialog.canceled.connect(_on_storm_canceled)
	margin.add_child(_storm_dialog)


func _build_mode_section() -> void:
	_mode_title = _section_label("Mode")
	_body.add_child(_mode_title)
	_mode_grid = GridContainer.new()
	_mode_grid.columns = 3
	_body.add_child(_mode_grid)


## One button for each of these modes and no other. The number on a button is the key that chooses it.
func _list_modes(listed: Array) -> void:
	_listed_modes = listed.duplicate()
	for btn: Button in _mode_buttons.values():
		_mode_grid.remove_child(btn)
		btn.queue_free()
	_mode_buttons.clear()
	for item: Array in MODES:
		var mode_key: String = item[0]
		if not (mode_key in listed):
			continue
		var text := "%d %s" % [_mode_buttons.size() + 1, item[1]]
		var btn := _make_group_button(text, _mode_group, mode_selected.emit.bind(mode_key))
		btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		btn.tooltip_text = MODE_TOOLTIPS.get(mode_key, "")
		_mode_grid.add_child(btn)
		_mode_buttons[mode_key] = btn
	_mode_title.text = "Mode (Keys 1-%d)" % _mode_buttons.size()
	_dlss_row.visible = "dlss" in listed


func _build_output_resolution_section() -> void:
	var row := HBoxContainer.new()
	_body.add_child(row)
	var title := _section_label("Render Target")
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(title)
	_output_value_label = Label.new()
	_output_value_label.focus_mode = Control.FOCUS_NONE
	row.add_child(_output_value_label)

	_output_slider = HSlider.new()
	_output_slider.min_value = 0.25
	_output_slider.max_value = 1.0
	_output_slider.step = 0.01
	_output_slider.focus_mode = Control.FOCUS_NONE
	_output_slider.value_changed.connect(output_scale_changed.emit)
	_body.add_child(_output_slider)

	var preset_row := HBoxContainer.new()
	_body.add_child(preset_row)
	for preset: float in OUTPUT_PRESETS:
		var btn := _make_button("%d%%" % roundi(preset * 100.0), output_scale_changed.emit.bind(preset))
		btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		preset_row.add_child(btn)


func _build_scale_section() -> void:
	var row := HBoxContainer.new()
	_body.add_child(row)
	var title := _section_label("Source Resolution")
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(title)
	_scale_value_label = Label.new()
	_scale_value_label.focus_mode = Control.FOCUS_NONE
	row.add_child(_scale_value_label)

	_scale_slider = HSlider.new()
	_scale_slider.min_value = 0.33
	_scale_slider.max_value = 1.0
	_scale_slider.step = 0.01
	_scale_slider.focus_mode = Control.FOCUS_NONE
	_scale_slider.value_changed.connect(scale_changed.emit)
	_body.add_child(_scale_slider)

	var preset_row := HBoxContainer.new()
	_body.add_child(preset_row)
	for preset: float in SCALE_PRESETS:
		var btn := _make_button("%d%%" % roundi(preset * 100.0), scale_changed.emit.bind(preset))
		btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		preset_row.add_child(btn)
		_scale_buttons.append(btn)


func _build_scene_section() -> void:
	_body.add_child(_section_label("Scene"))
	var scene_group := ButtonGroup.new()
	var scene_row := HBoxContainer.new()
	_body.add_child(scene_row)
	for item: Array in SCENES:
		var scene_key: String = item[0]
		var btn := _make_group_button(item[1], scene_group, _on_scene_button_pressed.bind(scene_key))
		btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		scene_row.add_child(btn)
		_scene_buttons[scene_key] = btn

	_glass_check = _make_checkbox("Glass / Transparents", glass_toggled.emit)
	_body.add_child(_glass_check)

	_effect_box = VBoxContainer.new()
	_effect_box.add_child(_section_label("Effects"))
	_body.add_child(_effect_box)
	var effect_grid := GridContainer.new()
	effect_grid.columns = 3
	_effect_box.add_child(effect_grid)
	for item: Array in EFFECTS:
		var effect: String = item[0]
		var btn := _make_toggle(item[1], func(on: bool) -> void: effect_toggled.emit(effect, on))
		btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		btn.tooltip_text = item[2]
		effect_grid.add_child(btn)
		_effect_buttons[effect] = btn

	var play_row := HBoxContainer.new()
	_body.add_child(play_row)
	_pause_button = _make_toggle("Pause [Space]", pause_toggled.emit)
	_pause_button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	play_row.add_child(_pause_button)
	play_row.add_child(_make_button("+1 [.]", step_requested.emit.bind(1)))
	play_row.add_child(_make_button("Reset", reset_frame_requested.emit))
	_frame_label = Label.new()
	_frame_label.focus_mode = Control.FOCUS_NONE
	_frame_label.custom_minimum_size = Vector2(46, 0)
	_frame_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	play_row.add_child(_frame_label)


func _build_options_section() -> void:
	_body.add_child(_section_label("Options"))
	var driver_title := _section_label("Renderer (Relaunches)")
	_body.add_child(driver_title)
	var driver_group := ButtonGroup.new()
	var driver_row := HBoxContainer.new()
	_body.add_child(driver_row)
	var other: Array = ["metal", "Metal"] if OS.has_feature("macos") else ["d3d12", "Direct3D 12"]
	for item: Array in [["vulkan", "Vulkan"], other]:
		var driver_key: String = item[0]
		var btn := _make_group_button(item[1], driver_group, driver_selected.emit.bind(driver_key))
		btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		if driver_key == "d3d12" and not OS.has_feature("windows"):
			btn.disabled = true
		driver_row.add_child(btn)
		_driver_buttons[driver_key] = btn

	_mask_check = _make_checkbox("Transparency Mask", mask_toggled.emit)
	_body.add_child(_mask_check)

	_exposure_check = _make_checkbox("FSR Auto Exposure", auto_exposure_toggled.emit)
	_body.add_child(_exposure_check)

	_dlss_row = HBoxContainer.new()
	_body.add_child(_dlss_row)
	var dlss_title := _section_label("DLSS Preset")
	_dlss_row.add_child(dlss_title)
	_dlss_preset_option = OptionButton.new()
	_dlss_preset_option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_dlss_preset_option.focus_mode = Control.FOCUS_NONE
	for item: Array in DLSS_PRESETS:
		_dlss_preset_option.add_item(item[1], item[0])
	_dlss_preset_option.item_selected.connect(func(index: int) -> void:
		dlss_preset_changed.emit(_dlss_preset_option.get_item_id(index))
	)
	_dlss_row.add_child(_dlss_preset_option)
	_dlss_preset_spin = SpinBox.new()
	_dlss_preset_spin.min_value = 0
	_dlss_preset_spin.max_value = 64
	_dlss_preset_spin.step = 1
	_dlss_preset_spin.custom_minimum_size = Vector2(64, 0)
	_dlss_preset_spin.tooltip_text = "Raw NGX preset ID (0=Default, 1-26=A-Z)"
	_dlss_preset_spin.value_changed.connect(func(value: float) -> void:
		dlss_preset_changed.emit(int(value))
	)
	_dlss_row.add_child(_dlss_preset_spin)

	_vsync_check = _make_checkbox("VSync", vsync_toggled.emit)
	_body.add_child(_vsync_check)

	_fullscreen_check = _make_checkbox("Fullscreen [F11]", fullscreen_toggled.emit)
	_body.add_child(_fullscreen_check)

	var sharp_row := HBoxContainer.new()
	_body.add_child(sharp_row)
	var sharp_title := _section_label("FSR / MetalFX Sharpness (0 = sharp)")
	sharp_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sharp_row.add_child(sharp_title)
	_sharpness_value_label = Label.new()
	_sharpness_value_label.focus_mode = Control.FOCUS_NONE
	sharp_row.add_child(_sharpness_value_label)

	_sharpness_slider = HSlider.new()
	_sharpness_slider.min_value = 0.0
	_sharpness_slider.max_value = 2.0
	_sharpness_slider.step = 0.05
	_sharpness_slider.focus_mode = Control.FOCUS_NONE
	_sharpness_slider.value_changed.connect(sharpness_changed.emit)
	_body.add_child(_sharpness_slider)

	var reset_hist_btn := _make_button("Reset History", reset_history_requested.emit)
	_body.add_child(reset_hist_btn)


func _build_diagnostics_section() -> void:
	_diag_fold = FoldableContainer.new()
	_diag_fold.title = "Diagnostics"
	_diag_fold.folded = true
	_diag_fold.focus_mode = Control.FOCUS_NONE
	_diag_fold.folding_changed.connect(_on_diagnostics_folding_changed)
	_body.add_child(_diag_fold)

	var box := VBoxContainer.new()
	_diag_fold.add_child(box)

	_diag_text = TextEdit.new()
	_diag_text.editable = false
	_diag_text.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	_diag_text.custom_minimum_size = Vector2(0, 128)
	_diag_text.add_theme_font_size_override(&"font_size", 11)
	box.add_child(_diag_text)

	var actions := HBoxContainer.new()
	box.add_child(actions)
	var refresh_btn := _make_button("Refresh", diagnostics_requested.emit)
	refresh_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	actions.add_child(refresh_btn)
	var copy_btn := _make_button("Copy", _on_copy_diagnostics)
	copy_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	actions.add_child(copy_btn)


func _on_scene_button_pressed(scene_key: String) -> void:
	if scene_key == _current_scene:
		return
	if scene_key == "storm":
		_restore_scene_buttons()
		_storm_dialog.popup_centered()
		return
	scene_selected.emit(scene_key)


func _on_storm_confirmed() -> void:
	scene_selected.emit("storm")


func _on_storm_canceled() -> void:
	_restore_scene_buttons()


func _restore_scene_buttons() -> void:
	for key: String in _scene_buttons:
		_scene_buttons[key].set_pressed_no_signal(key == _current_scene)


func _on_diagnostics_folding_changed(is_folded: bool) -> void:
	if not is_folded:
		diagnostics_requested.emit()
	_fit_scroll_height.call_deferred()


func _on_copy_diagnostics() -> void:
	diagnostics_requested.emit()
	DisplayServer.clipboard_set(_diag_text.text)


static func _build_theme() -> Theme:
	var t := Theme.new()
	t.default_font_size = 12

	var panel_box := StyleBoxFlat.new()
	panel_box.bg_color = Color(0.08, 0.08, 0.10, 0.82)
	panel_box.border_color = Color(0.32, 0.34, 0.38, 0.9)
	panel_box.set_border_width_all(1)
	panel_box.set_corner_radius_all(4)
	panel_box.set_content_margin_all(8)
	t.set_stylebox(&"panel", &"PanelContainer", panel_box)

	var btn_normal := StyleBoxFlat.new()
	btn_normal.bg_color = Color(0.16, 0.17, 0.20, 0.95)
	btn_normal.border_color = Color(0.30, 0.32, 0.36, 0.9)
	btn_normal.set_border_width_all(1)
	btn_normal.set_corner_radius_all(3)
	btn_normal.set_content_margin_all(4)
	t.set_stylebox(&"normal", &"Button", btn_normal)

	var btn_hover := btn_normal.duplicate() as StyleBoxFlat
	btn_hover.bg_color = Color(0.22, 0.24, 0.28, 0.95)
	btn_hover.border_color = Color(0.45, 0.48, 0.54, 1.0)
	t.set_stylebox(&"hover", &"Button", btn_hover)

	var btn_pressed := btn_normal.duplicate() as StyleBoxFlat
	btn_pressed.bg_color = Color(0.20, 0.36, 0.56, 1.0)
	btn_pressed.border_color = Color(0.45, 0.68, 0.95, 1.0)
	t.set_stylebox(&"pressed", &"Button", btn_pressed)

	var btn_disabled := btn_normal.duplicate() as StyleBoxFlat
	btn_disabled.bg_color = Color(0.12, 0.13, 0.15, 0.6)
	btn_disabled.border_color = Color(0.22, 0.23, 0.26, 0.5)
	t.set_stylebox(&"disabled", &"Button", btn_disabled)

	for edge: StringName in [&"margin_left", &"margin_top", &"margin_right", &"margin_bottom"]:
		t.set_constant(edge, &"MarginContainer", 12)
	t.set_constant(&"separation", &"VBoxContainer", 6)
	t.set_constant(&"separation", &"HBoxContainer", 4)
	t.set_constant(&"h_separation", &"GridContainer", 4)
	t.set_constant(&"v_separation", &"GridContainer", 4)
	return t


static func _section_label(text: String) -> Label:
	var lbl := Label.new()
	lbl.text = text
	lbl.focus_mode = Control.FOCUS_NONE
	lbl.add_theme_color_override(&"font_color", Color(0.70, 0.74, 0.80))
	return lbl


static func _make_button(text: String, callback: Callable) -> Button:
	var btn := Button.new()
	btn.text = text
	btn.focus_mode = Control.FOCUS_NONE
	btn.pressed.connect(callback)
	return btn


static func _make_group_button(text: String, group: ButtonGroup, callback: Callable) -> Button:
	var btn := Button.new()
	btn.text = text
	btn.toggle_mode = true
	btn.button_group = group
	btn.focus_mode = Control.FOCUS_NONE
	btn.pressed.connect(callback)
	return btn


static func _make_toggle(text: String, callback: Callable) -> Button:
	var btn := Button.new()
	btn.text = text
	btn.toggle_mode = true
	btn.focus_mode = Control.FOCUS_NONE
	btn.toggled.connect(callback)
	return btn


static func _make_checkbox(text: String, callback: Callable) -> CheckBox:
	var box := CheckBox.new()
	box.text = text
	box.focus_mode = Control.FOCUS_NONE
	box.toggled.connect(callback)
	return box
