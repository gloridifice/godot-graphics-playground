extends SceneTree
## Run with Forward+: godot --resolution 640x360 -s tests/crosslight_hull_test.gd
const Effect := preload("res://addons/crosslight_hull/effect.gd")

func _initialize() -> void:
	_run.call_deferred()

func _box(parent: Node3D, center: Vector3, size: Vector3) -> void:
	var instance := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	instance.mesh = mesh
	instance.position = center
	parent.add_child(instance)

func _run() -> void:
	if not RenderingServer.get_rendering_device():
		push_error("Requires a GPU viewport")
		quit(2)
		return
	root.unfocusable = true
	root.content_scale_mode = Window.CONTENT_SCALE_MODE_DISABLED
	var scene := Node3D.new()
	root.add_child(scene)
	_box(scene,Vector3(0,-0.5,0),Vector3(20,1,20))
	_box(scene,Vector3(0,2,0),Vector3.ONE)
	var camera := Camera3D.new()
	scene.add_child(camera)
	camera.look_at_from_position(Vector3(0,6,8),Vector3.ZERO)
	var sun := DirectionalLight3D.new()
	scene.add_child(sun)
	var world := WorldEnvironment.new()
	scene.add_child(world)
	var effect := Effect.new()
	if not effect.capture(scene):
		push_error("Could not capture box casters")
		quit(1)
		return
	var chain := Compositor.new()
	chain.compositor_effects = [effect]
	world.compositor = chain
	var failed := false
	# The ray through the suspended cube hits y=0 two light vectors away.
	# Cross the camera's light-direction fold and also exercise a tangent sun.
	for direction: Vector3 in [Vector3(1,1,0),Vector3(-1,1,-1.25),Vector3(1,1,-0.75)]:
		sun.look_at(-direction)
		effect.sun_direction = direction.normalized()
		for frame in 3: await RenderingServer.frame_post_draw
		var image := root.get_texture().get_image()
		var shadow := Vector3(0,2,0)-2*direction
		var lit := Vector3(-shadow.x,0,shadow.z)
		var dark := image.get_pixelv(Vector2i(camera.unproject_position(shadow))).get_luminance()
		var bright := image.get_pixelv(Vector2i(camera.unproject_position(lit))).get_luminance()
		print(effect.status,"  shadow / lit: ",dark," / ",bright)
		if bright < 0.3 or dark > bright*0.2:
			push_error("Wrong ground visibility for sun %s" % direction)
			failed = true
	world.compositor = null
	RenderingServer.call_on_render_thread(effect.close)
	quit(int(failed))
