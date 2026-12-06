extends Reference

const GeometryUtils = preload("../utils/GeometryUtils.gd")
const Persistence = preload("../tool/GuidesLinesPersistence.gd")

# GuidesLinesApi - External API for the GuidesLines mod
#
# Allows other mods to interact with GuidesLines programmatically.
#
# Usage from another mod:
#
#   # After map is loaded, check if the API is available:
#   if self.Global.API.has("GuidesLinesApi"):
#       var gl = self.Global.API.GuidesLinesApi
#       var id = gl.place_line_marker(Vector2(512, 512))
#       gl.connect("marker_placed", self, "_on_marker_placed")
#
#   # Or listen for late registration:
#   self.Global.API.connect("api_registered", self, "_on_api_registered")
#   func _on_api_registered(api_id, _api):
#       if api_id == "GuidesLinesApi":
#           var gl = self.Global.API.GuidesLinesApi
#           ...
#
# ============================================================================
# SIGNALS
# ============================================================================

# Emitted when any marker is placed via tool or API.
# marker_id: int  — unique marker id
# position:  Vector2 — world position of the marker
signal marker_placed(marker_id, position)

# Emitted when a single marker is deleted.
# marker_id: int — unique marker id that was removed
signal marker_deleted(marker_id)

# Emitted when all markers are cleared at once.
signal all_markers_deleted()

# Emitted when an overlay setting changes.
# setting_name: String — one of "cross_guides", "perm_vertical",
#                        "perm_horizontal", "show_coordinates",
#                        "markers_visible", "markers_opacity"
# value: bool | float
signal settings_changed(setting_name, value)

# Emitted when the active marker type changes via UI or API.
# marker_type: String — "Line" | "Shape" | "Path" | "Fill" | "Template"
signal marker_type_changed(marker_type)

# Emitted when the active tool action mode changes via UI or API.
# mode: String — "place" | "move" | "delete"
signal action_mode_changed(mode)

# Emitted when the active shape overlap mode changes via UI or API.
# mode: String — "normal" | "merge" | "conforming" | "wrapping" | "difference" | "cut"
signal overlap_mode_changed(mode)

# Emitted when external ownership of the floating top bar changes.
# owner_id: String — new owner id, or "" when released
signal top_bar_owner_changed(owner_id)

# Emitted when an item is chosen from the marker context menu (built-in or custom).
# action_id: String — built-in action name or custom item id
# marker: Dictionary — snapshot of the target marker (with Vector2 position)
# world_position: Vector2 — world-space right-click position
signal context_menu_action(action_id, marker, world_position)

# ============================================================================
# INTERNALS
# ============================================================================

const CLASS_NAME = "GuidesLinesApi"

var _mod   # Reference to GuidesLines main script
var LOGGER  # Logger instance
var _geometry_cell_size = null
var _preview_revision = -1
var _preview_regions = []
const PREVIEW_CACHE_LIMIT = 8

# ============================================================================
# INIT / UNLOAD
# ============================================================================

func _init(mod, logger):
	_mod = mod
	LOGGER = logger
	if LOGGER:
		LOGGER.info("GuidesLinesApi initialized")

func _unload():
	_preview_regions.clear()
	if _tool() != null and _tool().ui != null:
		_tool().ui.release_top_bar("")
	if LOGGER:
		LOGGER.info("Unloading %s." % [CLASS_NAME])
	# Disconnect all signal connections
	for signal_dict in get_signal_list():
		var signal_name = signal_dict.name
		for callable_dict in get_signal_connection_list(signal_name):
			disconnect(signal_name, callable_dict.target, callable_dict.method)

# ============================================================================
# MARKER PLACEMENT
# ============================================================================

## Capture synchronous GuidesLines edits for a caller-owned compound history action.
## Returns false if unavailable or already capturing. Do not yield while capturing.
## Always pair a successful begin with end_history_capture(), even on failure.
## The caller must either record the returned actions or undo them in reverse order.
func begin_history_capture() -> bool:
	if not _has_tool() or _tool()._captured_history != null:
		if LOGGER: LOGGER.error("GuidesLinesApi: begin_history_capture requires a ready tool and no active capture.")
		return false
	_tool()._captured_history = []
	return true

## Ends capture and returns original history records in execution order.
## Their undo()/redo() preserve marker IDs and boolean geometry snapshots.
func end_history_capture() -> Array:
	if not _has_tool() or _tool()._captured_history == null:
		if LOGGER: LOGGER.error("GuidesLinesApi: end_history_capture requires an active capture.")
		return []
	var records: Array = _tool()._captured_history
	_tool()._captured_history = null
	return records

## Places a Line marker at [position].
## Returns the integer id of the created marker, or -1 on failure.
## Parameters:
##   position — world-space Vector2
##   angle    — line angle in degrees (default 0.0)
##   mirror   — whether to also draw the mirrored line (default false)
##   color    — marker color (default Color(0, 0.7, 1, 1))
func place_line_marker(position: Vector2, angle: float = 0.0, mirror: bool = false, color = null) -> int:
	if not _has_tool():
		return -1
	var tool = _tool()
	var marker_id = tool.next_id
	var marker_data = {
		"position": position,
		"marker_type": "Line",
		"color": color if color != null else tool.active_color,
		"show_coordinates": tool.show_coordinates,
		"id": marker_id,
		"angle": angle,
		"mirror": mirror,
	}
	tool.api_place_marker(marker_data)
	if LOGGER:
		LOGGER.debug("API: Line marker placed id=%d pos=%s angle=%.1f" % [marker_id, str(position), angle])
	return marker_id

## Places a Shape marker at [position].
## Returns the integer id of the created marker, or -1 on failure.
## Parameters:
##   position — world-space Vector2
##   radius   — circumradius in grid cells (default 1.0)
##   angle    — rotation in degrees (default 0.0)
##   sides    — number of polygon sides (default 6)
##   color    — marker color (default active color)
func place_shape_marker(position: Vector2, radius: float = 1.0,
						angle: float = 0.0, sides: int = 6, color = null) -> int:
	return _place_shape_marker(position, radius, angle, sides, color, true)

## Places a full Shape without inheriting the tool's Conform/Wrap modes.
## Other markers and the user's mode settings remain unchanged, including on redo.
func place_shape_marker_plain(position: Vector2, radius: float = 1.0,
		angle: float = 0.0, sides: int = 6, color = null) -> int:
	return _place_shape_marker(position, radius, angle, sides, color, false)

func _place_shape_marker(position, radius, angle, sides, color, apply_tool_modes) -> int:
	if not _has_tool():
		return -1
	var tool = _tool()
	var marker_id = tool.next_id
	var marker_data = {
		"position": position,
		"marker_type": "Shape",
		"color": color if color != null else tool.active_color,
		"id": marker_id,
		"shape_radius": radius,
		"shape_angle": angle,
		"shape_sides": sides,
	}
	tool.api_place_marker(marker_data, apply_tool_modes)
	if LOGGER:
		LOGGER.debug("API: Shape marker placed id=%d pos=%s sides=%d" % [marker_id, str(position), sides])
	return marker_id

## Places a Path marker.
## Returns the integer id of the created marker, or -1 on failure.
## Parameters:
##   points — Array of Vector2, minimum 2 points
##   closed — whether the path is a closed loop (default false)
##   color  — marker color (default active color)
func place_path_marker(points: Array, closed: bool = false, color = null) -> int:
	if not _has_tool():
		return -1
	if points.size() < 2:
		if LOGGER:
			LOGGER.warn("API: place_path_marker requires at least 2 points")
		return -1
	var tool = _tool()
	var marker_id = tool.next_id
	var marker_data = {
		"position": points[0],
		"marker_type": "Path",
		"color": color if color != null else tool.active_color,
		"id": marker_id,
		"marker_points": points.duplicate(),
		"path_closed": closed,
	}
	tool.api_place_marker(marker_data)
	if LOGGER:
		LOGGER.debug("API: Path marker placed id=%d points=%d closed=%s" % [marker_id, points.size(), str(closed)])
	return marker_id

## Spiral settings override GeometryUtils.SPIRAL_DEFAULTS (cells, degrees).
## Places a closed constant-width strip. Tool modes are opt-in, like plain Shape placement.
## Returns -1 without history or ID changes on invalid/unavailable geometry.
func place_spiral_shape_marker(position: Vector2, settings: Dictionary = {}, color = null, apply_tool_modes: bool = false) -> int:
	return _place_spiral_marker(position, settings, true, color, apply_tool_modes, false)

## Places an open spiral; reverse changes point order and hence the arrow end.
func place_spiral_path_marker(position: Vector2, settings: Dictionary = {}, color = null, end_arrow: bool = false) -> int:
	return _place_spiral_marker(position, settings, false, color, false, end_arrow)

func _place_spiral_marker(position, overrides, closed, color, apply_tool_modes, end_arrow) -> int:
	if not _has_tool():
		return -1
	if is_nan(position.x) or is_inf(position.x) or is_nan(position.y) or is_inf(position.y) or (color != null and not color is Color):
		return -1
	var settings = GeometryUtils.SPIRAL_DEFAULTS.duplicate(true)
	for key in overrides:
		if not settings.has(key):
			return -1
		settings[key] = overrides[key]
	var result = GeometryUtils.build_spiral(settings, closed)
	if result.error != "":
		if LOGGER: LOGGER.warn(result.error)
		return -1
	var tool = _tool()
	var cell_size = tool._get_grid_cell_size()
	if cell_size == null or cell_size.x <= 0 or cell_size.y <= 0:
		return -1
	var points = []
	for point in result.points:
		points.append(position + point * min(cell_size.x, cell_size.y))
	var id = tool.next_id
	var data = {"id": id, "position": position, "marker_type": "Shape" if closed else "Path",
		"marker_subtype": "Spiral", "spiral_settings": settings, "color": color if color != null else tool.active_color}
	if closed:
		data["shape_radius"] = settings.outer_radius
		data["shape_angle"] = settings.angle
		data["shape_sides"] = 6
		data["shape_primitives"] = GeometryUtils.points_to_segs(points)
	else:
		data["marker_points"] = points
		data["path_closed"] = false
		data["path_end_arrow"] = end_arrow
		data["arrow_head_length"] = tool.active_arrow_head_length
		data["arrow_head_angle"] = tool.active_arrow_head_angle
	tool.api_place_marker(data, apply_tool_modes)
	return id

## Places an Arrow marker from [from_pos] to [to_pos].
## Internally creates a Path marker with path_end_arrow = true
## (Arrow type was merged into Path in v2.1.6; this function remains for API compatibility).
## Returns the integer id of the created marker, or -1 on failure.
## Parameters:
##   from_pos    — start world-space Vector2
##   to_pos      — end world-space Vector2
##   head_length — arrowhead length in pixels (default 50.0)
##   head_angle  — arrowhead opening angle in degrees (default 30.0)
##   color       — marker color (default active color)
func place_arrow_marker(from_pos: Vector2, to_pos: Vector2,
						head_length: float = 50.0, head_angle: float = 30.0, color = null) -> int:
	if not _has_tool():
		return -1
	var tool = _tool()
	var marker_id = tool.next_id
	var marker_data = {
		"position": from_pos,
		"marker_type": "Path",
		"color": color if color != null else tool.active_color,
		"id": marker_id,
		"marker_points": [from_pos, to_pos],
		"path_closed": false,
		"path_end_arrow": true,
		"arrow_head_length": head_length,
		"arrow_head_angle": head_angle,
	}
	tool.api_place_marker(marker_data)
	if LOGGER:
		LOGGER.debug("API: Arrow(Path) marker placed id=%d from=%s to=%s" % [marker_id, str(from_pos), str(to_pos)])
	return marker_id

# ============================================================================
# SHAPE PLACEMENT WITH INTERACTION MODES
# ============================================================================

## Places a virtual Shape and merges it into every overlapping existing Shape
## marker (union of outlines).  No new marker is created.
## All overlapping markers are folded into a single primary marker; the rest
## are deleted and their IDs returned in "absorbed_marker_ids".
##
## Note: If the virtual shape is nearly identical to a single existing marker
## (same position, same vertex count), no merge occurs and the existing marker
## remains unchanged. This prevents degenerate polygons from identical overlaps.
##
## Returns a Dictionary on success:
##   {
##     "affected_markers": Array — one entry for the surviving primary marker:
##       {
##         "marker_id":    int,
##         "new_polygon":  Array[Vector2] — full union outline,
##         "old_position": Vector2,
##         "new_position": Vector2,       — average of all participants,
##       }
##     "absorbed_marker_ids": Array[int] — IDs of markers that were deleted
##                              during the merge (empty if only one overlap)
##   }
## Returns {} on internal failure.
## Returns {"affected_markers":[], "absorbed_marker_ids":[]} when no overlap.
## An identical overlap reports the unchanged surviving marker in affected_markers.
##
## Parameters:
##   position — world-space Vector2 centre of the virtual new shape
##   radius   — circumradius in grid cells (default 1.0)
##   angle    — rotation in degrees (default 0.0)
##   sides    — number of polygon sides (default 6)
func place_shape_merge(position: Vector2, radius: float = 1.0,
		angle: float = 0.0, sides: int = 6) -> Dictionary:
	if not _has_tool():
		return {}
	var tool = _tool()
	var marker_data = {
		"position":     position,
		"marker_type":  "Shape",
		"shape_radius": radius,
		"shape_angle":  angle,
		"shape_sides":  sides,
	}
	var result = tool.api_place_shape_merge(marker_data)
	if LOGGER:
		var absorbed = result.get("absorbed_marker_ids", [])
		LOGGER.debug("API: place_shape_merge at %s — absorbed %d markers" % [str(position), absorbed.size()])
	return result

## Places a Shape marker in Conforming mode.
## The new marker is placed with its original outline; every existing Shape
## marker that overlaps is dented to accommodate the new one
## (Difference applied to existing markers only).
##
## Returns a Dictionary on success:
##   {
##     "marker_id":        int,              — id of the newly placed marker
##     "marker_polygon":   Array[Vector2],   — final outline of the new marker
##     "affected_markers": Array — one entry per dented existing marker:
##       {
##         "marker_id":   int,
##         "new_polygon": Array[Vector2],
##       }
##   }
## "marker_id" is -1 on failure (map not loaded).
##
## Parameters:
##   position — world-space Vector2 centre
##   radius   — circumradius in grid cells (default 1.0)
##   angle    — rotation in degrees (default 0.0)
##   sides    — number of polygon sides (default 6)
##   color    — marker color (default active color)
func place_shape_conforming(position: Vector2, radius: float = 1.0,
		angle: float = 0.0, sides: int = 6, color = null) -> Dictionary:
	if not _has_tool():
		return {"marker_id": -1, "marker_polygon": [], "affected_markers": []}
	var tool = _tool()
	var marker_id = tool.next_id
	var marker_data = {
		"position":     position,
		"marker_type":  "Shape",
		"color":        color if color != null else tool.active_color,
		"id":           marker_id,
		"shape_radius": radius,
		"shape_angle":  angle,
		"shape_sides":  sides,
	}
	var result = tool.api_place_shape_conforming(marker_data)
	if LOGGER:
		var n = result.get("affected_markers", []).size()
		LOGGER.debug("API: place_shape_conforming — id=%d dented %d markers" % [marker_id, n])
	return result

## Places a Shape marker in Wrapping mode.
## The new marker is placed but its own outline is dented wherever it overlaps
## existing Shape markers (Difference applied to the new shape only; existing
## markers are left unchanged).
##
## Returns a Dictionary on success:
##   {
##     "marker_id":        int,            — id of the newly placed (dented) marker
##     "marker_polygon":   Array[Vector2], — final outline of the new marker after denting
##     "affected_markers": Array — one entry per marker that caused a dent:
##       {
##         "marker_id":   int,
##         "new_polygon": Array[Vector2],  — polygon of that marker (unchanged)
##       }
##   }
## "marker_id" is -1 on failure (map not loaded).
##
## Parameters:
##   position — world-space Vector2 centre
##   radius   — circumradius in grid cells (default 1.0)
##   angle    — rotation in degrees (default 0.0)
##   sides    — number of polygon sides (default 6)
##   color    — marker color (default active color)
func place_shape_wrapping(position: Vector2, radius: float = 1.0,
		angle: float = 0.0, sides: int = 6, color = null) -> Dictionary:
	if not _has_tool():
		return {"marker_id": -1, "marker_polygon": [], "affected_markers": []}
	var tool = _tool()
	var marker_id = tool.next_id
	var marker_data = {
		"position":     position,
		"marker_type":  "Shape",
		"color":        color if color != null else tool.active_color,
		"id":           marker_id,
		"shape_radius": radius,
		"shape_angle":  angle,
		"shape_sides":  sides,
	}
	var result = tool.api_place_shape_wrapping(marker_data)
	if LOGGER:
		LOGGER.debug("API: place_shape_wrapping — id=%d verts=%d affected=%d" % [
			marker_id,
			result.get("marker_polygon", []).size(),
			result.get("affected_markers", []).size()])
	return result

## Applies a Difference operation using a virtual shape at [position].
## No new marker is created — a hole is punched into every overlapping
## existing Shape marker's outline.
##
## Returns a Dictionary:
##   {
##     "affected_markers": Array — one entry per modified marker:
##       {
##         "marker_id":   int,
##         "new_polygon": Array[Vector2],
##       }
##   }
## Returns {} on internal failure.
## Returns {"affected_markers":[]} when no existing Shape overlaps [position].
##
## Parameters:
##   position — world-space Vector2 centre of the virtual cutter shape
##   radius   — circumradius in grid cells (default 1.0)
##   angle    — rotation in degrees (default 0.0)
##   sides    — number of polygon sides (default 6)
func apply_shape_difference(position: Vector2, radius: float = 1.0,
		angle: float = 0.0, sides: int = 6) -> Dictionary:
	if not _has_tool():
		return {}
	var tool = _tool()
	var marker_data = {
		"position":     position,
		"marker_type":  "Shape",
		"shape_radius": radius,
		"shape_angle":  angle,
		"shape_sides":  sides,
	}
	var result = tool.api_apply_shape_difference(marker_data)
	if LOGGER:
		var n = result.get("affected_markers", []).size()
		LOGGER.debug("API: apply_shape_difference — affected %d markers at %s" % [n, str(position)])
	return result

# ============================================================================
# MARKER DELETION
# ============================================================================

## Deletes a marker by its integer id.
## Returns true if the marker was found and deleted, false otherwise.
func delete_marker(marker_id: int) -> bool:
	if not _has_tool():
		return false
	var result = _tool().api_delete_marker_by_id(marker_id)
	if not result and LOGGER:
		LOGGER.warn("API: delete_marker — id %d not found" % [marker_id])
	return result

## Deletes all markers on the map. Supports undo.
func delete_all_markers() -> void:
	if not _has_tool():
		return
	_tool().delete_all_markers()
	if LOGGER:
		LOGGER.debug("API: All markers deleted")

# ============================================================================
# MARKER QUERIES
# ============================================================================

## Returns an Array of Dictionaries, one per marker.
## Each dict has the same format as GuideMarker.Save():
##   { id, position, marker_type, color, show_coordinates, ... }
## Note: position is returned as Vector2 (not serialized array).
func get_markers() -> Array:
	if not _has_tool():
		return []
	var result = []
	for marker in _tool().markers:
		result.append(_marker_save_with_pos(marker))
	return result

## Returns a single marker Dictionary by id, or null if not found.
## Dict format is the same as for get_markers().
func get_marker(marker_id: int):
	if not _has_tool():
		return null
	var tool = _tool()
	if not tool.markers_lookup.has(marker_id):
		return null
	return _marker_save_with_pos(tool.markers_lookup[marker_id])

## Returns the total number of markers currently on the map.
func get_marker_count() -> int:
	if not _has_tool():
		return 0
	return _tool().markers.size()

## Finds the nearest marker within [radius] world units of [coords].
## Searches by marker.position.
## Returns a Dictionary (same format as get_marker, with an extra "distance" key),
## or null if no marker exists within the given radius.
## Parameters:
##   coords — world-space Vector2 to search around
##   radius — search radius in world units (default 100.0)
func find_nearest_marker(coords: Vector2, radius: float = 100.0):
	if not _has_tool():
		return null
	var nearest_marker = null
	var nearest_dist = radius
	for marker in _tool().markers:
		var dist = marker.position.distance_to(coords)
		if dist <= nearest_dist:
			nearest_dist = dist
			nearest_marker = marker
	if nearest_marker == null:
		if LOGGER:
			LOGGER.debug("API: find_nearest_marker — nothing found within radius %.1f of %s" % [radius, str(coords)])
		return null
	var d = _marker_save_with_pos(nearest_marker)
	d["distance"] = nearest_dist
	if LOGGER:
		LOGGER.debug("API: find_nearest_marker — id=%d type=%s dist=%.3f" % [nearest_marker.id, nearest_marker.marker_type, nearest_dist])
	return d

## Finds the nearest marker by checking BOTH the marker's position and its drawn
## geometry (line segments, shape edges/circle circumference, path segments, arrow shaft).
## For each marker the minimum distance across the position and all geometry pieces
## is computed. Returns the marker with the smallest such distance within [radius].
##
## Returns a Dictionary on success:
##   { "point":    Vector2       — actual closest point on the marker's geometry,
##     "vertex":   Vector2|null  — nearest vertex of the marker (only for Shape/poly
##                                  and Path; null for Line),
##     "distance": float         — distance from [coords] to [point],
##     + all keys from marker.Save(), plus "position" as Vector2 }
## Returns null if no marker geometry is found within the given radius.
##
## Parameters:
##   coords — world-space Vector2 to search around
##   radius — search radius in world units (default 100.0)
func find_nearest_marker_by_geometry(coords: Vector2, radius: float = 100.0):
	return _nearest_marker_query(coords, radius, false)

## Same selection rules without per-query diagnostics, for hover consumers.
func find_nearest_marker_by_geometry_quiet(coords: Vector2, radius: float = 100.0):
	return _nearest_marker_query(coords, radius, true)

func _nearest_marker_query(coords: Vector2, radius: float, quiet: bool):
	if quiet and _tool() == null:
		return null
	var hit = _find_nearest_geometry(coords, radius, true)
	if hit == null:
		if LOGGER and not quiet:
			LOGGER.debug("API: find_nearest_marker_by_geometry — nothing found within radius %.1f of %s" % [radius, str(coords)])
		return null
	var nearest_marker = hit.marker
	var nearest_point = hit.point
	var nearest_dist = hit.distance
	var nearest_vertex = null
	if nearest_marker.marker_type == "Shape":
		var vertices = []
		for prim in nearest_marker.get_primitives():
			if prim.type == "seg" and not vertices.has(prim.a):
				vertices.append(prim.a)
		nearest_vertex = GeometryUtils.nearest_polygon_vertex(coords, vertices)
	elif nearest_marker.marker_type == "Path" and nearest_marker.marker_points.size() >= 2:
		nearest_vertex = GeometryUtils.nearest_polygon_vertex(coords, nearest_marker.marker_points)
	var d = _marker_save_with_pos(nearest_marker)
	d["point"] = nearest_point
	d["vertex"] = nearest_vertex
	d["distance"] = nearest_dist
	if LOGGER and not quiet:
		LOGGER.debug("API: find_nearest_marker_by_geometry — id=%d type=%s point=%s vertex=%s dist=%.3f" % [nearest_marker.id, nearest_marker.marker_type, str(nearest_point), str(nearest_vertex), nearest_dist])
	return d

# Anchor inclusion and tie order are part of the two public query contracts.
func _find_nearest_geometry(coords: Vector2, radius: float, include_anchor: bool):
	if not _has_tool():
		return null
	return _tool().find_nearest_geometry(coords, radius, include_anchor)

## Finds the nearest intersection point between an infinite line and any marker
## geometry within [radius] world units of [coords].
##
## The line is defined by two world-space points and is treated as infinite
## in both directions. Only intersection points that land within [radius] of
## [coords] are considered. The nearest such point to [coords] is returned.
## Line-type markers are always tested (their segments span the whole map);
## Shape/Path candidates are filtered by actual geometry distance to [coords].
##
## Returns a Dictionary on success:
##   { "point":       Vector2  — world-space intersection point,
##     "distance":    float    — distance from [coords] to the intersection,
##     "on_positive": bool     — true if the hit is in the line_from→line_to direction,
##     "marker_id":   int,
##     "marker_type": String,
##     + all keys from marker.Save() }
## Returns null if no intersection was found.
##
## Parameters:
##   line_from — first point defining the infinite line
##   line_to   — second point defining the infinite line
##   coords    — world-space Vector2 centre of the search area
##   radius    — search radius in world units (default 100.0)
func find_line_intersection(line_from: Vector2, line_to: Vector2, coords: Vector2, radius: float = 100.0):
	if not _has_tool():
		return null
	var delta = line_to - line_from
	if delta.length_squared() < 1e-10:
		if LOGGER:
			LOGGER.warn("API: find_line_intersection — line_from and line_to are identical")
		return null
	var line_dir = delta.normalized()
	var tool = _tool()

	var ctx = _get_map_context(tool)
	var map_rect  = ctx[0]
	var cell_size = ctx[1]

	var best_point = null
	var best_dist  = radius
	var best_marker = null

	for marker in tool.markers:
		var candidates = []   # Vector2 intersection points to test

		match marker.marker_type:
			"Line":
				# Always test – drawn segments span the whole map
				var draw_data = marker.get_draw_data(map_rect, cell_size)
				if draw_data.has("segments"):
					for seg in draw_data["segments"]:
						var pt = GeometryUtils.line_intersect_segment(line_from, line_dir, seg[0], seg[1])
						if pt != null:
							candidates.append(pt)

			"Shape":
				var draw_data = marker.get_draw_data(map_rect, cell_size)
				if draw_data.has("primitives"):
					for prim in draw_data["primitives"]:
						if prim.type == "seg":
							var pt = GeometryUtils.line_intersect_segment(line_from, line_dir, prim.a, prim.b)
							if pt != null:
								candidates.append(pt)

			"Path":
				var pts = marker.marker_points
				if pts.size() >= 2:
					var edge_count = pts.size() - 1
					if marker.path_closed:
						edge_count = pts.size()
					for i in range(edge_count):
						var pt = GeometryUtils.line_intersect_segment(line_from, line_dir, pts[i], pts[(i + 1) % pts.size()])
						if pt != null:
							candidates.append(pt)

		# Keep only candidates within radius of coords; pick nearest to coords
		for pt in candidates:
			var dist = coords.distance_to(pt)
			if dist <= best_dist:
				best_dist   = dist
				best_point  = pt
				best_marker = marker

	if best_marker == null:
		if LOGGER:
			LOGGER.debug("API: find_line_intersection — no intersection found within radius %.1f of %s" % [radius, str(coords)])
		return null

	var result = _marker_save_with_pos(best_marker)
	result["point"]       = best_point
	result["distance"]    = best_dist
	result["on_positive"] = (best_point - line_from).dot(line_dir) >= 0.0
	result["marker_id"]   = best_marker.id
	result["marker_type"] = best_marker.marker_type
	if LOGGER:
		LOGGER.debug("API: find_line_intersection — id=%d type=%s point=%s dist=%.3f" % [
			best_marker.id, best_marker.marker_type, str(best_point), best_dist])
	return result

## Finds the nearest point on any marker's drawn geometry within [radius] world
## units of [coords].
##
## Unlike find_nearest_marker_by_geometry (which returns the marker with the
## closest geometry), this method returns the actual closest geometric point
## itself — the exact spot on the line/edge/circumference/path/shaft that is
## nearest to [coords].
##
## Returns a Dictionary on success (same format as find_line_intersection):
##   { "point":       Vector2  — world-space closest point on the geometry,
##     "distance":    float    — distance from [coords] to that point,
##     "marker_id":   int,
##     "marker_type": String,
##     + all keys from marker.Save() }
## Returns null if no marker geometry is found within the given radius.
##
## Parameters:
##   coords — world-space Vector2 origin of the search
##   radius — search radius in world units (default 100.0)
func find_nearest_geometry_point(coords: Vector2, radius: float = 100.0):
	var hit = _find_nearest_geometry(coords, radius, false)
	if hit == null:
		if LOGGER:
			LOGGER.debug("API: find_nearest_geometry_point — nothing found within radius %.1f of %s" % [radius, str(coords)])
		return null

	var best_marker = hit.marker
	var best_point = hit.point
	var best_dist = hit.distance
	var result = _marker_save_with_pos(best_marker)
	result["point"]       = best_point
	result["distance"]    = best_dist
	result["marker_id"]   = best_marker.id
	result["marker_type"] = best_marker.marker_type
	if LOGGER:
		LOGGER.debug("API: find_nearest_geometry_point — id=%d type=%s point=%s dist=%.3f" % [
			best_marker.id, best_marker.marker_type, str(best_point), best_dist])
	return result

# ============================================================================
# OVERLAY SETTINGS
# ============================================================================

## Enables or disables the proximity cross-guide overlay.
func set_cross_guides(enabled: bool) -> void:
	_mod._on_cross_guides_toggled(enabled)

## Enables or disables the permanent vertical center line.
func set_permanent_vertical(enabled: bool) -> void:
	_mod._on_perm_vertical_toggled(enabled)

## Enables or disables the permanent horizontal center line.
func set_permanent_horizontal(enabled: bool) -> void:
	_mod._on_perm_horizontal_toggled(enabled)

## Legacy setter: changes both permanent-guide and new-marker coordinate labels.
func set_show_coordinates(enabled: bool) -> void:
	# Legacy combined setter: permanent labels and new-marker labels.
	_mod._on_perm_coordinates_toggled(enabled)
	if _has_tool():
		_tool().set_show_coordinates(enabled)

## Sets only permanent-guide coordinate labels.
func set_permanent_coordinates(enabled: bool) -> void:
	_mod._on_perm_coordinates_toggled(enabled)

## Sets only coordinate labels on new Line markers.
func set_marker_coordinates(enabled: bool) -> void:
	if _has_tool():
		_tool().set_show_coordinates(enabled)

## Shows or hides all placed markers; synchronizes the tool checkbox.
func set_markers_visible(enabled: bool) -> void:
	_mod._on_markers_visible_toggled(enabled)

func get_markers_visible() -> bool:
	return _mod.markers_visible

## Sets the global opacity for all placed markers (0.0 = fully transparent, 1.0 = fully opaque).
## Sets global marker opacity in [0, 1]. Non-finite inputs are ignored.
func set_markers_opacity(value: float) -> void:
	_mod._on_markers_opacity_changed(value)

func get_markers_opacity() -> float:
	return _mod.markers_opacity

## Returns a snapshot of all current overlay/display settings.
## Dict keys: "cross_guides", "perm_vertical", "perm_horizontal",
##            "show_coordinates", "markers_visible", "markers_opacity"
## show_coordinates is the legacy permanent-guide flag; marker_coordinates is
## the independent flag for labels on new Line markers.
func get_settings() -> Dictionary:
	return {
		"cross_guides": _mod.cross_guides_enabled,
		"perm_vertical": _mod.perm_vertical_enabled,
		"perm_horizontal": _mod.perm_horizontal_enabled,
		"show_coordinates": _mod.show_coordinates_enabled, # Legacy permanent-label key
		"marker_coordinates": _tool().show_coordinates if _tool() else false,
		"markers_visible": _mod.markers_visible,
		"markers_opacity": _mod.markers_opacity,
	}

# ============================================================================
# TOOL CONTROL
# ============================================================================

## Activates the GuidesLines tool in Dungeondraft's toolset.
func activate_tool() -> void:
	if _mod.Global.Editor and _mod.Global.Editor.Toolset:
		_mod.Global.Editor.Toolset.Quickswitch("GuidesLinesTool")
		if LOGGER:
			LOGGER.debug("API: Tool activated")

## Returns true if the GuidesLines tool is currently the active tool.
func is_tool_active() -> bool:
	if not _mod.Global.Editor:
		return false
	return _mod.Global.Editor.ActiveToolName == "GuidesLinesTool"

## Returns true when the GuidesLines tool has been created and the API is ready
## to accept marker placement/deletion calls.
## This becomes true after a map is loaded and GuidesLines' update() has run.
func is_ready() -> bool:
	return _mod.guides_tool != null

## Returns the active GuidesLines marker type ("Line", "Shape", "Path", "Fill", "Template"),
## or "" if the tool is not ready.
func get_marker_type() -> String:
	if not _has_tool():
		return ""
	return _tool().active_marker_type

## Switches the active GuidesLines marker type ("Line", "Shape", "Path", "Fill", "Template").
## Returns true on success.
func set_marker_type(marker_type: String) -> bool:
	if not _has_tool():
		return false
	var tool = _tool()
	if not marker_type in [tool.MARKER_TYPE_LINE, tool.MARKER_TYPE_SHAPE, tool.MARKER_TYPE_PATH, tool.MARKER_TYPE_FILL, tool.MARKER_TYPE_TEMPLATE]:
		return false
	tool.set_marker_type(marker_type)
	return true

## Returns the active tool action mode ("place", "move", or "delete").
func get_action_mode() -> String:
	if not _has_tool():
		return "place"
	var t = _tool()
	if t.delete_mode: return "delete"
	if t.move_mode: return "move"
	return "place"

## Switches the active tool action mode ("place", "move", or "delete").
## Returns true on success.
func set_action_mode(mode: String) -> bool:
	if not _has_tool():
		return false
	if not mode in ["place", "move", "delete"]:
		return false
	var t = _tool()
	if mode == "place":
		if t.move_mode: t.set_move_mode(false)
		if t.delete_mode: t.set_delete_mode(false)
	elif mode == "move":
		t.set_move_mode(true)
	elif mode == "delete":
		t.set_delete_mode(true)
	return true

## Switches the active shape overlap mode ("normal", "merge", "conforming", "wrapping", "difference", "cut").
## Returns true on success.
func set_overlap_mode(mode: String) -> bool:
	if not _has_tool():
		return false
	if not mode in ["normal", "merge", "conforming", "wrapping", "difference", "cut"]:
		return false
	_tool().set_shape_mode(mode)
	return true

## Returns the active shape overlap mode string.
func get_overlap_mode() -> String:
	if not _has_tool():
		return "normal"
	var t = _tool()
	if t.merge_shapes: return "merge"
	if t.conforming_mode: return "conforming"
	if t.wrapping_mode: return "wrapping"
	if t.difference_mode: return "difference"
	if t.cut_mode: return "cut"
	return "normal"

# ============================================================================
# FLOATING TOP BAR CONTROL (EXTERNAL TOOL INTEGRATION)
# ============================================================================

## Acquires external control of GuidesLines' floating top-center panels while
## GuidesLinesTool itself is not active.
##
## Supported config keys (all optional):
##   "disabled_marker_types"        : Array[String] (e.g. ["Line", "Path"])
##   "hidden_marker_types"          : Array[String] (hides specific type buttons)
##   "disable_action_modes"         : bool (disables all Place / Move / Delete buttons)
##   "disabled_action_modes"        : Array[String] (e.g. ["move", "delete"])
##   "hidden_action_modes"          : Array[String] (hides specific action buttons)
##   "disabled_overlap_modes"       : Array[String] (e.g. ["cut"])
##   "hidden_overlap_modes"         : Array[String] (hides specific overlap buttons)
##   "hidden_sections"              : Array[String] ("marker_types", "action_modes", "overlap", "settings")
##   "disable_template_capture"     : bool (disables Add Template / Create Group)
##   "enable_distortion"            : bool (show Distortion controls for the external owner)
##   "hide_path_arrow"              : bool (hide Arrow controls and omit arrowheads in resolved previews)
##   "overlap_enabled_marker_types" : Array[String] (e.g. ["Shape", "Template"])
##   "marker_type_tooltips"         : Dictionary { marker_type: String } (restored on release)
##   "custom_settings_panels"       : Dictionary { marker_type: Control }
##
## Caller retains ownership of any custom Control nodes; GuidesLines detaches
## them without freeing on release_top_bar() or panel teardown.
func acquire_top_bar(owner_id: String, config: Dictionary = {}) -> bool:
	if not _has_tool() or not _tool().ui:
		return false
	return _tool().ui.acquire_top_bar(owner_id, config)

## Updates the active top-bar configuration for [owner_id].
func update_top_bar(owner_id: String, config: Dictionary) -> bool:
	if not _has_tool() or not _tool().ui:
		return false
	return _tool().ui.update_top_bar(owner_id, config)

## Releases external control of the top bar if currently owned by [owner_id].
func release_top_bar(owner_id: String) -> bool:
	if _tool() == null or _tool().ui == null:
		return false
	return _tool().ui.release_top_bar(owner_id)

## Returns the current external top-bar owner_id, or "" if unowned.
func get_top_bar_owner() -> String:
	if _tool() == null or _tool().ui == null:
		return ""
	return _tool().ui.get_top_bar_owner()

## Returns true if the mouse cursor is currently over GuidesLines' floating top bar.
func is_mouse_over_top_bar() -> bool:
	if _tool() == null or _tool().ui == null:
		return false
	return _tool().ui.is_mouse_over_floating_ui()

# ============================================================================
# MARKER CONTEXT MENU (EXTERNAL TOOL INTEGRATION)
# ============================================================================

## Opens GuidesLines' marker context menu at [screen_position] for the nearest
## marker within [options.radius] (default 20.0) of [world_position].
##
## Supported options keys (all optional):
##   "radius"               : float (default 20.0)
##   "allowed_marker_types" : Array[String] (e.g. ["Shape", "Path"])
##   "actions"              : Array[String] subset of ["move", "duplicate",
##                            "pick_settings", "apply_color", "save_template", "delete"]
##   "disabled_actions"     : Array[String]
##   "custom_items"         : Array[{ "id": String, "label": String, "disabled": bool }]
##   "ignore_visibility"    : bool (default false — respects markers_visible)
##
## Note: "move" and "duplicate" require GuidesLinesTool to be active and are
## disabled when opened externally. Selecting any item emits context_menu_action.
## Returns true if a matching marker was found and the popup was opened.
func open_marker_context_menu(world_position: Vector2, screen_position: Vector2, options: Dictionary = {}) -> bool:
	if not _has_tool():
		return false
	if not bool(options.get("ignore_visibility", false)) and not _mod.markers_visible:
		return false
	var tool = _tool()
	if not is_instance_valid(tool.overlay) or not is_instance_valid(tool.overlay.context_menu):
		return false
	var radius = float(options.get("radius", 20.0))
	if is_nan(radius) or is_inf(radius) or radius <= 0.0:
		radius = 20.0
	var marker = tool.find_marker_at(world_position, radius)
	if marker == null:
		return false
	var allowed = options.get("allowed_marker_types", [])
	if allowed is Array and not allowed.empty() and not (marker.marker_type in allowed):
		return false
	tool.overlay.context_menu.open_at(marker, world_position, screen_position, options, not tool.is_enabled)
	return true

## Closes any open marker context menu immediately.
func close_marker_context_menu() -> void:
	if _tool() != null and is_instance_valid(_tool().overlay) and is_instance_valid(_tool().overlay.context_menu):
		_tool().overlay.context_menu.cancel()

## Returns true if the marker context menu popup is currently open.
func is_marker_context_menu_open() -> bool:
	if _tool() == null or not is_instance_valid(_tool().overlay) or not is_instance_valid(_tool().overlay.context_menu):
		return false
	var popup = _tool().overlay.context_menu.popup
	return is_instance_valid(popup) and popup.visible

## Adjusts the active Line, Shape, spiral Path, or Template placement parameter as if scrolling
## the mouse wheel in GuidesLines (direction: +1 / -1; alt_held: true for Radius/Side
## or Template Scale, false for Angle / Template Rotation). Updates top-bar UI.
func adjust_placement_with_wheel(direction: int, alt_held: bool) -> bool:
	if not _has_tool() or direction == 0:
		return false
	var tool = _tool()
	if tool.active_marker_type == tool.MARKER_TYPE_LINE:
		tool.adjust_angle_with_wheel(direction)
		return true
	if tool.active_marker_type == tool.MARKER_TYPE_SHAPE or tool.is_spiral_active():
		if alt_held:
			tool.adjust_shape_radius_with_wheel(direction)
		else:
			tool.adjust_shape_angle_with_wheel(direction)
		return true
	if tool.active_marker_type == tool.MARKER_TYPE_TEMPLATE and not tool.template_capture_mode:
		if tool.active_template_index < 0 or tool.active_template_index >= tool.templates.size():
			return false
		if alt_held:
			var next_scale = clamp(stepify(tool.template_scale + direction * 0.1, 0.01), 0.1, 100.0)
			tool.set_group_transform(next_scale, false)
		else:
			tool.adjust_template_rotation_with_wheel(direction)
		return true
	return false

# ============================================================================
# INTERNAL NOTIFICATION METHODS
# Called by GuidesLinesTool to propagate user actions to API signals
# ============================================================================

func _notify_marker_placed(marker_id: int, position: Vector2) -> void:
	emit_signal("marker_placed", marker_id, position)

func _notify_marker_deleted(marker_id: int) -> void:
	emit_signal("marker_deleted", marker_id)

func _notify_all_markers_deleted() -> void:
	emit_signal("all_markers_deleted")

func _notify_marker_type_changed(marker_type: String) -> void:
	emit_signal("marker_type_changed", marker_type)

func _notify_action_mode_changed(mode: String) -> void:
	emit_signal("action_mode_changed", mode)

func _notify_overlap_mode_changed(mode: String) -> void:
	emit_signal("overlap_mode_changed", mode)

func _notify_top_bar_owner_changed(owner_id: String) -> void:
	emit_signal("top_bar_owner_changed", owner_id)

func _notify_context_menu_action(action_id: String, marker: Dictionary, world_position: Vector2) -> void:
	emit_signal("context_menu_action", action_id, marker, world_position)

# ============================================================================
# FILL POLYGON QUERIES
# ============================================================================

## Changes after marker mutations (including undo/redo), map load or grid changes.
## This token is local to this API instance; consumers must also track API/world identity.
func get_geometry_revision() -> int:
	if _tool() == null:
		return -1
	var cell_size = _tool()._get_grid_cell_size()
	if cell_size != _geometry_cell_size:
		if _geometry_cell_size != null:
			_tool().invalidate_geometry()
		_geometry_cell_size = cell_size
	return _tool().geometry_revision


## Computes the fill polygon that would be produced if the user clicked at
## [coords] in Fill mode.  Uses the same logic as GuidesLinesFill:
##   - ONE shape contains coords  →  exclusive fill (primary minus overlaps)
##   - MULTIPLE shapes contain coords  →  intersection fill (A ∩ B ∩ C …),
##     minus overlapping shapes that do not contain coords (including inner holes)
##
## Returns a Dictionary on success:
##   { "polygon":    Array[Vector2]  — world-space polygon vertices,
##     "marker_ids": Array[int]      — ids of all Shape markers that contributed,
##     "fill_type":  String          — "exclusive" or "intersection" }
## Returns null if coords is not inside any Shape marker.
## Successful results also include source_polygons (containing Shape outline snapshots).
##
## Parameters:
##   coords — world-space Vector2 click position
func compute_fill_polygon(coords: Vector2):
	return _fill_polygon_query(coords, false)

## Same polygon and source outlines, without per-query diagnostics or map mutations.
func compute_fill_polygon_quiet(coords: Vector2):
	return _fill_polygon_query(coords, true)

## Cheap target query for hover. Only a new boolean component runs clipping.
## Passing the current zone_hash returns only that hash when the target is unchanged.
## Otherwise returns {zone_hash, kind: "Fill"|"Path", fill|marker: snapshot}.
## An empty zone_hash means no target. Clicks must use the normal, uncached queries.
func get_build_preview_target(coords: Vector2, outline: bool = false, known_zone_hash: String = "") -> Dictionary:
	if _tool() == null or is_nan(coords.x) or is_inf(coords.x) or is_nan(coords.y) or is_inf(coords.y):
		return {"zone_hash": ""}
	var revision = get_geometry_revision()
	if revision != _preview_revision:
		_preview_regions.clear()
		_preview_revision = revision
	var tool = _tool()
	var cell_size = tool._get_grid_cell_size()
	if cell_size == null or tool._fill_handler == null:
		return {"zone_hash": ""}
	var marker = null
	if outline:
		var nearest_hit = _find_nearest_geometry(coords, 100.0, true)
		if nearest_hit != null and nearest_hit.marker.marker_type == "Path":
			marker = nearest_hit.marker
	var hits = [] if marker != null else tool._fill_handler._collect_hit_markers(coords, cell_size)
	if marker == null and hits.empty():
		return {"zone_hash": ""}
	if marker == null:
		var zone = tool._regions_cache.resolve(tool, coords, hits)
		return {"zone_hash": ""} if zone == null else _preview_reply(zone, known_zone_hash)
	var signature = "Path:%d" % marker.id
	for i in range(_preview_regions.size()):
		var entry = _preview_regions[i]
		if entry.signature != signature: continue
		_preview_regions.remove(i)
		_preview_regions.append(entry)
		return _preview_reply(entry.value, known_zone_hash)
	var key = var2bytes([marker.id, marker.marker_points, marker.path_closed]).hex_encode().sha256_text()
	var value = {"kind": "Path", "marker": _marker_save_with_pos(marker), "zone_hash": key}
	if _preview_regions.size() >= PREVIEW_CACHE_LIMIT:
		_preview_regions.pop_front()
	_preview_regions.append({"signature": signature, "value": value})
	return _preview_reply(value, known_zone_hash)

func _preview_reply(value: Dictionary, known_zone_hash: String) -> Dictionary:
	return {"zone_hash": value.zone_hash} if value.zone_hash == known_zone_hash else value.duplicate(true)

func _fill_polygon_query(coords: Vector2, quiet: bool):
	if quiet and _tool() == null:
		return null
	if not _has_tool():
		return null
	var tool = _tool()

	var cell_size = tool._get_grid_cell_size()
	if cell_size == null:
		if LOGGER and not quiet:
			LOGGER.warn("API: compute_fill_polygon — cell_size unavailable (map not loaded?)")
		return null

	if tool._fill_handler == null:
		if LOGGER and not quiet:
			LOGGER.warn("API: compute_fill_polygon — fill handler not ready")
		return null

	var hit_entries = tool._fill_handler._collect_hit_markers(coords, cell_size)
	if hit_entries.empty():
		if LOGGER and not quiet:
			LOGGER.debug("API: compute_fill_polygon — no Shape marker hit at %s" % str(coords))
		return null
	return _fill_polygon_result(coords, hit_entries, quiet)

func _fill_polygon_result(coords: Vector2, hit_entries: Array, quiet: bool):
	var tool = _tool()
	# Normal click queries validate fresh geometry; quiet hover queries reuse verified source fingerprints.
	var zone = tool._regions_cache.resolve(tool, coords, hit_entries, quiet, not quiet)
	return null if zone == null else zone.fill.duplicate(true)

## Returns the current polygon vertices of a Shape marker by [marker_id].
## The polygon reflects the marker's actual current outline — including any
## Clip / Cut / Difference / Merge modifications that have been applied.
##
## Returns a Dictionary on success:
##   { "polygon":     Array[Vector2]  — world-space polygon vertices (closed loop),
##     "marker_id":   int,
##     "marker_type": String }
## Returns null if the marker is not found or is not a Shape marker.
##
## Parameters:
##   marker_id — integer id of the Shape marker
func get_shape_polygon(marker_id: int):
	if not _has_tool():
		return null
	var tool = _tool()

	if not tool.markers_lookup.has(marker_id):
		if LOGGER:
			LOGGER.warn("API: get_shape_polygon — marker id %d not found" % marker_id)
		return null

	var marker = tool.markers_lookup[marker_id]
	if marker.marker_type != "Shape":
		if LOGGER:
			LOGGER.warn("API: get_shape_polygon — marker id %d is type '%s', not Shape" % [
				marker_id, marker.marker_type])
		return null

	var cell_size = tool._get_grid_cell_size()
	if cell_size == null:
		if LOGGER:
			LOGGER.warn("API: get_shape_polygon — cell_size unavailable (map not loaded?)")
		return null

	var desc = tool._get_shape_descriptor(marker, cell_size)
	if desc.empty():
		if LOGGER:
			LOGGER.warn("API: get_shape_polygon — could not build descriptor for marker id %d" % marker_id)
		return null

	if LOGGER:
		LOGGER.debug("API: get_shape_polygon — id=%d verts=%d" % [marker_id, desc.points.size()])

	return {
		"polygon":     desc.points,
		"marker_id":   marker_id,
		"marker_type": marker.marker_type,
	}

# ============================================================================
# TOOL STATE & PREVIEW
# ============================================================================

## Independent map-scoped template snapshots; IDs are stable until deletion/map change.
func get_templates() -> Array:
	return _tool().templates.duplicate(true) if _has_tool() else []

func select_template(template_id: int) -> bool:
	if not _has_tool(): return false
	for index in range(_tool().templates.size()):
		if _tool().templates[index].id == template_id:
			_tool().set_marker_type(_tool().MARKER_TYPE_TEMPLATE)
			_tool().select_template(index)
			if _tool().ui: _tool().ui.rebuild_template_list()
			return true
	return false

## Absolute sidebar transform: degrees and uniform multiplier (1 = 100%).
func set_template_transform(rotation: float, scale: float = 1.0) -> bool:
	if not _has_tool() or not Persistence._number(rotation) or not Persistence._number(scale) or scale < 0.01 or scale > 100:
		return false
	var tool = _tool()
	if tool.active_template_index < 0 or tool.active_template_index >= tool.templates.size(): return false
	tool.template_scale = scale
	tool.set_group_transform(rotation, true)
	return true

## With template_id=-1 use the selected template and its sidebar transform.
## Explicit IDs start at rotation 0 / scale 1. Offsets compose with that base.
## Returns world-space marker snapshots without IDs, or [] on failure; no snapping,
## state changes, placement or history. Shapes expose polygon; Paths/Lines expose
## outline_points and closed. Line outlines are clipped to the current map.
## Opt in to the current Distortion settings with use_distortion. The active tab
## does not affect the effect. The default preserves the saved contour.
func get_template_markers(coords: Vector2, template_id: int = -1, rotation_offset: float = 0.0, scale_factor: float = 1.0, use_distortion: bool = false) -> Array:
	if not _has_tool() or not Persistence._number(rotation_offset) or not Persistence._number(scale_factor): return []
	var tool = _tool()
	if not tool.GuideMarkerClass: return []
	var index = tool.active_template_index
	var rotation = tool.template_rotation_offset + rotation_offset
	var scale = tool.template_scale * scale_factor
	if template_id != -1:
		index = -1
		rotation = rotation_offset
		scale = scale_factor
		for i in range(tool.templates.size()):
			if tool.templates[i].id == template_id: index = i
	var batch = tool.build_template_markers(coords, index, rotation, scale, use_distortion)
	var context = _get_map_context(tool)
	if context[0] == null or context[1] == null: return []
	for data in batch:
		_describe_marker(tool, data, context)
	return batch

func _describe_marker(t, data: Dictionary, context: Array) -> Dictionary:
	data.erase("id")
	match data.marker_type:
		"Shape":
			data["polygon"] = t._get_shape_descriptor_from_marker_data(data).get("points", [])
			if not data.has("shape_primitives"):
				data["shape_primitives"] = t.GeometryUtils.points_to_segs(data.polygon)
		"Path":
			data["outline_points"] = data.marker_points.duplicate()
			data["closed"] = data.get("path_closed", false)
		"Line":
			var marker = t.GuideMarkerClass.new(data.position, data.get("angle", 0.0), data.get("mirror", false))
			var segments = marker.get_draw_data(context[0], context[1]).get("segments", [])
			var points = []
			for segment in segments:
				if segment[0] == segment[1]: continue
				if points.empty(): points = [segment[0], segment[1]]
				elif segment[0] == points[0]: points.push_front(segment[1])
			data["outline_points"] = points
			data["closed"] = false
	return data

## Resolve the selected one-click guide with the current distortion seed. No map edit.
func get_active_marker_geometry(coords: Vector2, rotation_offset: float = 0.0, scale_factor: float = 1.0) -> Dictionary:
	if not _has_tool() or not _valid_geometry_transform(coords, rotation_offset, scale_factor): return {}
	var tool = _tool()
	if not tool.GuideMarkerClass: return {}
	var context = _get_map_context(tool)
	if context[0] == null or context[1] == null: return {}
	var kind = tool.active_marker_type
	if not kind in ["Shape", "Line", "Path"] or (kind == "Path" and not tool.is_spiral_active()): return {}
	var data = tool.build_active_marker_data(Vector2.ZERO)
	if data.empty(): return {}
	if not _transform_marker_geometry(data, coords, rotation_offset, scale_factor): return {}
	if not tool.apply_active_distortion(data) or _validated_marker_geometry(data).empty(): return {}
	return _describe_marker(tool, data, context)

## Resolve draft points in world space. Close as Shape applies only to a closed draft.
func get_path_marker_geometry(points: Array, closed: bool) -> Dictionary:
	if not _has_tool() or points.size() < (3 if closed else 2): return {}
	var tool = _tool()
	if tool.active_marker_type != "Path" or tool.is_spiral_active(): return {}
	for point in points:
		if not point is Vector2 or not Persistence._number(point.x) or not Persistence._number(point.y): return {}
	var valid = not (closed and tool.close_path_as_shape) or tool.GeometryUtils.valid_marker_ring(points)
	if tool.ui:
		tool.ui.set_path_shape_error("" if valid else "A Shape needs a simple closed outline with 3–1024 points.")
	if not valid: return {}
	var data = tool.placement.build_path_marker_data(points, closed)
	if not tool.apply_active_distortion(data) or _validated_marker_geometry(data).empty(): return {}
	return _describe_marker(tool, data, _get_map_context(tool))

## Transform a resolved snapshot about world zero, including its marker-local distortion.
func transform_marker_geometry(source: Dictionary, coords: Vector2, rotation: float, scale: float) -> Dictionary:
	if not _has_tool() or not _tool().GuideMarkerClass or not _valid_geometry_transform(coords, rotation, scale): return {}
	var context = _get_map_context(_tool())
	if context[0] == null or context[1] == null: return {}
	var data = _validated_marker_geometry(source)
	if data.empty(): return {}
	if not _transform_marker_geometry(data, coords, rotation, scale): return {}
	if _validated_marker_geometry(data).empty(): return {}
	return _describe_marker(_tool(), data, context)

func _valid_geometry_transform(coords: Vector2, rotation: float, scale: float) -> bool:
	return Persistence._number(coords.x) and Persistence._number(coords.y) and Persistence._number(rotation) and Persistence._number(scale) and scale > 0

func _transform_marker_geometry(data: Dictionary, coords: Vector2, rotation: float, scale: float) -> bool:
	for key in ["angle", "shape_angle", "shape_radius", "arrow_head_length"]:
		if data.has(key) and not Persistence._number(data[key]): return false
	var radians = deg2rad(fposmod(rotation, 360.0))
	data.position = coords + data.position.rotated(radians) * scale
	for key in ["angle", "shape_angle"]:
		if data.has(key): data[key] = fposmod(data[key] + rotation, 360.0)
	for key in ["shape_radius", "arrow_head_length"]:
		if data.has(key): data[key] *= scale
	if data.has("marker_points"):
		for i in range(data.marker_points.size()):
			data.marker_points[i] = coords + data.marker_points[i].rotated(radians) * scale
	for segment in data.get("shape_primitives", []):
		segment.a = coords + segment.a.rotated(radians) * scale
		segment.b = coords + segment.b.rotated(radians) * scale
	if data.get("marker_subtype") == "Spiral":
		for key in ["outer_radius", "inner_radius", "width"]:
			data.spiral_settings[key] *= scale
		data.spiral_settings.angle = fposmod(data.spiral_settings.angle + rotation, 360.0)
	if data.has("distortion"):
		for key in ["strength", "wavelength"]:
			data.distortion.settings[key] *= scale
		if data.distortion.has("wave_fit"):
			data.distortion.wave_fit.period *= scale
		for i in range(data.distortion.base.size()):
			var point = data.distortion.base[i]
			var transformed = Vector2(point[0], point[1]).rotated(radians) * scale
			data.distortion.base[i] = [transformed.x, transformed.y]
	return true

## Advance the shared Random preview after the owner commits a placement.
func commit_distortion_placement(owner_id: String) -> void:
	if _owns_external_top_bar(owner_id):
		_tool().advance_distortion_seed(true)

func _owns_external_top_bar(owner_id: String) -> bool:
	return _has_tool() and owner_id != "" and get_top_bar_owner() == owner_id and _tool().ui.is_external_top_bar_active()

## Add an already snapped point or resolve the draft for the owner to build.
## The draft survives invalid geometry and failed builds until the owner cancels it.
## Changing or releasing the owner, or activating GuidesLines, clears the draft.
func edit_external_path(owner_id: String, coords: Vector2, finish_open: bool = false) -> Dictionary:
	if not _owns_external_top_bar(owner_id) or not _valid_geometry_transform(coords, 0, 1): return {}
	var tool = _tool()
	if tool.active_marker_type != "Path" or tool.is_spiral_active(): return {}
	if finish_open and not tool.path_placement_active: return {}
	var points = tool.path_temp_points
	var closed = points.size() >= 3 and coords.distance_to(points[0]) < tool.placement.PATH_CLOSE_DISTANCE
	if closed or finish_open:
		return {"marker": get_path_marker_geometry(points, closed and not finish_open)}
	if points.empty() or points.back() != coords:
		points.append(coords)
	tool.path_placement_active = true
	tool.update_ui()
	return {"marker": {}}

func cancel_external_path(owner_id: String) -> bool:
	if not _owns_external_top_bar(owner_id) or not _tool().path_placement_active: return false
	_tool().placement.cancel_path_placement()
	return true

## Show the pending draft and return the resolved geometry only at the close target.
func preview_external_path(owner_id: String, coords: Vector2) -> Array:
	if not _owns_external_top_bar(owner_id) or not _valid_geometry_transform(coords, 0, 1): return []
	var tool = _tool()
	if tool.active_marker_type != "Path" or not tool.path_placement_active: return []
	var points = tool.path_temp_points.duplicate()
	var closed = points.size() >= 3 and coords.distance_to(points[0]) < tool.placement.PATH_CLOSE_DISTANCE
	if not closed and points.back() != coords: points.append(coords)
	var data = get_path_marker_geometry(points, closed)
	var batch = [] if data.empty() else [data]
	if not set_resolved_marker_preview(coords, batch): return []
	tool._api_preview["draft"] = points
	tool._api_preview["draft_closing"] = closed
	return batch if closed else []

## Queue an independent snapshot of resolved geometry and show its fitted Wave
## values. Returns false for invalid input, leaving the previous preview intact.
func set_resolved_marker_preview(coords: Vector2, batch: Array, draw_geometry: bool = true) -> bool:
	if not _has_tool() or not _valid_geometry_transform(coords, 0.0, 1.0): return false
	var snapshots = []
	for item in batch:
		if not item is Dictionary: return false
		# The renderer needs safe coordinates and fields, rather than a fresh topology check.
		var snapshot = _validated_marker_geometry(item, false)
		if snapshot.empty(): return false
		snapshots.append(snapshot)
	var tool = _tool()
	if tool.ui: tool.ui.set_distortion_wave_preview(snapshots)
	tool._api_preview.clear()
	if draw_geometry:
		if tool.ui and tool.ui.is_path_arrow_hidden():
			for snapshot in snapshots:
				if snapshot.has("path_end_arrow"):
					snapshot.path_end_arrow = false
		tool._api_preview["pos"] = coords
		tool._api_preview["markers"] = snapshots
		tool._api_preview_frame = Engine.get_idle_frames()
	if tool.overlay: tool.overlay.update()
	return true

## Place an exact resolved marker. Shape mode is Normal/Merge/Conform/Wrap/Difference;
## boolean result dictionaries match the corresponding place_shape_* methods.
## Normal returns marker_id/marker_polygon. Non-Shapes support Normal only.
func apply_marker_geometry(source: Dictionary, mode: String = "Normal") -> Dictionary:
	if not _has_tool() or not mode in ["Normal", "Merge", "Conform", "Wrap", "Difference"]: return {}
	var data = _validated_marker_geometry(source)
	if data.empty(): return {}
	var tool = _tool()
	data["id"] = tool.next_id
	if mode != "Normal":
		if data.marker_type != "Shape" or tool._get_shape_descriptor_from_marker_data(data).empty(): return {}
		match mode:
			"Merge": return tool.api_place_shape_merge(data)
			"Conform": return tool.api_place_shape_conforming(data)
			"Wrap": return tool.api_place_shape_wrapping(data)
			"Difference": return tool.api_apply_shape_difference(data)
	tool.api_place_marker(data, false)
	return {"marker_id": data.id, "marker_polygon": tool._get_shape_descriptor_from_marker_data(data).get("points", []) if data.marker_type == "Shape" else []}

## One plain stamp / one undo record. Entire batch is checked before mutation.
func place_template(coords: Vector2, template_id: int = -1, rotation_offset: float = 0.0, scale_factor: float = 1.0) -> Array:
	var batch = get_template_markers(coords, template_id, rotation_offset, scale_factor)
	if batch.empty(): return []
	var tool = _tool()
	var ids = []
	for data in batch:
		data["id"] = tool.next_id + ids.size()
		ids.append(data.id)
	tool.next_id += batch.size()
	for data in batch: tool._do_place_marker(data, false, false)
	tool._record_history(tool.GuidesLinesHistory.PlaceGroupRecord.new(tool, batch))
	return ids

func set_template_preview(coords: Vector2, rotation_offset: float = 0.0, scale_factor: float = 1.0) -> bool:
	var batch = get_template_markers(coords, -1, rotation_offset, scale_factor)
	if batch.empty():
		clear_shape_preview()
		return false
	var tool = _tool()
	tool._api_preview.clear()
	tool._api_preview["pos"] = coords
	tool._api_preview["markers"] = batch
	tool._api_preview_frame = Engine.get_idle_frames()
	if tool.overlay: tool.overlay.update()
	return true

## Polling snapshot for Shape/Template consumers; legacy Shape keys stay available.
func get_placement_state() -> Dictionary:
	var state = get_shape_state()
	if not state.get("ready", false): return state
	var tool = _tool()
	state["active_marker_type"] = tool.active_marker_type
	state["active_template_index"] = tool.active_template_index
	state["active_template_id"] = tool.templates[tool.active_template_index].id if tool.active_template_index >= 0 and tool.active_template_index < tool.templates.size() else -1
	state["template_rotation_offset"] = tool.template_rotation_offset
	state["template_scale"] = tool.template_scale
	state["template_capture_mode"] = tool.template_capture_mode
	state["active_path_subtype"] = tool.active_path_subtype
	state["path_placement_active"] = tool.path_placement_active
	state["placement_parameters"] = [tool.active_angle, tool.active_mirror, tool.active_path_subtype, tool.active_path_spiral.values(), tool.active_path_end_arrow, tool.active_arrow_head_length, tool.active_arrow_head_angle]
	state["distortion_active"] = tool.has_active_distortion()
	state["distortion_enabled"] = tool.distortion_enabled
	if tool.distortion_enabled:
		state["distortion_settings"] = tool.distortion_settings.duplicate()
		state.distortion_settings.seed = tool.get_distortion_seed()
	return state

func _validated_marker_geometry(source: Dictionary, validate_ring: bool = true) -> Dictionary:
	var saved = source.duplicate()
	if not saved.get("position") is Vector2 or not saved.get("color") is Color: return {}
	for channel in [saved.color.r, saved.color.g, saved.color.b, saved.color.a]:
		if not Persistence._number(channel): return {}
	saved.position = [saved.position.x, saved.position.y]
	saved.color = "#" + saved.color.to_html()
	saved["id"] = 0
	if saved.has("marker_points"):
		if not saved.marker_points is Array: return {}
		saved.marker_points = []
		for point in source.marker_points:
			if not point is Vector2: return {}
			saved.marker_points.append([point.x, point.y])
	if saved.has("shape_primitives"):
		if not saved.shape_primitives is Array: return {}
		saved.shape_primitives = []
		for seg in source.shape_primitives:
			if not seg is Dictionary or not seg.get("a") is Vector2 or not seg.get("b") is Vector2: return {}
			if seg.get("type", "seg") != "seg": return {}
			saved.shape_primitives.append({"a": [seg.a.x, seg.a.y], "b": [seg.b.x, seg.b.y]})
	if not Persistence._marker(saved, validate_ring): return {}
	var data = source.duplicate(true)
	if data.marker_type == "Shape":
		data["shape_radius"] = data.get("shape_radius", 1.0)
		data["shape_angle"] = data.get("shape_angle", 0.0)
		data["shape_sides"] = int(data.get("shape_sides", 6))
	elif data.marker_type == "Path":
		data["path_closed"] = data.get("path_closed", false)
	return data

## Queues a one-frame Shape preview at [coords].
## The overlay retains it through that frame's draw passes, then clears it.
## Call this every frame (e.g. from _process) to keep the preview alive.
##
## Parameters:
##   coords — world-space Vector2 position of the shape centre
##   radius — circumradius in grid cells (default 1.0)
##   angle  — rotation in degrees (default 0.0)
##   sides  — number of polygon sides; 64 ≈ circle (default 6)
##   color  — preview color; use an alpha < 1 for transparency (default semi-transparent active color)
func set_shape_preview(coords: Vector2, radius: float = 1.0,
		angle: float = 0.0, sides: int = 6, color = null) -> void:
	if not _has_tool():
		return
	var tool = _tool()
	var c = color if color != null else Color(tool.active_color.r, tool.active_color.g, tool.active_color.b, 0.5)
	tool._api_preview.erase("markers")
	tool._api_preview_frame = Engine.get_idle_frames()
	tool._api_preview["pos"] = coords
	tool._api_preview["radius"] = radius
	tool._api_preview["angle"] = angle
	tool._api_preview["sides"] = sides
	tool._api_preview["color"] = c
	if tool.overlay:
		tool.overlay.update()

## Clears any pending API shape preview immediately.
func clear_shape_preview() -> void:
	if not _has_tool():
		return
	var tool = _tool()
	if not tool._api_preview.empty():
		tool._api_preview.clear()
		if tool.overlay:
			tool.overlay.update()

## Shape-only snapshot for consumers that poll preview settings every frame.
## Same keys/units as get_tool_state(); independent copies reflect external edits.
func get_shape_state() -> Dictionary:
	if not _has_tool():
		return {"ready": false}
	var t = _tool()
	return {"ready": true, "active_shape_radius": t.active_shape_radius,
		"active_shape_angle": t.active_shape_angle, "active_shape_sides": t.active_shape_sides,
		"active_shape_preset": t.active_shape_preset, "active_shape_spiral": t.active_shape_spiral.duplicate(true),
		"active_color": t.active_color}

## Returns a snapshot of the full current tool state as a Dictionary.
##
## Keys:
##   "ready"                  : bool   — false when the tool is not yet loaded
##   "active_marker_type"     : String — "Line" | "Shape" | "Path" | "Fill" | "Template"
##   "active_angle"           : float  — Line angle in degrees
##   "active_mirror"          : bool   — Line mirror enabled
##   "active_shape_radius"    : float  — Shape circumradius in grid cells
##   "active_shape_angle"     : float  — Shape rotation in degrees
##   "active_shape_sides"     : int    — Shape polygon sides
##   "active_path_end_arrow"  : bool
##   "active_arrow_head_length": float — pixels
##   "active_arrow_head_angle" : float — degrees
##   "active_color"           : Color
##   "show_coordinates"       : bool
##   "delete_mode"            : bool
##   "merge_shapes"           : bool
##   "conforming_mode"        : bool
##   "wrapping_mode"          : bool
##   "difference_mode"        : bool
##   "marker_count"           : int
##   "fill_count"             : int
##   "path_placement_active"  : bool
##   "path_temp_point_count"  : int
func get_tool_state() -> Dictionary:
	if not _has_tool():
		return {"ready": false}
	var t = _tool()
	return {
		"ready":                    true,
		"active_marker_type":       t.active_marker_type,
		"active_angle":             t.active_angle,
		"active_mirror":            t.active_mirror,
		"active_shape_radius":      t.active_shape_radius,
		"active_shape_angle":       t.active_shape_angle,
		"active_shape_sides":       t.active_shape_sides,
		"active_shape_preset":      t.active_shape_preset,
		"active_path_subtype":      t.active_path_subtype,
		"active_shape_spiral":      t.active_shape_spiral.duplicate(true),
		"active_path_spiral":       t.active_path_spiral.duplicate(true),
		"active_path_end_arrow":    t.active_path_end_arrow,
		"active_arrow_head_length": t.active_arrow_head_length,
		"active_arrow_head_angle":  t.active_arrow_head_angle,
		"active_color":             t.active_color,
		"show_coordinates":         t.show_coordinates,
		"delete_mode":              t.delete_mode,
		"merge_shapes":             t.merge_shapes,
		"conforming_mode":          t.conforming_mode,
		"wrapping_mode":            t.wrapping_mode,
		"difference_mode":          t.difference_mode,
		"cut_mode":                 t.cut_mode,
		"move_mode":                t.move_mode,
		"active_shape_size_mode":   t.active_shape_size_mode,
		"active_shape_side":        t.active_shape_side,
		"active_template_index":    t.active_template_index,
		"template_rotation_offset": t.template_rotation_offset,
		"template_scale":           t.template_scale,
		"template_capture_mode":    t.template_capture_mode,
		"marker_count":             t.markers.size(),
		"fill_count":               t.fills.size(),
		"path_placement_active":    t.path_placement_active,
		"path_temp_point_count":    t.path_temp_points.size(),
	}

# ============================================================================
# PRIVATE HELPERS
# ============================================================================

## Returns [map_rect, cell_size] for the current world, or [null, null] if no world loaded.
func _get_map_context(t) -> Array:
	if t.cached_world != null:
		return [t.cached_world.WorldRect, t._get_grid_cell_size()]
	return [null, null]

## Silent accessor — returns guides_tool or null without logging.
## Call only after _has_tool() has confirmed readiness.
func _tool():
	return _mod.guides_tool

func _has_tool() -> bool:
	if _tool() == null:
		if LOGGER:
			LOGGER.warn("API: Tool not ready yet (map not loaded?)")
		return false
	return true

## Build a public-facing marker dict from a GuideMarker instance.
## Equivalent to marker.Save() with position already as Vector2.
func _marker_save_with_pos(marker) -> Dictionary:
	var d = marker.Save()
	d["position"] = marker.position
	return d
