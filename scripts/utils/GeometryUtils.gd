extends Reference

class_name GeometryUtils

const TWO_PI = 6.28318530718

# Spiral dimensions are grid cells; angles are degrees. Geometry stays local until placement.
const SPIRAL_DEFAULTS = {"outer_radius": 6.0, "inner_radius": 1.0, "turns": 2.0,
	"clockwise": true, "angle": 0.0, "width": 1.0, "reverse": false, "size_by": "radius"}
const SPIRAL_MAX_STEPS = 512

const DISTORTION_DEFAULTS = {"strength": 32.0, "wavelength": 256.0, "smoothness": 0.75,
	"seed": 0, "wave": false, "phase": 0.0}
const DISTORTION_MAX_POINTS = 1024
const DISTORTION_EPS = 0.001

static func distortion_settings_error(settings) -> String:
	if not settings is Dictionary:
		return "Invalid distortion settings."
	for key in ["strength", "wavelength", "smoothness", "seed"]:
		var value = settings.get(key)
		if not (value is int or value is float) or is_nan(value) or is_inf(value):
			return "Distortion requires finite numbers."
	if abs(settings.seed) > 2147483647 or floor(settings.seed) != settings.seed:
		return "Invalid distortion seed."
	var phase = settings.get("phase", 0.0)
	if not settings.get("wave", false) is bool or not (phase is int or phase is float) or is_nan(phase) or is_inf(phase):
		return "Invalid wave settings."
	if settings.wavelength <= 0 or settings.strength < 0 or settings.strength > settings.wavelength * 0.5:
		return "Use a positive scale and strength of at most half the scale."
	if settings.smoothness < 0 or settings.smoothness > 1:
		return "Smoothness must be between 0 and 1."
	return ""

# Input and output are in marker-local world pixels. Closed paths omit the duplicate last point.
static func distort_marker(base: Array, closed: bool, settings: Dictionary, fit_strength: bool = false) -> Dictionary:
	var error = distortion_settings_error(settings)
	if error != "":
		return {"points": [], "error": error}
	if settings.strength == 0:
		return {"points": base, "error": ""}
	if base.size() > DISTORTION_MAX_POINTS:
		return {"points": [], "error": "Distortion exceeds 1024 base points. Use a simpler outline."}
	for point in base:
		if not point is Vector2 or is_nan(point.x) or is_inf(point.x) or is_nan(point.y) or is_inf(point.y):
			return {"points": [], "error": "Distortion requires finite points."}
	var points = _distortion_points(base, closed)
	if points.size() < (3 if closed else 2):
		return {"points": [], "error": "Distortion needs a non-degenerate outline."}
	var edges = points.size() if closed else points.size() - 1
	var lengths = []
	var normals = []
	var total = 0.0
	for i in range(edges):
		var edge = points[(i + 1) % points.size()] - points[i]
		var length = edge.length()
		if length < DISTORTION_EPS or is_inf(length):
			return {"points": [], "error": "Distortion needs non-degenerate edges."}
		lengths.append(length)
		normals.append(Vector2(-edge.y, edge.x) / length)
		total += length
	# ponytail: fixed samples per scale bound render and topology costs. Use adaptive sampling
	# if larger outlines need finer detail.
	var wavelength = settings.wavelength
	var wave = settings.get("wave", false)
	var wave_fit = {}
	if wave and closed:
		# Fit whole cycles so the offset and its slope agree across the seam.
		wave_fit = _fit_closed_wave(total, wavelength)
		wavelength = wave_fit.period
	var spacing = wavelength / 16.0
	if total / spacing > DISTORTION_MAX_POINTS:
		return {"points": [], "error": "Distortion exceeds 1024 points. Increase scale or shorten the outline."}
	var noise = null
	var wave_phase = deg2rad(fposmod(settings.get("phase", 0.0), 360.0))
	if wave:
		if settings.seed != 0:
			var rng = RandomNumberGenerator.new()
			rng.seed = int(settings.seed)
			wave_phase += rng.randf() * TAU
	else:
		noise = OpenSimplexNoise.new()
		noise.seed = int(settings.seed)
		noise.period = 1.0
		noise.octaves = 3
		noise.persistence = lerp(0.65, 0.0, float(settings.smoothness))
	var radius = total / (TAU * settings.wavelength)
	var distance = 0.0
	var output = []
	for i in range(edges):
		var length = lengths[i]
		var count = max(2, int(ceil(length / spacing)))
		if output.size() + count + (0 if closed else 1) > DISTORTION_MAX_POINTS:
			return {"points": [], "error": "Distortion exceeds 1024 points. Increase scale or simplify the outline."}
		var normal = normals[i]
		var incoming = normals[(i + edges - 1) % edges] if closed or i > 0 else normal
		var outgoing = normals[(i + 1) % edges] if closed or i < edges - 1 else normal
		# Keep sharp corners in place. Blend the normal at gentler joins over up to one sample interval.
		var start_normal = (incoming + normal).normalized() if incoming.dot(normal) > 0.9 else Vector2.ZERO
		var end_normal = (outgoing + normal).normalized() if outgoing.dot(normal) > 0.9 else Vector2.ZERO
		var blend = min(length * 0.5, spacing)
		var corner_blend = min(length * 0.5, max(spacing, settings.strength * 2.0)) if wave else blend
		var start_blend = corner_blend if start_normal == Vector2.ZERO else blend
		var end_blend = corner_blend if end_normal == Vector2.ZERO else blend
		for j in range(count + (1 if not closed and i == edges - 1 else 0)):
			var t = float(j) / count
			var along = t * length
			var s = distance + along
			var phase = TAU * s / total
			var value = sin(TAU * s / wavelength + wave_phase) if wave else (
				noise.get_noise_2d(cos(phase) * radius, sin(phase) * radius) if closed else noise.get_noise_2d(s / wavelength, 0.5))
			var direction = start_normal.linear_interpolate(normal, smoothstep(0.0, start_blend, along))
			if along > length * 0.5:
				direction = end_normal.linear_interpolate(normal, smoothstep(0.0, end_blend, length - along))
			if not closed:
				value *= smoothstep(0.0, min(total * 0.5, wavelength * 0.5), min(s, total - s))
			output.append(points[i].linear_interpolate(points[(i + 1) % points.size()], t) + direction * clamp(value, -1.0, 1.0) * settings.strength)
		distance += length
	if not closed:
		output[0] = base.front()
		output[output.size() - 1] = base.back()
	if closed and not valid_marker_ring(output):
		if fit_strength and valid_marker_ring(base):
			var fitted = settings.duplicate()
			# ponytail: try four smaller amplitudes, then keep the valid base ring.
			# Use per-edge fitting if narrow features need more of the original effect.
			for _attempt in range(4):
				fitted.strength *= 0.5
				var candidate = distort_marker(base, true, fitted)
				if candidate.error.empty():
					candidate["fitted_strength"] = fitted.strength
					return candidate
			return {"points": base, "error": "", "fitted_strength": 0.0}
		return {"points": [], "error": "Distortion creates intersecting or degenerate edges. Reduce strength."}
	return {"points": output, "error": "", "wave_fit": wave_fit}

static func _distortion_points(base: Array, closed: bool) -> Array:
	var points = []
	for point in base:
		if points.empty() or point.distance_to(points.back()) > DISTORTION_EPS:
			while points.size() >= 2 and _distortion_collinear(points[points.size() - 2], points.back(), point):
				points.pop_back()
			points.append(point)
	if closed and points.size() > 1 and points.front().distance_to(points.back()) <= DISTORTION_EPS:
		points.pop_back()
	while closed and points.size() > 2 and _distortion_collinear(points[points.size() - 2], points.back(), points.front()):
		points.pop_back()
	while closed and points.size() > 2 and _distortion_collinear(points.back(), points.front(), points[1]):
		points.pop_front()
	return points

static func _fit_closed_wave(length: float, wavelength: float) -> Dictionary:
	var cycles = max(1.0, round(length / wavelength))
	return {"cycles": cycles, "period": length / cycles}

static func distortion_wave_fit(distortion: Dictionary) -> Dictionary:
	if distortion.has("wave_fit"):
		return distortion.wave_fit
	# Wave markers saved before the readout kept the original points and scale.
	var base = []
	for point in distortion.base:
		base.append(Vector2(point[0], point[1]))
	var points = _distortion_points(base, true)
	if points.size() < 3:
		return {}
	var length = 0.0
	for i in range(points.size()):
		length += points[i].distance_to(points[(i + 1) % points.size()])
	if is_nan(length) or is_inf(length) or length <= 0.0:
		return {}
	var fit = _fit_closed_wave(length, distortion.settings.wavelength)
	return fit if fit.cycles <= DISTORTION_MAX_POINTS / 16 else {}

static func _distortion_collinear(a: Vector2, b: Vector2, c: Vector2) -> bool:
	return (b - a).dot(c - b) > 0.0 and b.distance_to(closest_point_on_segment(b, a, c)) <= DISTORTION_EPS

static func valid_distorted_outline(points: Array, closed: bool) -> bool:
	if closed:
		return valid_marker_ring(points)
	if points.size() < 2 or points.size() > DISTORTION_MAX_POINTS:
		return false
	for i in range(points.size()):
		var point = points[i]
		if is_nan(point.x) or is_inf(point.x) or is_nan(point.y) or is_inf(point.y) or (i > 0 and point == points[i - 1]):
			return false
	return true

static func valid_marker_ring(points: Array) -> bool:
	if points.size() < 3 or points.size() > DISTORTION_MAX_POINTS:
		return false
	var local = []
	for point in points:
		local.append(point - points[0])
	points = local
	var bounds = []
	var bucket_size = DISTORTION_EPS
	for i in range(points.size()):
		var a = points[i]
		var b = points[(i + 1) % points.size()]
		if is_nan(a.x) or is_inf(a.x) or is_nan(a.y) or is_inf(a.y):
			return false
		var length = a.distance_to(b)
		if is_inf(length) or length <= DISTORTION_EPS:
			return false
		bounds.append(Rect2(a, Vector2.ZERO).expand(b).grow(DISTORTION_EPS))
		bucket_size = max(bucket_size, length + 2.0 * DISTORTION_EPS)
	# ponytail: longest-edge buckets keep each insertion bounded. Dense buckets
	# still compare pairs; use a spatial tree if mixed edge lengths become costly.
	var buckets = {}
	for i in range(points.size()):
		var a = points[i]
		var b = points[(i + 1) % points.size()]
		var first = (bounds[i].position / bucket_size).floor()
		var last = (bounds[i].end / bucket_size).floor()
		var candidates = {}
		for x in range(int(first.x), int(last.x) + 1):
			for y in range(int(first.y), int(last.y) + 1):
				var key = Vector2(x, y)
				if not buckets.has(key):
					buckets[key] = []
				for j in buckets[key]:
					if i - j > 1 and i - j < points.size() - 1:
						candidates[j] = true
				buckets[key].append(i)
		for j in candidates:
			if not bounds[i].intersects(bounds[j], true):
				continue
			var c = points[j]
			var d = points[(j + 1) % points.size()]
			if Geometry.segment_intersects_segment_2d(a, b, c, d) != null:
				return false
			if closest_point_on_segment(a, c, d).distance_to(a) <= DISTORTION_EPS or closest_point_on_segment(b, c, d).distance_to(b) <= DISTORTION_EPS or closest_point_on_segment(c, a, b).distance_to(c) <= DISTORTION_EPS or closest_point_on_segment(d, a, b).distance_to(d) <= DISTORTION_EPS:
				return false
	return not Geometry.triangulate_polygon(PoolVector2Array(points)).empty()

static func ordered_ring_points(segments: Array) -> Array:
	var points = []
	for i in range(segments.size()):
		if segments[i].b != segments[(i + 1) % segments.size()].a:
			return []
		points.append(segments[i].a)
	return points

static func valid_distortion(data, minimum: int) -> bool:
	if not data is Dictionary or distortion_settings_error(data.get("settings")) != "" or data.settings.strength <= 0:
		return false
	var base = data.get("base")
	if not base is Array or base.size() < minimum or base.size() > DISTORTION_MAX_POINTS:
		return false
	for point in base:
		if not point is Array or point.size() != 2:
			return false
		for coordinate in point:
			if not (coordinate is int or coordinate is float) or is_nan(coordinate) or is_inf(coordinate) or abs(coordinate) > 3.4e38:
				return false
	if data.has("wave_fit"):
		var fit = data.wave_fit
		if minimum != 3 or not data.settings.get("wave", false) or not fit is Dictionary:
			return false
		var cycles = fit.get("cycles")
		var period = fit.get("period")
		if not (cycles is int or cycles is float) or not (period is int or period is float):
			return false
		if cycles < 1 or cycles > DISTORTION_MAX_POINTS / 16 or floor(cycles) != cycles or is_nan(period) or is_inf(period) or period <= 0:
			return false
	return true

static func spiral_error(settings, closed: bool = false) -> String:
	if not settings is Dictionary:
		return "Spiral settings must be a dictionary."
	for key in ["outer_radius", "inner_radius", "turns", "angle", "width"]:
		var value = settings.get(key)
		if not (value is int or value is float):
			return "Spiral dimensions must be finite numbers."
		if is_nan(float(value)) or is_inf(float(value)):
			return "Spiral dimensions must be finite numbers."
	for key in ["clockwise", "reverse"]:
		if not settings.get(key) is bool:
			return "Spiral direction must be boolean."
	if not settings.get("size_by", "radius") in ["radius", "spacing"]:
		return "Unknown spiral size mode."
	if settings.inner_radius < 0 or settings.outer_radius <= settings.inner_radius or settings.outer_radius < 0.01 or settings.turns < 0.01:
		return "Use at least 0.01 turns and an outer radius larger than the inner radius."
	if closed and settings.width < 0.01:
		return "Shape width must be at least 0.01 cells."
	if settings.turns > 8 or settings.outer_radius > 1000:
		return "Spirals support at most 8 turns and a radius of 1000 cells."
	if closed and settings.inner_radius <= settings.width * 0.5:
		return "Shape inner radius must exceed half its width."
	if closed:
		var r = float(settings.inner_radius)
		var b = (settings.outer_radius - r) / (TWO_PI * settings.turns)
		var curvature_radius = pow(r * r + b * b, 1.5) / (r * r + 2.0 * b * b)
		if settings.width * 0.5 >= curvature_radius:
			return "Shape is too wide at its inner end; increase inner radius or reduce width."
	if closed and settings.turns >= 1 and settings.width >= (settings.outer_radius - settings.inner_radius) / settings.turns:
		return "Shape width must be smaller than turn spacing."
	return ""

# Returns {points, error}. One bounded local result is shared by preview and placement.
static func build_spiral(settings, closed: bool = false) -> Dictionary:
	var error = spiral_error(settings, closed)
	if error != "":
		return {"points": [], "error": error}
	var sweep = TWO_PI * settings.turns
	# ponytail: 0.02-cell chord tolerance and 512 steps bound native offset work;
	# increase the ceiling only after profiling larger outlines and boolean operations.
	var step_angle = min(PI / 16.0, sqrt(0.08 / (settings.outer_radius + (settings.outer_radius - settings.inner_radius) / sweep)))
	var steps = int(ceil(sweep / step_angle))
	if steps > SPIRAL_MAX_STEPS:
		return {"points": [], "error": "Spiral exceeds the 512-segment detail limit; reduce radius or turns."}
	steps = max(steps, 2)
	var points = []
	var sign_angle = 1.0 if settings.clockwise else -1.0
	for i in range(steps + 1):
		var t = float(i) / steps
		var angle = deg2rad(settings.angle) + sign_angle * sweep * t
		var radius = lerp(float(settings.inner_radius), float(settings.outer_radius), t)
		points.append(Vector2(cos(angle), sin(angle)) * radius)
	if closed:
		# Check separated portions before the native offset can merge overlapping turns.
		var separation = max(2, int(ceil(PI / sweep * steps)))
		var clearance = settings.width + 0.001
		var clearance_sq = clearance * clearance
		var bucket_size = clearance
		for i in range(points.size() - 1):
			bucket_size = max(bucket_size, points[i].distance_to(points[i + 1]))
		# ponytail: bounded uniform buckets avoid distant segment comparisons;
		# dense buckets remain quadratic; use a tree if the 512-step ceiling grows.
		var buckets = {}
		for i in range(points.size() - 1):
			var a = points[i]
			var b = points[i + 1]
			var bounds = Rect2(a, Vector2.ZERO).expand(b)
			var first = (bounds.position / bucket_size).floor()
			var last = (bounds.end / bucket_size).floor()
			var candidates = {}
			for x in range(int(first.x), int(last.x) + 1):
				for y in range(int(first.y), int(last.y) + 1):
					for j in buckets.get(Vector2(x, y), []):
						if i - j >= separation:
							candidates[j] = true
			for j in candidates:
				var c = points[j]
				var d = points[j + 1]
				var distance_sq = min(min(a.distance_squared_to(closest_point_on_segment(a, c, d)),
					b.distance_squared_to(closest_point_on_segment(b, c, d))),
					min(c.distance_squared_to(closest_point_on_segment(c, a, b)),
					d.distance_squared_to(closest_point_on_segment(d, a, b))))
				if segment_segment_intersect(a, b, c, d) != null or distance_sq <= clearance_sq:
					return {"points": [], "error": "Shape turns overlap; reduce width or increase spacing."}
			bounds = bounds.grow(clearance)
			first = (bounds.position / bucket_size).floor()
			last = (bounds.end / bucket_size).floor()
			for x in range(int(first.x), int(last.x) + 1):
				for y in range(int(first.y), int(last.y) + 1):
					var key = Vector2(x, y)
					if not buckets.has(key): buckets[key] = []
					buckets[key].append(i)
		var outlines = Geometry.offset_polyline_2d(PoolVector2Array(points), settings.width * 0.5, Geometry.JOIN_ROUND, Geometry.END_BUTT)
		if outlines.size() != 1 or outlines[0].size() < 3:
			return {"points": [], "error": "Spiral could not form one closed outline."}
		points = Array(outlines[0])
	elif settings.reverse:
		points.invert()
	return {"points": points, "error": ""}

# Calculate vertices for a regular polygon
# center: Vector2 - Center point
# radius: float - Radius (circumradius)
# sides: int - Number of sides
# rotation_offset: float - Rotation in radians
static func calculate_polygon_vertices(center, radius, sides, rotation_offset = 0.0):
	var vertices = []
	var angle_step = TWO_PI / sides
	
	for i in range(sides):
		var angle = angle_step * i + rotation_offset
		var point = center + Vector2(cos(angle), sin(angle)) * radius
		vertices.append(point)
	
	return vertices

# Convert side length to circumradius for a regular n-gon (n >= 3).
static func side_to_circumradius(side: float, n: int) -> float:
	return side / (2.0 * sin(PI / float(n)))

# Convert circumradius to side length for a regular n-gon.
# radius: circumradius (in grid cells or any consistent unit)
# n:      number of sides (must be >= 3)
static func circumradius_to_side(radius: float, n: int) -> float:
	return radius * 2.0 * sin(PI / float(n))

## Returns the closest point on segment [a]→[b] to point [p].
static func closest_point_on_segment(p: Vector2, a: Vector2, b: Vector2) -> Vector2:
	var ab = b - a
	var len_sq = ab.length_squared()
	if len_sq == 0.0:
		return a
	return a + ab * clamp((p - a).dot(ab) / len_sq, 0.0, 1.0)

## Returns the nearest point on an open or closed polygon outline.
static func closest_point_on_polygon_edges(p: Vector2, pts: Array, closed: bool = true) -> Vector2:
	var best_pt = pts[0]
	var best_dist_sq = INF
	var edge_count = pts.size() if closed else pts.size() - 1
	for i in range(edge_count):
		var pt = closest_point_on_segment(p, pts[i], pts[(i + 1) % pts.size()])
		var d_sq = p.distance_squared_to(pt)
		if d_sq < best_dist_sq:
			best_dist_sq = d_sq
			best_pt = pt
	return best_pt

## Returns the vertex in [pts] nearest to [p], or null if [pts] is empty.
static func nearest_polygon_vertex(p: Vector2, pts: Array):
	if pts.empty():
		return null
	var best_v    = pts[0]
	var best_d_sq = p.distance_squared_to(pts[0])
	for i in range(1, pts.size()):
		var d_sq = p.distance_squared_to(pts[i])
		if d_sq < best_d_sq:
			best_d_sq = d_sq
			best_v    = pts[i]
	return best_v

## Intersects an infinite line with a segment; null means parallel or a miss.
static func line_intersect_segment(lp: Vector2, ld: Vector2, a: Vector2, b: Vector2):
	var ab = b - a
	var denom = ab.x * ld.y - ab.y * ld.x
	if abs(denom) < 1e-10:
		return null
	var diff = lp - a
	var s = (diff.x * ld.y - diff.y * ld.x) / denom
	if s < -1e-6 or s > 1.0 + 1e-6:
		return null
	return a + ab * clamp(s, 0.0, 1.0)

## Clips a segment to a rectangle; returns [] on a miss.
static func clip_line_segment_to_rect(p1, p2, rect):
	var x1 = p1.x
	var y1 = p1.y
	var x2 = p2.x
	var y2 = p2.y
	
	var dx = x2 - x1
	var dy = y2 - y1
	
	var t_min = 0.0
	var t_max = 1.0
	
	# Check all four boundaries
	# p values: -dx, dx, -dy, dy
	# q values: x1 - left, right - x1, y1 - top, bottom - y1
	var p = [-dx, dx, -dy, dy]
	var q = [x1 - rect.position.x, rect.position.x + rect.size.x - x1, 
			 y1 - rect.position.y, rect.position.y + rect.size.y - y1]
	
	for i in range(4):
		if p[i] == 0:
			# Line is parallel to boundary
			if q[i] < 0:
				return [] # Outside
		else:
			var t = q[i] / p[i]
			if p[i] < 0:
				# Entering the boundary
				if t > t_max: return []
				if t > t_min: t_min = t
			else:
				# Leaving the boundary
				if t < t_min: return []
				if t < t_max: t_max = t
	
	if t_min > t_max:
		return [] # Outside
	
	return [
		Vector2(x1 + t_min * dx, y1 + t_min * dy),
		Vector2(x1 + t_max * dx, y1 + t_max * dy)
	]

# Clips a ray to a rectangle; a miss returns [origin, origin].
static func get_ray_to_rect_edge(origin, direction, rect):
	var t_min = 0.0
	var t_max = INF
	
	# Check X (vertical boundaries)
	if abs(direction.x) < 0.00001:
		if origin.x < rect.position.x or origin.x > rect.end.x:
			return [origin, origin] # Parallel and outside
	else:
		var txt1 = (rect.position.x - origin.x) / direction.x
		var txt2 = (rect.end.x - origin.x) / direction.x
		
		# t_min/max for X interval
		var t_x_min = min(txt1, txt2)
		var t_x_max = max(txt1, txt2)
		
		t_min = max(t_min, t_x_min)
		t_max = min(t_max, t_x_max)

	# Check Y (horizontal boundaries)
	if abs(direction.y) < 0.00001:
		if origin.y < rect.position.y or origin.y > rect.end.y:
			return [origin, origin] # Parallel and outside
	else:
		var tyt1 = (rect.position.y - origin.y) / direction.y
		var tyt2 = (rect.end.y - origin.y) / direction.y
		
		# t_min/max for Y interval
		var t_y_min = min(tyt1, tyt2)
		var t_y_max = max(tyt1, tyt2)
		
		t_min = max(t_min, t_y_min)
		t_max = min(t_max, t_y_max)
	
	# If t_min > t_max, the ray misses the rect completely
	if t_min > t_max:
		return [origin, origin]
	
	# Construct the segment
	# If origin is inside, we want from origin (t=0) to exit point (t_max)
	if rect.has_point(origin):
		return [origin, origin + direction * t_max]
	
	# If origin is outside and ray hits rect, theoretically we want [entry, exit]
	# But for "infinite line from origin", we might want from origin to exit?
	# The original code logic implies drawing from origin to the edge of viewport.
	# If origin is outside viewport, we usually draw from entry to exit.
	return [origin + direction * t_min, origin + direction * t_max]

# Calculate points for an arrowhead
# tip_pos: Position of the arrow tip
# direction_from: Point to determine direction from (start of arrow line)
# length: Length of the arrowhead lines
# angle_deg: Angle of the arrowhead lines relative to the shaft
static func calculate_arrowhead_points(tip_pos, direction_from, length, angle_deg):
	var direction = (tip_pos - direction_from).normalized()
	var angle_rad = deg2rad(angle_deg)
	
	var left_angle = direction.angle() + PI - angle_rad
	var right_angle = direction.angle() + PI + angle_rad
	
	var left_point = tip_pos + Vector2(cos(left_angle), sin(left_angle)) * length
	var right_point = tip_pos + Vector2(cos(right_angle), sin(right_angle)) * length
	
	return [left_point, right_point]

# Normalize angle to range [-PI, PI]
# Returns the shortest difference between two angles in radians
static func get_angle_difference(angle1, angle2):
	var diff = angle1 - angle2
	return fposmod(diff + PI, TWO_PI) - PI

# Check if a point lies on a ray (within angular threshold)
# origin: Start of the ray
# direction: Direction vector (normalized)
# point: Point to check
# threshold_rad: Maximum angular deviation in radians
static func is_point_on_ray(origin, direction, point, threshold_rad = 0.1):
	var to_point = point - origin
	if to_point.length_squared() < 0.1: return true # Point coincides with origin
	
	var angle_to_point = to_point.angle()
	var line_angle = direction.angle()
	
	var diff = abs(get_angle_difference(angle_to_point, line_angle))
	
	return diff < threshold_rad

# Convert polygon vertices into closed outline segments.
static func points_to_segs(pts: Array) -> Array:
	var segs = []
	var n = pts.size()
	for i in range(n):
		segs.append({"type": "seg", "a": pts[i], "b": pts[(i + 1) % n]})
	return segs

## Returns the intersection point of segment [a1]→[a2] with segment [b1]→[b2],
## or null if they don't intersect (includes parallel case).
static func segment_segment_intersect(a1: Vector2, a2: Vector2, b1: Vector2, b2: Vector2):
	var da = a2 - a1
	var db = b2 - b1
	var denom = da.x * db.y - da.y * db.x
	if abs(denom) < 1e-10:
		return null  # Parallel
	var d = b1 - a1
	var t = (d.x * db.y - d.y * db.x) / denom
	var u = (d.x * da.y - d.y * da.x) / denom
	if t < -1e-6 or t > 1.0 + 1e-6 or u < -1e-6 or u > 1.0 + 1e-6:
		return null
	return a1 + da * clamp(t, 0.0, 1.0)

## Clip polygon edges against multiple shapes, keeping only sub-segments whose
## midpoint lies OUTSIDE ALL shapes in [b_shapes].
## Returns Array of { "type": "seg", "a": Vector2, "b": Vector2 }.
## Each b_shape must be: { "shape_type": "poly", "points": Array<Vector2> }
static func clip_polygon_against_shapes(poly_pts: Array, b_shapes: Array) -> Array:
	return _clip_segments(points_to_segs(poly_pts), b_shapes, false)

static func clip_polygon_inside_shape(poly_pts: Array, container: Dictionary) -> Array:
	return _clip_segments(points_to_segs(poly_pts), [container], true)

static func clip_primitives_against_shapes(primitives: Array, shapes: Array) -> Array:
	if shapes.empty():
		return primitives
	return _clip_segments(primitives, shapes, false)

## Conservative bounds include the endpoint tolerance used by segment intersections.
static func polygon_intersection_bounds(points: Array) -> Rect2:
	if points.empty():
		return Rect2()
	var bounds = Rect2(points[0], Vector2.ZERO)
	for point in points:
		bounds = bounds.expand(point)
	return bounds.grow(max(bounds.size.x, bounds.size.y) * 1e-6 + 0.001)

static func _clip_segments(primitives: Array, shapes: Array, keep_inside: bool) -> Array:
	var result = []
	var shape_bounds = []
	for shape in shapes:
		shape_bounds.append(polygon_intersection_bounds(shape.points) if shape.shape_type == "poly" else Rect2())
	for prim in primitives:
		if prim.type == "seg":
			var a = prim.a
			var b = prim.b
			var edge = b - a
			var edge_len_sq = edge.length_squared()
			if edge_len_sq < 1e-10:
				continue
			var bounds = polygon_intersection_bounds([a, b])
			var nearby_shapes = []
			for i in range(shapes.size()):
				if bounds.intersects(shape_bounds[i], true):
					nearby_shapes.append(shapes[i])
			var ts = [0.0, 1.0]
			for shape in nearby_shapes:
				if shape.shape_type == "poly":
					var pts = shape.points
					var m = pts.size()
					for j in range(m):
						var pt = segment_segment_intersect(a, b, pts[j], pts[(j + 1) % m])
						if pt != null:
							ts.append(clamp((pt - a).dot(edge) / edge_len_sq, 0.0, 1.0))
			ts.sort()
			for k in range(ts.size() - 1):
				if ts[k + 1] - ts[k] < 1e-6:
					continue
				var mid = a + edge * ((ts[k] + ts[k + 1]) * 0.5)
				var outside = true
				for shape in nearby_shapes:
					if shape.shape_type == "poly" and Geometry.is_point_in_polygon(mid, shape.points):
						outside = false
						break
				if outside != keep_inside:
					result.append({"type": "seg", "a": a + edge * ts[k], "b": a + edge * ts[k + 1]})
	return result

static func merge_polygons_outline(pts_a: Array, pts_b: Array) -> Array:
	if pts_a.empty() or pts_b.empty():
		return []
	if not polygon_intersection_bounds(pts_a).intersects(polygon_intersection_bounds(pts_b), true):
		return []

	var shape_a = {"shape_type": "poly", "points": pts_a}
	var shape_b = {"shape_type": "poly", "points": pts_b}

	# Check whether the outlines actually cross each other.
	var edges_intersect = false
	var na = pts_a.size()
	var nb = pts_b.size()
	for i in range(na):
		for j in range(nb):
			if segment_segment_intersect(pts_a[i], pts_a[(i + 1) % na],
										 pts_b[j], pts_b[(j + 1) % nb]) != null:
				edges_intersect = true
				break
		if edges_intersect:
			break

	if not edges_intersect:
		# Check containment using a single representative vertex from each polygon.
		var a_in_b = Geometry.is_point_in_polygon(pts_a[0], pts_b)
		var b_in_a = Geometry.is_point_in_polygon(pts_b[0], pts_a)
		if a_in_b:
			return points_to_segs(pts_b)  # A absorbed by B → keep B outline
		if b_in_a:
			return points_to_segs(pts_a)  # B absorbed by A → keep A outline
		# Completely separate shapes — no merge.
		return []

	# Normal intersection: keep the outer ring of each polygon.
	var segs_a = clip_polygon_against_shapes(pts_a, [shape_b])
	var segs_b = clip_polygon_against_shapes(pts_b, [shape_a])

	# ── Pass 1: de-duplicate reverse-direction boundary segments ─────────────
	# When two polygon edges are collinear and Godot 3's is_point_in_polygon()
	# returns FALSE for boundary-midpoints, both copies of the shared-boundary
	# segment survive clip — but in opposite directions — causing chain_segments
	# to dead-end.  Remove from segs_b every segment whose reverse is in segs_a.
	var eps_sq = 0.25  # (0.5 px)²
	var deduped_b = []
	for sb in segs_b:
		var dup = false
		for sa in segs_a:
			if sa.a.distance_squared_to(sb.b) < eps_sq and \
					sa.b.distance_squared_to(sb.a) < eps_sq:
				dup = true
				break
		if not dup:
			deduped_b.append(sb)

	var all_segs = segs_a + deduped_b

	# ── Pass 2: bridge gaps caused by collinear shared boundaries ────────────
	# When two polygon edges are collinear and is_point_in_polygon() returns
	# TRUE for boundary-midpoints (the usual Godot 3 behaviour), BOTH copies of
	# the connector segment along the shared boundary are dropped.  The result
	# is an open-ended segment set that chain_segments_to_polygon cannot close.
	#
	# Detection: in a valid closed-polygon edge-set each vertex appears as a
	# segment-endpoint an even number of times.  Vertices with an odd count are
	# "open ends" that lost their partner connector.  We greedily pair them by
	# nearest distance and add a synthetic bridge segment for each pair.
	#
	# Example: two axis-aligned squares whose top boundaries share the same Y.
	#   seg[0]  (10365, 4093) → (9981, 4093)   ← B-top right portion
	#   seg[3]  (9858, 4093)  → (9474, 4093)   ← A-top left portion
	# Open ends: (9981, 4093) and (9858, 4093) — bridged to close the top.
	var EPS_VERTEX = 0.5  # matches chain_segments_to_polygon tolerance
	var pts_list  = []      # unique endpoint positions
	var valence   = []      # how many seg-ends touch each unique point
	for seg in all_segs:
		for pt in [seg.a, seg.b]:
			var found = -1
			for idx in range(pts_list.size()):
				if pts_list[idx].distance_squared_to(pt) < EPS_VERTEX * EPS_VERTEX:
					found = idx
					break
			if found == -1:
				pts_list.append(pt)
				valence.append(1)
			else:
				valence[found] += 1

	var open_ends = []
	for idx in range(pts_list.size()):
		if valence[idx] % 2 == 1:
			open_ends.append(pts_list[idx])

	if not open_ends.empty():
		var remaining = open_ends.duplicate()
		while remaining.size() >= 2:
			# Find the closest pair.
			var best_i = 0
			var best_j = 1
			var best_d = remaining[0].distance_squared_to(remaining[1])
			for ii in range(remaining.size()):
				for jj in range(ii + 1, remaining.size()):
					var d = remaining[ii].distance_squared_to(remaining[jj])
					if d < best_d:
						best_d = d
						best_i = ii
						best_j = jj
			all_segs.append({"type": "seg", "a": remaining[best_i], "b": remaining[best_j]})
			var hi = max(best_i, best_j)
			var lo = min(best_i, best_j)
			remaining.remove(hi)
			remaining.remove(lo)

	return all_segs

## Normalize all stored rings by containment, including legacy equal-winding holes.
static func normalized_contours(segs: Array) -> Array:
	var rings = split_segments_into_chains(segs)
	if rings.size() <= 1: return rings
	var pools = []
	var bounds = []
	for ring in rings:
		pools.append(PoolVector2Array(ring))
		bounds.append(polygon_intersection_bounds(ring))
	for i in range(rings.size()):
		var depth = 0
		for j in range(rings.size()):
			if i == j: continue
			# Inclusive bounds keep contours touching the enclosing ring eligible.
			if bounds[j].position.x > bounds[i].position.x or bounds[j].position.y > bounds[i].position.y or bounds[j].end.x < bounds[i].end.x or bounds[j].end.y < bounds[i].end.y: continue
			if Geometry.clip_polygons_2d(pools[i], pools[j]).empty() and not Geometry.clip_polygons_2d(pools[j], pools[i]).empty(): depth += 1
		if Geometry.is_polygon_clockwise(PoolVector2Array(rings[i])) != bool(depth % 2): rings[i].invert()
	return rings

static func compound_segments_to_polygon(segs: Array) -> Array:
	var rings = normalized_contours(segs)
	if rings.size() <= 1: return chain_segments_to_polygon(segs)
	# Preserve every ring in the legacy single-array contract. Paired connector edges
	# cancel under even-odd booleans; callers must use primitives for real boundaries.
	var combined = []
	for ring in rings:
		if ring.size() < 3: continue
		if combined.empty():
			combined = ring.duplicate()
		else:
			# ponytail: transport edges preserve area, not connectivity. Fill selects a
			# solid from normalized_contours; boundary operations use stored primitives.
			combined.append(combined[0])
			combined += ring
			combined.append(ring[0])
	return combined

## Native clipping can retain paired transport edges. They carry no boundary area.
static func remove_paired_edges(segs: Array) -> Array:
	var pending = {}
	var result = []
	for edge in segs:
		if edge.a == edge.b: continue
		if pending.get(edge.b, {}).has(edge.a):
			result[pending[edge.b][edge.a]] = null
			pending[edge.b].erase(edge.a)
		else:
			if not pending.has(edge.a): pending[edge.a] = {}
			pending[edge.a][edge.b] = result.size()
			result.append(edge)
	var boundary = []
	for edge in result:
		if edge != null: boundary.append(edge)
	return boundary

## Chain a flat list of {type:"seg", a:V2, b:V2} segments into a single ordered
## polygon vertex array.  Endpoints are matched within [eps] tolerance.
## Handles figure-8 / tangent unions where two closed loops share exactly one
## vertex: after the primary loop is closed, any unused edges that reconnect to
## a vertex already in [poly] are inserted as an in-and-out detour at that
## junction, producing a self-touching outline that draws both shapes.
## Returns Array[Vector2] suitable for draw_polyline() / points_to_segs(),
## or an empty array if the input is empty.
static func chain_segments_to_polygon(segs: Array, eps: float = 0.5) -> Array:
	var eps_sq = max(eps, 0.0) * max(eps, 0.0)
	# ponytail: greedy chaining remains O(E²); use endpoint buckets if profiling warrants it.
	if segs.empty():
		return []

	# Copy segment endpoints into a mutable list of [a, b, used] triplets.
	var edges = []
	for s in segs:
		if s.get("type", "") == "seg":
			edges.append({"a": s.a, "b": s.b, "used": false})
	if edges.empty():
		return []

	# Start the chain from the first edge.
	var poly = [edges[0].a, edges[0].b]
	edges[0].used = true

	var max_iter = edges.size() + 2
	for _i in range(max_iter):
		var tail = poly[poly.size() - 1]
		var found = -1
		var rev = false
		for i in range(edges.size()):
			if edges[i].used:
				continue
			if tail.distance_squared_to(edges[i].a) < eps_sq:
				found = i; rev = false; break
			if tail.distance_squared_to(edges[i].b) < eps_sq:
				found = i; rev = true; break
		if found == -1:
			break
		edges[found].used = true
		poly.append(edges[found].b if not rev else edges[found].a)

	# Drop the closing duplicate if the last point coincides with the first.
	if poly.size() > 1 and poly[0].distance_squared_to(poly[poly.size() - 1]) < eps_sq:
		poly.pop_back()

	# ── Figure-8 / tangent-touch continuation ───────────────────────────────
	# If unused edges remain (e.g. the second circle of a tangent pair), find
	# any vertex in poly that serves as a bridge to those edges and insert the
	# sub-chain as a detour: [..., T, <sub-loop>, T, ...].
	# This preserves the outline of both shapes in one continuous path.
	var any_unused = false
	for e in edges:
		if not e.used:
			any_unused = true
			break

	if any_unused:
		# Find poly vertex that connects to an unused edge (the tangent point).
		var bridge_poly_idx = -1
		var bridge_edge_idx = -1
		var bridge_rev      = false
		for pi in range(poly.size()):
			var pv = poly[pi]
			for ei in range(edges.size()):
				if edges[ei].used:
					continue
				if pv.distance_squared_to(edges[ei].a) < eps_sq:
					bridge_poly_idx = pi; bridge_edge_idx = ei; bridge_rev = false
					break
				if pv.distance_squared_to(edges[ei].b) < eps_sq:
					bridge_poly_idx = pi; bridge_edge_idx = ei; bridge_rev = true
					break
			if bridge_poly_idx != -1:
				break

		if bridge_poly_idx != -1:
			var bridge_pt = poly[bridge_poly_idx]
			# Trace the sub-loop back to bridge_pt.
			var sub = []
			edges[bridge_edge_idx].used = true
			sub.append(edges[bridge_edge_idx].b if not bridge_rev else edges[bridge_edge_idx].a)
			for _j in range(edges.size()):
				var stail = sub[sub.size() - 1]
				if stail.distance_squared_to(bridge_pt) < eps_sq:
					break  # sub-loop closed
				var sf = -1
				var sr = false
				for ei in range(edges.size()):
					if edges[ei].used:
						continue
					if stail.distance_squared_to(edges[ei].a) < eps_sq:
						sf = ei; sr = false; break
					if stail.distance_squared_to(edges[ei].b) < eps_sq:
						sf = ei; sr = true; break
				if sf == -1:
					break
				edges[sf].used = true
				sub.append(edges[sf].b if not sr else edges[sf].a)
			# Remove closing duplicate of bridge_pt at the end of sub.
			if sub.size() > 0 and sub[sub.size() - 1].distance_squared_to(bridge_pt) < eps_sq:
				sub.pop_back()
			# Insert: bridge_pt is already at bridge_poly_idx;
			# splice in [sub..., bridge_pt] right after it.
			sub.append(bridge_pt)
			var insert_idx = bridge_poly_idx + 1
			for k in range(sub.size()):
				poly.insert(insert_idx + k, sub[k])

	return poly

## Split a flat segment list into one or more disconnected open chains.
## Unlike chain_segments_to_polygon (which produces a single closed polygon),
## this function extracts every independent connected run of segments and
## returns them as separate Array[Vector2] polylines.
##
## Used by the Cut mode: after clipping a Shape's primitives against the cut
## shape, the remaining segments may form several disconnected runs — each run
## becomes its own Path marker.
##
## Returns Array of Array[Vector2].  Each inner array has >= 2 points.
## Closing duplicates (first == last within eps) are removed from each chain.
static func split_segments_into_chains(segs: Array, eps: float = 0.5) -> Array:
	var eps_sq = max(eps, 0.0) * max(eps, 0.0)
	# ponytail: greedy chaining remains O(E²); use endpoint buckets if profiling warrants it.
	if segs.empty():
		return []

	# Build a mutable list of {a, b, used} from the input segment list.
	var edges = []
	for s in segs:
		if s.get("type", "") == "seg":
			edges.append({"a": s.a, "b": s.b, "used": false})
	if edges.empty():
		return []

	var chains = []

	# Repeat until every edge has been consumed.
	for _outer in range(edges.size()):
		# Find the first unused edge to start a new chain.
		var start_idx = -1
		for i in range(edges.size()):
			if not edges[i].used:
				start_idx = i
				break
		if start_idx == -1:
			break  # All edges consumed.

		edges[start_idx].used = true
		var chain = [edges[start_idx].a, edges[start_idx].b]

		# Greedily extend the chain FORWARD by finding the next connected edge.
		for _inner in range(edges.size()):
			var tail = chain[chain.size() - 1]
			var found = -1
			var rev   = false
			for i in range(edges.size()):
				if edges[i].used:
					continue
				if tail.distance_squared_to(edges[i].a) < eps_sq:
					found = i; rev = false; break
				if tail.distance_squared_to(edges[i].b) < eps_sq:
					found = i; rev = true;  break
			if found == -1:
				break  # No continuation — chain ends here.
			edges[found].used = true
			chain.append(edges[found].b if not rev else edges[found].a)

		# Greedily extend the chain BACKWARD (prepend) to handle arcs that
		# wrap around the segment-array boundary.  Without this step, a single
		# arc stored as [..., V62, V63, V0, V1, ...] would be split in two
		# because greedy-forward starts at V0 and cannot reach back to V63.
		#
		# rev=false: edge.b == head  →  the edge A→B naturally arrives at head;
		#             prepend A (new head).
		# rev=true:  edge.a == head  →  the edge A→B starts at head (reversed
		#             usage); prepend B (new head).
		for _inner in range(edges.size()):
			var head = chain[0]
			var found = -1
			var rev   = false
			for i in range(edges.size()):
				if edges[i].used:
					continue
				if head.distance_squared_to(edges[i].b) < eps_sq:
					found = i; rev = false; break  # edge.b == head → prepend edge.a
				if head.distance_squared_to(edges[i].a) < eps_sq:
					found = i; rev = true;  break  # edge.a == head → prepend edge.b
			if found == -1:
				break  # No extension backward — head is a true open end.
			edges[found].used = true
			chain.insert(0, edges[found].a if not rev else edges[found].b)

		# Remove closing duplicate (chain loops back to its own start).
		if chain.size() > 1 and chain[0].distance_squared_to(chain[chain.size() - 1]) < eps_sq:
			chain.pop_back()

		if chain.size() >= 2:
			chains.append(chain)

	return chains
