extends SceneTree
## Real HDR compositor output after display conversion; no native GI or fog.
const RC := preload("../split_radiance_cascades.gd")
var _failures := 0
var _geometry: Node3D
var _camera: Camera3D
var _gi: RC

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	var rd := RenderingServer.get_rendering_device()
	var hardware := OS.get_cmdline_user_args().has("--prefer-hardware-trace")
	if not rd or RenderingServer.get_current_rendering_method() != "forward_plus" or \
			(hardware and not rd.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE)):
		push_error("volumetric_test requires real Forward+ and the requested tracing backend")
		quit(2)
		return
	root.unfocusable = true
	root.size = Vector2i(360,240)
	root.content_scale_mode = Window.CONTENT_SCALE_MODE_DISABLED
	var scene := Node3D.new()
	root.add_child(scene)
	current_scene = scene
	_geometry = Node3D.new()
	_geometry.name = "Geometry"
	scene.add_child(_geometry)
	_geometry.position = Vector3(9,3,-12)
	var world := WorldEnvironment.new()
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.BLACK
	env.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	world.environment = env
	scene.add_child(world)
	_camera = Camera3D.new()
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.size = 2.8
	scene.add_child(_camera)
	_camera.current = true
	_gi = RC.new()
	_gi.prefer_hardware_trace = hardware
	_gi.source_root = ^"../../Geometry"
	_gi.probe_spacing = 0.35
	_gi.first_interval = 0.35
	_gi.ray_stride = 4
	_gi.multi_bounce = false
	world.add_child(_gi)
	await _absorption_and_indirect()
	await _shadow_and_height()
	print("Volumetric SRC (%s): %d failure(s)" % ["hardware" if hardware else "software",_failures])
	quit(1 if _failures else 0)

func _absorption_and_indirect() -> void:
	var floor_mesh := _box(Vector3(0,-0.1,0),Vector3(8,0.2,8),StandardMaterial3D.new())
	_box(Vector3(0,3.4,0),Vector3(8,0.1,8),_emitter(Color.RED,1.6))
	_camera.position = _geometry.position+Vector3(0,0.7,0)
	_camera.look_at(_geometry.position,Vector3.BACK)
	# Indirect-only bypasses camera compositing: the observed loss must come
	# from the surface GI ray, not from fog on the camera-to-floor segment.
	_gi.view = RC.View.INDIRECT_ONLY
	var baseline := _center(await _image(45))
	_gi.volumetric_density = 0.6
	_gi.volumetric_albedo = Color.BLACK
	_gi.volumetric_direct_strength = 0.0
	_gi.volumetric_enabled = true
	var absorbed := _center(await _image(45))
	_check(baseline.r > 0.25 and absorbed.r > 0.01 and absorbed.r < 0.57*baseline.r,
		"pure absorption reduces off-camera emitter's surface GI: %s -> %s" % [baseline,absorbed])
	_gi.volumetric_density = 0.0
	var zero_density := _center(await _image(45))
	_check(absf(zero_density.r-baseline.r) < 0.035,"zero density restores surface GI: %s" % zero_density)
	_gi.multi_bounce = true # The floor gives primary rays actual secondary hit origins.
	_gi.volumetric_density = 0.27
	_gi.volumetric_albedo = Color(0.96,0.96,0.96)
	var bounced := _center(await _image(45))
	_check(is_finite(bounced.r) and bounced.r > 0.1,"real surface bounce coexists with the volume bank: %s" % bounced)
	floor_mesh.hide() # Now the camera looks at black sky below the unseen emitter.
	_gi.rebuild()
	_gi.view = RC.View.VOLUMETRIC_ONLY
	_gi.volumetric_max_distance = 5.0
	_gi.volumetric_anisotropy = 0.0
	var red := _center(await _image(60))
	_gi.volumetric_gi_strength = 0.0
	var no_gi := _center(await _image(12))
	_check(red.r > 0.09 and red.g+red.b < 0.03 and no_gi.r < 0.015,
		"lightless volume gets red from off-camera probe hits with multi-bounce active: %s vs GI off %s" % [red,no_gi])

func _shadow_and_height() -> void:
	for mesh in _geometry.get_children(): mesh.free()
	_camera.position = _geometry.position+Vector3(0,0,2)
	_camera.rotation = Vector3.ZERO
	var roof := _box(Vector3(-0.85,0.65,0),Vector3(1.25,0.12,4.4),StandardMaterial3D.new())
	var backing := _box(Vector3(0,0,-2.5),Vector3(5,3.5,0.1),_emitter(Color.WHITE,0.6))
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees.x = -90.0
	sun.light_energy = 2.5
	_geometry.add_child(sun)
	_gi.rebuild()
	_gi.volumetric_direct_strength = 1.0
	_gi.volumetric_density = 0.3
	_gi.volumetric_max_distance = 4.0
	var shadowed := await _image(40)
	var left := _at(shadowed,Vector3(-0.85,0,0))
	var right := _at(shadowed,Vector3(0.85,0,0))
	# A conventional alpha-blended surface decal must not darken the fog-only
	# output. It has no opaque depth of its own and does not cast shadows.
	var decal := MeshInstance3D.new()
	var quad := QuadMesh.new()
	quad.size = Vector2(0.45,0.45)
	decal.mesh = quad
	decal.position = Vector3(0.85,0,-2.43)
	decal.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var decal_material := StandardMaterial3D.new()
	decal_material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	decal_material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	decal_material.albedo_color = Color(0,0,0,0.85)
	decal.material_override = decal_material
	_geometry.add_child(decal)
	var fog_over_decal := _at(await _image(8),Vector3(0.85,0,0))
	_check(right.r > 0.06 and absf(fog_over_decal.r-right.r) < 0.012,
		"transparent decal does not overwrite the fog-only output: %s -> %s" % [right,fog_over_decal])
	decal.queue_free()
	roof.hide()
	_gi.rebuild()
	var unblocked := _at(await _image(30),Vector3(-0.85,0,0))
	_check(right.r > 0.06 and left.r < right.r*0.35 and absf(right.r-unblocked.r) < 0.04,
		"occluder shadows the medium, not the camera ray: shadow %s, lit %s, unblocked %s" % [left,right,unblocked])
	# Analytic camera extinction on a flat, uniform light source at equal range.
	sun.hide()
	backing.material_override.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	backing.material_override.albedo_color = Color(0.6,0.6,0.6)
	backing.material_override.emission_enabled = false
	_gi.rebuild()
	_gi.view = RC.View.COMPOSITE
	_gi.volumetric_albedo = Color.BLACK
	_gi.volumetric_height_falloff = 2.0
	_gi.volumetric_base_height = 0.0
	var height := await _image(12)
	var low := _at(height,Vector3(0,-0.85,0)).srgb_to_linear().r
	var high := _at(height,Vector3(0,0.85,0)).srgb_to_linear().r
	_gi.volumetric_enabled = false
	var clear := await _image(12)
	var ref := _at(clear,Vector3(0,-0.85,0)).srgb_to_linear().r
	var ref_high := _at(clear,Vector3(0,0.85,0)).srgb_to_linear().r
	_check(ref > 0.1 and absf(ref_high-ref) < 0.01 and absf(low/ref-exp(-1.2)) < 0.035 and
			absf(high/ref-exp(-1.2*exp(-1.7))) < 0.035,
		"height fog matches Beer-Lambert and disable restores uniform background: low %.3f high %.3f reference %.3f/%.3f" % [low,high,ref,ref_high])

func _emitter(tint: Color, energy: float) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color.BLACK
	mat.emission_enabled = true
	mat.emission = tint
	mat.emission_energy_multiplier = energy
	return mat

func _box(pos: Vector3, size: Vector3, mat: StandardMaterial3D) -> MeshInstance3D:
	var mesh := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = size
	mesh.mesh = box
	mesh.material_override = mat
	mesh.position = pos
	_geometry.add_child(mesh)
	return mesh

func _image(frames: int) -> Image:
	for i in frames: await RenderingServer.frame_post_draw
	return root.get_texture().get_image()

func _at(img: Image, point: Vector3) -> Color:
	return _patch(img,Vector2i(_camera.unproject_position(_geometry.to_global(point))))

func _center(img: Image) -> Color:
	return _patch(img,img.get_size()/2)

func _patch(img: Image, pixel: Vector2i) -> Color:
	var sum := Color(0,0,0,0)
	for y in range(-4,5):
		for x in range(-4,5): sum += img.get_pixelv(pixel+Vector2i(x,y))
	return sum/81.0

func _check(ok: bool, message: String) -> void:
	if ok: print("PASS: ",message)
	else:
		_failures += 1
		push_error(message)
