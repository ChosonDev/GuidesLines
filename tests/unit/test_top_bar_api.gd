extends "res://addons/gut/test.gd"

var mod_root = ProjectSettings.globalize_path("res://").plus_file("..").simplify_path()

class FakeMod:
	var Global = null
	var guides_tool = null
	var guides_lines_api = null
	var markers_visible = true
	var markers_opacity = 1.0
	var cross_guides_enabled = true
	var perm_vertical_enabled = false
	var perm_horizontal_enabled = false
	var show_coordinates_enabled = false

class FakeGlobal:
	var Root = ""
	var Editor = null
	var API = null

class FakeToolPanel:
	extends Control
	var Align = null
	func _init():
		Align = VBoxContainer.new()
		add_child(Align)

var _type_events = []
var _action_events = []
var _overlap_events = []
var _owner_events = []
var _menu_events = []

func _on_context_menu_action(action_id, marker, world_position):
	_menu_events.append([action_id, marker.id, world_position])

func _on_marker_type_changed(marker_type):
	_type_events.append(marker_type)

func _on_action_mode_changed(mode):
	_action_events.append(mode)

func _on_overlap_mode_changed(mode):
	_overlap_events.append(mode)

func _on_top_bar_owner_changed(owner_id):
	_owner_events.append(owner_id)

func _make_editor() -> Control:
	var editor = Control.new()
	var vpart = Control.new()
	vpart.name = "VPartition"
	var panels = Control.new()
	panels.name = "Panels"
	var hsplit = Control.new()
	hsplit.name = "HSplit"
	var content = Control.new()
	content.name = "Content"
	hsplit.add_child(content)
	panels.add_child(hsplit)
	vpart.add_child(panels)
	editor.add_child(vpart)
	return editor

func test_top_bar_api_acquire_customize_signals_and_release():
	var ToolClass = load(mod_root.plus_file("scripts/tool/GuidesLinesTool.gd"))
	var ApiClass = load(mod_root.plus_file("scripts/api/guides_lines_api.gd"))
	var editor = _make_editor()
	add_child_autofree(editor)
	var tool_panel = FakeToolPanel.new()
	add_child_autofree(tool_panel)

	var mod = FakeMod.new()
	mod.Global = FakeGlobal.new()
	mod.Global.Root = mod_root + "/"
	mod.Global.Editor = editor

	var tool = ToolClass.new(mod)
	tool.tool_panel = tool_panel
	mod.guides_tool = tool
	var api = ApiClass.new(mod, null)
	mod.guides_lines_api = api
	tool.create_ui_panel()

	_type_events.clear()
	_action_events.clear()
	_overlap_events.clear()
	_owner_events.clear()
	api.connect("marker_type_changed", self, "_on_marker_type_changed")
	api.connect("action_mode_changed", self, "_on_action_mode_changed")
	api.connect("overlap_mode_changed", self, "_on_overlap_mode_changed")
	api.connect("top_bar_owner_changed", self, "_on_top_bar_owner_changed")

	# Initially hidden while GuidesLinesTool is disabled.
	assert_false(tool.ui._top_bar.visible)

	# Even if GuidesLines was left in delete_mode, external acquisition must keep allowed controls active.
	tool.set_delete_mode(true)
	var custom_fill = HBoxContainer.new()
	add_child_autofree(custom_fill)

	assert_true(api.acquire_top_bar("Choson.BuildingPlanner", {
		"hide_path_arrow": true,
		"disabled_marker_types": ["Line", "Path"],
		"disable_action_modes": true,
		"hidden_sections": ["action_modes"],
		"disabled_overlap_modes": ["cut"],
		"disable_template_capture": true,
		"overlap_enabled_marker_types": ["Shape", "Template"],
		"custom_settings_panels": {"Fill": custom_fill},
	}))

	assert_true(tool.ui._top_bar.visible)
	assert_true(tool.ui.get_control("LineTypeButton").disabled)
	assert_true(tool.ui.get_control("PathTypeButton").disabled)
	tool.set_path_end_arrow(true)
	assert_false(tool.ui.get_control("PathEndArrowCheckbox").visible)
	assert_false(tool.ui.get_control("PathArrowSettings").visible)
	assert_false(tool.ui.get_control("ShapeTypeButton").disabled)
	assert_false(tool.ui.get_control("FillTypeButton").disabled)
	assert_false(tool.ui.get_control("TemplateTypeButton").disabled)
	assert_true(tool.ui.get_control("PlaceModeButton").disabled)
	assert_true(tool.ui.get_control("MoveModeButton").disabled)
	assert_true(tool.ui.get_control("DeleteModeButton").disabled)
	assert_false(tool.ui.get_control("ToolActionModesRow").visible)
	assert_false(tool.ui.get_control("TopBarSep2").visible)
	assert_true(tool.ui.is_action_modes_locked())

	# Switching to Fill shows custom panel and hides GuidesLines built-in fill row and disables Overlap.
	assert_true(api.set_marker_type("Fill"))
	assert_eq(_type_events, ["Fill"])
	assert_true(custom_fill.visible)
	assert_false(tool.ui._fill_top_settings.visible)
	for btn in tool.ui.get_control("OverlapModesRow").get_children():
		assert_true(btn.disabled)

	# Switching to Shape hides custom panel, shows Shape settings, enables 5 overlap modes and locks Cut.
	assert_true(api.set_marker_type("Shape"))
	assert_false(custom_fill.visible)
	assert_true(tool.ui._shape_top_settings.visible)
	for btn in tool.ui.get_control("OverlapModesRow").get_children():
		var mode_key = btn.get_meta("overlap_mode")
		assert_eq(btn.disabled, mode_key == "cut")

	assert_true(api.set_overlap_mode("merge"))
	assert_eq(api.get_overlap_mode(), "merge")
	assert_eq(_overlap_events, ["merge"])

	# Template mode locks Add Template / Create Group while keeping Overlap enabled.
	assert_true(api.set_marker_type("Template"))
	assert_true(tool.ui._add_template_btn.disabled)
	assert_true(tool.ui._create_group_btn.disabled)
	assert_false(tool.ui.get_control("OverlapModesRow").get_child(0).disabled)
	assert_true(tool.ui.get_control("OverlapModesRow").get_child(5).disabled)

	# Wheel adjustment syncs Shape Radius/Side/Angle and Template Rotation/Scale directly.
	assert_true(api.set_marker_type("Shape"))
	tool.set_shape_radius(2.0)
	tool.set_shape_angle(10.0)
	assert_true(api.adjust_placement_with_wheel(1, true))
	assert_almost_eq(tool.active_shape_radius, 2.1, 0.001)
	assert_almost_eq(tool.ui.get_control("ShapeRadiusSpinBox").value, 2.1, 0.001)
	assert_true(api.adjust_placement_with_wheel(1, false))
	assert_almost_eq(tool.active_shape_angle, 15.0, 0.001)
	assert_almost_eq(tool.ui.get_control("ShapeAngleSpinBox").value, 15.0, 0.001)
	tool.set_shape_preset(tool.SHAPE_HEXAGON)
	tool.set_shape_size_mode("side")
	tool.set_shape_side(1.5)
	assert_true(api.adjust_placement_with_wheel(1, true))
	assert_almost_eq(tool.active_shape_side, 1.6, 0.001)
	assert_almost_eq(tool.ui.get_control("ShapeSideSpinBox").value, 1.6, 0.001)

	tool.templates.append({"id": 1, "name": "Room 1", "data": {"marker_type": "Shape", "shape_radius": 2.0, "shape_angle": 0.0, "shape_sides": 6}})
	tool.select_template(0)
	assert_true(api.set_marker_type("Template"))
	assert_true(api.adjust_placement_with_wheel(1, false))
	assert_almost_eq(tool.template_rotation_offset, 5.0, 0.001)
	assert_almost_eq(tool.ui.get_control("GroupRotation").value, 5.0, 0.001)
	assert_true(api.adjust_placement_with_wheel(1, true))
	assert_almost_eq(tool.template_scale, 1.1, 0.001)
	assert_almost_eq(tool.ui.get_control("GroupScale").value, 110.0, 0.01)

	# Activating GuidesLinesTool suspends external overrides cleanly.
	tool.Enable()
	assert_false(tool.ui.is_external_top_bar_active())
	assert_false(tool.ui.get_control("PlaceModeButton").disabled)
	assert_true(tool.ui.get_control("ToolActionModesRow").visible)
	assert_false(custom_fill.visible)
	assert_true(tool.ui.get_control("PathEndArrowCheckbox").visible)
	assert_true(tool.ui.get_control("PathArrowSettings").visible)
	assert_true(tool.active_path_end_arrow)
	tool.Disable()

	# Releasing detaches custom_fill without freeing it and hides the top bar.
	assert_false(api.release_top_bar("OtherOwner"))
	assert_true(api.release_top_bar("Choson.BuildingPlanner"))
	assert_eq(api.get_top_bar_owner(), "")
	assert_eq(_owner_events, ["Choson.BuildingPlanner", ""])

	# General third-party config: hidden sections, per-button hiding, custom tooltips, action mode API & Line wheel.
	var default_fill_tip = tool.ui.get_control("FillTypeButton").hint_tooltip
	assert_true(api.acquire_top_bar("ThirdParty.Mod", {
		"hidden_sections": ["overlap", "settings"],
		"hidden_marker_types": ["Path"],
		"disabled_action_modes": ["delete"],
		"marker_type_tooltips": {"Fill": "Custom Fill Tooltip"},
	}))
	assert_eq(api.get_top_bar_owner(), "ThirdParty.Mod")
	assert_false(tool.ui.get_control("OverlapModesRow").visible)
	assert_false(tool.ui._settings_panel.visible)
	assert_false(tool.ui.get_control("TopBarSep2").visible)
	assert_true(tool.ui.get_control("TopBarSep1").visible)
	assert_false(tool.ui.get_control("PathTypeButton").visible)
	assert_false(tool.ui.get_control("PlaceModeButton").disabled)
	assert_false(tool.ui.get_control("MoveModeButton").disabled)
	assert_true(tool.ui.get_control("DeleteModeButton").disabled)
	assert_eq(tool.ui.get_control("FillTypeButton").hint_tooltip, "Custom Fill Tooltip")

	assert_true(api.set_action_mode("move"))
	assert_eq(api.get_action_mode(), "move")
	assert_true(api.set_action_mode("place"))
	assert_eq(api.get_action_mode(), "place")
	assert_eq(_action_events, ["delete", "move", "place"])

	assert_true(api.set_marker_type("Line"))
	assert_eq(api.get_marker_type(), "Line")
	tool.set_angle(10.0)
	assert_true(api.adjust_placement_with_wheel(1, false))
	assert_almost_eq(tool.active_angle, 11.0, 0.001)

	assert_true(api.release_top_bar("ThirdParty.Mod"))
	assert_eq(tool.ui.get_control("FillTypeButton").hint_tooltip, default_fill_tip)
	assert_true(tool.ui.get_control("OverlapModesRow").visible)
	assert_true(tool.ui.get_control("PathTypeButton").visible)

	# External context menu API: filtered built-in actions, custom items, Pick Settings & Delete while tool disabled.
	var MarkerOverlayClass = load(mod_root.plus_file("scripts/overlays/MarkerOverlay.gd"))
	var GuideMarkerClass = load(mod_root.plus_file("scripts/guides/GuideMarker.gd"))
	tool.GuideMarkerClass = GuideMarkerClass
	tool.MarkerOverlayClass = MarkerOverlayClass
	var overlay = MarkerOverlayClass.new()
	overlay.tool = tool
	add_child_autofree(overlay)
	tool.overlay = overlay

	var shape_id = api.place_shape_marker_plain(Vector2(100, 100), 3.0, 25.0, 8)
	assert_true(shape_id >= 0)
	_menu_events.clear()
	api.connect("context_menu_action", self, "_on_context_menu_action")

	assert_false(api.open_marker_context_menu(Vector2(500, 500), Vector2(50, 50)))
	assert_true(api.open_marker_context_menu(Vector2(100, 100), Vector2(50, 50), {
		"actions": ["pick_settings", "save_template", "delete"],
		"custom_items": [{"id": "bp_custom", "label": "Custom Action"}],
	}))
	assert_true(api.is_marker_context_menu_open())
	var popup = overlay.context_menu.popup
	assert_ne(popup.get_item_index(overlay.context_menu.PICK_SETTINGS), -1)
	assert_eq(popup.get_item_index(overlay.context_menu.MOVE), -1)
	assert_ne(popup.get_item_index(overlay.context_menu.CUSTOM_ACTION_BASE), -1)

	# Trigger custom action and verify signal.
	overlay.context_menu._on_action(overlay.context_menu.CUSTOM_ACTION_BASE)
	assert_eq(_menu_events.size(), 1)
	assert_eq(_menu_events[0][0], "bp_custom")
	assert_eq(_menu_events[0][1], shape_id)

	# Trigger Pick Settings while GuidesLinesTool is disabled.
	assert_true(api.open_marker_context_menu(Vector2(100, 100), Vector2(50, 50), {"actions": ["pick_settings"]}))
	overlay.context_menu._on_action(overlay.context_menu.PICK_SETTINGS)
	assert_eq(tool.active_marker_type, "Shape")
	assert_eq(tool.active_shape_sides, 8)
	assert_almost_eq(tool.active_shape_radius, 3.0, 0.001)
	assert_almost_eq(tool.active_shape_angle, 25.0, 0.001)

	# Trigger Delete while GuidesLinesTool is disabled.
	assert_true(api.open_marker_context_menu(Vector2(100, 100), Vector2(50, 50), {"actions": ["delete"]}))
	overlay.context_menu._on_action(overlay.context_menu.DELETE)
	assert_null(api.get_marker(shape_id))
	assert_false(api.is_marker_context_menu_open())
	tool.overlay = null

	assert_true(is_instance_valid(custom_fill))
	assert_null(custom_fill.get_parent())
	assert_false(tool.ui._top_bar.visible)
	custom_fill.free()
	api._unload()
	tool.ui._destroy_overlap_panel()
	tool.ui.tool = null
	tool.placement.tool = null
	tool._fill_handler.tool = null
	mod.guides_tool = null
	mod.guides_lines_api = null
	tool.parent_mod = null
	api._mod = null
	yield(get_tree(), "idle_frame")
