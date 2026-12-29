extends RefCounted
## All planes are row vectors in camera space (-Z forward).
const SIZE := Vector2i(2048, 1024)

class Face:
	var time: Vector4
	var matrix: Projection
	var tile: Rect2i
	var hits := 0

var faces: Array[Face] = []
var knee: float
var depth_scale: float
var diagonal := false

func build(view: Transform3D, projection: Projection, sun: Vector3, probes: TriangleMesh,
		far_z: float, radius: float, allow_diagonal: bool) -> void:
	var near_point := projection.inverse() * Vector4(0, 0, 1, 1)
	var n := -near_point.z / near_point.w
	var f := far_z
	var sx := 1.0 / absf(projection.x.x)
	var sy := 1.0 / absf(projection.y.y)
	var samples := PackedVector4Array()
	var a_sum := 0.0
	var b_sum := 0.0
	for j in 7:
		for i in 11:
			var ray := Vector3(sx * ((2*i+1)/11.0-1), sy * ((2*j+1)/7.0-1), -1)
			var hit := probes.intersect_segment(view * (ray*n), view * (ray*f))
			if hit.is_empty(): continue
			var z := clampf(-(view.inverse() * Vector3(hit.position)).z, n, f)
			var a := (f-z)/(f-n)
			var b := f*(1.0-a)
			a_sum += a*a/z
			b_sum += b*b/z
			samples.append(Vector4(ray.x*z, ray.y*z, -z, 1))
	knee = clampf(sqrt(b_sum/a_sum) if a_sum > 1e-8 else 8.0, n, f)
	var light := view.basis.inverse() * sun.normalized()
	var l := Vector4(light.x, light.y, light.z, 0)
	# Fold only the exit direction. Depth must still increase away from the sun.
	var d := -l if l.z < 0 else l
	var x := Vector4(1.0/sx, 0, 0, 0)
	var y := Vector4(0, 1.0/sy, 0, 0)
	var w := Vector4(0, 0, -(f-knee)/(f-n), f*(knee-n)/(f-n))
	var z_axis := Vector4(0, 0, -(f+knee)/(f-n), -f*(knee+n)/(f-n))
	depth_scale = 0.49*knee/radius
	var depth := -l*depth_scale
	_add(Vector4(0,0,1,n), d, x, y, depth, w)
	for sign_value: float in [1.0, -1.0]:
		_add(x*sign_value-w, d, y, z_axis, depth, w)
		_add(y*sign_value-w, d, x, z_axis, depth, w)
	if allow_diagonal and faces.size() > 1:
		_try_diagonal(x, y, z_axis, w, d, depth, n, f, sx, sy)
	_pack(samples)

func _add(plane: Vector4, d: Vector4, u: Vector4, v: Vector4, depth: Vector4, w: Vector4) -> void:
	if plane.dot(d) <= 1e-6: return
	var face := Face.new()
	face.time = -plane / plane.dot(d)
	# Evaluate u,v,w at p + tD. They are constant along a light ray, so the
	# hardware depth comparison is linear there even after perspective division.
	var denominator := w + face.time*w.dot(d)
	face.matrix = _rows(u+face.time*u.dot(d), v+face.time*v.dot(d), depth+0.5*denominator, denominator)
	faces.append(face)

func _rows(a: Vector4, b: Vector4, c: Vector4, d: Vector4) -> Projection:
	var m := Projection()
	for i in 4: m[i] = Vector4(a[i], b[i], c[i], d[i])
	return m

func _try_diagonal(x: Vector4, y: Vector4, z: Vector4, w: Vector4, d: Vector4,
		depth: Vector4, n: float, f: float, sx: float, sy: float) -> void:
	var axis := Vector2(x.dot(d), y.dot(d)).normalized()
	var k := absf(axis.x)+absf(axis.y)
	if k < 1e-6: return
	var h := (x*axis.x+y*axis.y)/k-w
	if h.dot(d) <= 1e-6: return
	var t := -h/h.dot(d)
	var u := (y*axis.x-x*axis.y)/k
	var lo := Vector2.INF
	var hi := -Vector2.INF
	for distance: float in [n, f]:
		for cx: float in [-sx,sx]:
			for cy: float in [-sy,sy]:
				var p := Vector4(cx*distance,cy*distance,-distance,1)
				var hit := p+d*t.dot(p)
				if w.dot(hit) < 0.62*knee: return
				var uv := Vector2(u.dot(hit),z.dot(hit))/w.dot(hit)
				lo = lo.min(uv)
				hi = hi.max(uv)
	var extent := hi-lo
	if extent.x*extent.y > 6.5 or minf(extent.x,extent.y) < 1e-5: return
	faces.clear()
	diagonal = true
	depth_scale *= 0.62
	_add(h,d,(2*u-w*(hi.x+lo.x))/extent.x,(2*z-w*(hi.y+lo.y))/extent.y,depth*0.62,w)

func _pack(samples: PackedVector4Array) -> void:
	for p in samples:
		var winner := faces[0]
		for face in faces:
			if face.time.dot(p) < winner.time.dot(p): winner = face
		winner.hits += 1
	var remaining := Rect2i(Vector2i.ZERO, SIZE)
	var budget := 1.0
	for face in faces:
		face.tile = remaining
		if face == faces.back(): break
		var share := float(face.hits)/samples.size() if not samples.is_empty() else 1.0/faces.size()
		var weight := 0.45/faces.size()+0.55*share
		var axis := remaining.size.max_axis_index()
		var width := roundi(remaining.size[axis]*weight/budget)
		face.tile.size[axis] = width
		remaining.position[axis] += width
		remaining.size[axis] -= width
		budget -= weight
