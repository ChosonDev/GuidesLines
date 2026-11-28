extends CanvasLayer

# MarkerContextMenu - Screen-space actions and click-to-place movement/duplication.
const CLASS_NAME = "MarkerContextMenu"
const HEADER = 999
const MOVE = 0
const DUPLICATE = 1
const PICK_SETTINGS = 2
const APPLY_COLOR = 3
const SAVE_TEMPLATE = 4
const DELETE = 5
const CUSTOM_ACTION_BASE = 1000
const DEFAULT_ACTIONS = ["move", "duplicate", "pick_settings", "apply_color", "save_template", "delete"]
const ACTION_NAME_TO_ID = {
	"move": MOVE,
	"duplicate": DUPLICATE,
	"pick_settings": PICK_SETTINGS,
	"apply_color": APPLY_COLOR,
	"save_template": SAVE_TEMPLATE,
	"delete": DELETE,
}
const ACTION_ID_TO_NAME = {
	MOVE: "move",
	DUPLICATE: "duplicate",
	PICK_SETTINGS: "pick_settings",
	APPLY_COLOR: "apply_color",
	SAVE_TEMPLATE: "save_template",
	DELETE: "delete",
}
const ACTION_LABELS = {
	MOVE: "Move",
	DUPLICATE: "Duplicate",
	PICK_SETTINGS: "Pick Settings",
	APPLY_COLOR: "Apply Active Color",
	SAVE_TEMPLATE: "Save as Template",
	DELETE: "Delete",
}

var tool = null
var popup = null
var _target = null
var _click_position = Vector2.ZERO
var _moving = false
var _duplicating = false
var _external_open = false
var _custom_actions = {}

func _ready():
	layer = 100
	popup = PopupMenu.new()
	_rebuild_popup("Marker", {}, false)
	popup.connect("id_pressed", self, "_on_action")
	popup.connect("popup_hide", self, "_on_popup_hide")
	add_child(popup)

func _rebuild_popup(header_text: String, options: Dictionary, external: bool) -> void:
	_custom_actions.clear()
	popup.clear()
	popup.add_item(header_text, HEADER)
	popup.set_item_disabled(0, true)

	var actions = options.get("actions", DEFAULT_ACTIONS)
	if not actions is Array:
		actions = DEFAULT_ACTIONS
	var disabled_actions = options.get("disabled_actions", [])
	if not disabled_actions is Array:
		disabled_actions = []

	var regular = []
	var has_delete = false
	for name in actions:
		if not ACTION_NAME_TO_ID.has(name):
			continue
		if name == "delete":
			has_delete = true
		else:
			regular.append(name)

	var added_any = false
	if not regular.empty():
		popup.add_separator()
		for name in regular:
			var id = ACTION_NAME_TO_ID[name]
			popup.add_item(ACTION_LABELS[id], id)
			var idx = popup.get_item_count() - 1
			var is_disabled = (name in disabled_actions) or (external and id in [MOVE, DUPLICATE])
			popup.set_item_disabled(idx, is_disabled)
			added_any = true

	var custom_items = options.get("custom_items", [])
	if custom_items is Array and not custom_items.empty():
		popup.add_separator()
		var next_id = CUSTOM_ACTION_BASE
		for item in custom_items:
			if not item is Dictionary:
				continue
			var item_id = str(item.get("id", "")).strip_edges()
			var label = str(item.get("label", "")).strip_edges()
			if item_id.empty() or label.empty():
				continue
			popup.add_item(label, next_id)
			if bool(item.get("disabled", false)):
				popup.set_item_disabled(popup.get_item_index(next_id), true)
			_custom_actions[next_id] = item_id
			next_id += 1
			added_any = true

	if has_delete:
		popup.add_separator()
		popup.add_item(ACTION_LABELS[DELETE], DELETE)
		popup.set_item_disabled(popup.get_item_index(DELETE), "delete" in disabled_actions)
		added_any = true
	elif not added_any:
		popup.add_separator()

func _on_popup_hide() -> void:
	# PopupMenu may hide before id_pressed; let the selected action run first.
	call_deferred("_clear_dismissed_target")

func _clear_dismissed_target() -> void:
	if not popup.visible and not _moving:
		_target = null
		_external_open = false

func open_at(marker, world_position: Vector2, screen_position: Vector2, options: Dictionary = {}, external: bool = false) -> void:
	cancel()
	tool._move_selected_marker = null
	_target = marker
	_click_position = world_position
	_external_open = external
	_rebuild_popup("%s #%d" % [marker.marker_type, marker.id], options, external)
	popup.rect_size = Vector2.ZERO
	popup.rect_position = screen_position
	popup.popup()
	if tool.overlay:
		tool.overlay.update()

func _exit_tree():
	cancel()

func cancel() -> void:
	if popup:
		popup.hide()
	if _moving and tool and tool._move_selected_marker == _target:
		tool._move_selected_marker = null
		if tool.overlay:
			tool.overlay.update()
	_moving = false
	_duplicating = false
	_external_open = false
	_custom_actions.clear()
	_target = null

func _target_exists() -> bool:
	return tool != null and _target != null and tool.markers_lookup.get(_target.id) == _target

func _process(_delta):
	if _target == null:
		return
	if not tool or (not _external_open and not tool.is_enabled) or not _target_exists():
		cancel()
	elif _moving and (not tool.move_mode or tool._move_selected_marker != _target):
		cancel()

func _on_action(action: int) -> void:
	if _custom_actions.has(action):
		if not tool or not _target_exists():
			cancel()
			return
		var custom_id = _custom_actions[action]
		var marker_snapshot = _target.Save()
		marker_snapshot["position"] = _target.position
		var click_pos = _click_position
		cancel()
		if tool.parent_mod and tool.parent_mod.guides_lines_api:
			tool.parent_mod.guides_lines_api._notify_context_menu_action(custom_id, marker_snapshot, click_pos)
		return
	var needs_enabled = (action in [MOVE, DUPLICATE]) or (action == PICK_SETTINGS and not _external_open)
	if not tool or (needs_enabled and not tool.is_enabled) or not _target_exists():
		cancel()
		return
	var action_name = ACTION_ID_TO_NAME.get(action, "")
	var marker_snapshot = _target.Save()
	marker_snapshot["position"] = _target.position
	var click_pos = _click_position
	popup.hide()
	if action == MOVE or action == DUPLICATE:
		if not tool.cached_worldui:
			cancel()
			return
		tool._cancel_path_placement()
		tool.set_move_mode(true)
		tool._move_selected_marker = _target
		tool._move_drag_offset = _click_position - _target.position
		tool._move_drag_pos = tool.cached_worldui.MousePosition
		_moving = true
		_duplicating = action == DUPLICATE
		if tool.overlay:
			tool.overlay.update()
	elif action == PICK_SETTINGS:
		tool.pick_settings_from_marker(_target)
		cancel()
	elif action == APPLY_COLOR:
		tool.recolor_marker(_target, tool.active_color)
		cancel()
	elif action == SAVE_TEMPLATE:
		tool.capture_marker_object_as_template(_target)
		cancel()
	elif action == DELETE:
		tool.api_delete_marker_by_id(_target.id)
		cancel()
	if action_name != "" and tool.parent_mod and tool.parent_mod.guides_lines_api:
		tool.parent_mod.guides_lines_api._notify_context_menu_action(action_name, marker_snapshot, click_pos)

# Shared entry point for optional SelectTool providers; Move/Duplicate/Pick require activation.
func execute(action: int, marker, world_position: Vector2) -> void:
	cancel()
	_target = marker
	_click_position = world_position
	_on_action(action)

# Called before ordinary overlay input: GUI still receives events while open.
func handle_input(event, over_canvas: bool) -> bool:
	if popup and popup.visible:
		return true
	if not _moving:
		return false
	if not _target_exists() or not tool.move_mode or tool._move_selected_marker != _target:
		cancel()
		return false
	if event is InputEventMouseButton and event.pressed:
		if event.button_index == BUTTON_LEFT and over_canvas and tool.cached_worldui and tool.cached_worldui.IsInsideBounds:
			var position = tool.cached_worldui.MousePosition - tool._move_drag_offset
			if tool.parent_mod.Global.Editor.IsSnapping:
				position = tool.snap_position_to_grid(position)
			if tool.cached_world and tool.cached_world.WorldRect.has_point(position):
				if _duplicating:
					tool.duplicate_marker_at(_target, position)
				else:
					tool.move_marker(_target, position)
		cancel()
		get_tree().set_input_as_handled()
	elif event is InputEventKey and event.pressed:
		cancel()
		get_tree().set_input_as_handled()
	# Releases never commit this movement; mouse motion uses the existing preview.
	return true
