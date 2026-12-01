extends SceneTree
## Run with --script res://addons/cortao/benchmark.gd [-- quality OUTPUT_DIR].
const Demo := preload("demo.tscn")
var viewport := SubViewport.new()
var scene: Node3D
const AO := preload("cortao.gd")
var ao: AO
var rows := [[],[],[],[],[]]
var collecting := false

func _initialize() -> void: _run.call_deferred()

func _run() -> void:
	if not RenderingServer.get_rendering_device():
		push_error("A real Forward+ device is required")
		quit(2)
		return
	root.unfocusable = true
	viewport.size = Vector2i(640,360)
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(viewport)
	scene = Demo.instantiate()
	viewport.add_child(scene)
	scene.get_node("HUD").hide()
	ao = scene.get_node("WorldEnvironment").compositor.compositor_effects[0]
	var args := OS.get_cmdline_user_args()
	var compare := args.has("ring95") or args.has("depth95") or args.has("variance95")
	scene.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	ao.temporal = compare or args.has("temporal")
	if compare:
		ao.history_weight_limit = 0.95
		ao.denoise = not args.has("no-spatial")
	var paired_modes := [0,3] if args.has("b8") else [2,3]
	if args.has("depth") or args.has("depth95"):
		paired_modes = [0,1,2,AO.NEAR_HEAVY,AO.FAR_HEAVY]
	if args.size()>=2 and args[0]=="variance95":
		await _variance(args[1],paired_modes)
		return
	if args.size()==2 and args[0]=="quality":
		await _quality(args[1])
		return
	ao.denoise = (compare and not args.has("no-spatial")) or args.has("denoise") # No args reproduces the original raw benchmark.
	ao.profile = true
	ao.measured.connect(_sample)
	var vp := viewport.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(vp,true)
	print("GPU ms: width,height,variant,repeat,n_main,n_view,main50,main95,ao50,ao95,viewport50,viewport95,filter50,filter95,temporal50,temporal95; denoise=",ao.denoise," temporal=",ao.temporal)
	for size: Vector2i in [Vector2i(1920,1080),Vector2i(2560,1440)]:
		viewport.size = size
		for repeat in 2:
			var modes := paired_modes.duplicate() if compare else [0,1,2,3]
			if repeat==1: modes.reverse()
			for mode in modes:
				ao.variant = mode
				for i in 144: # 48 warm-up frames, then two identical 48-frame paths
					scene.pose(TAU*(i%48)/48.0)
					if i==48:
						rows = [[],[],[],[],[]]
						collecting = true
					await RenderingServer.frame_post_draw
					var gpu := RenderingServer.viewport_get_measured_render_time_gpu(vp)
					if collecting and gpu>0: rows[2].append(gpu)
				collecting = false
				if rows[0].size()<80 or rows[2].size()<80:
					push_error("Missing GPU timing series: %s / %s" % [rows[0].size(),rows[2].size()])
					quit(2)
					return
				var out := "%d,%d,%d,%d,%d,%d" % [size.x,size.y,mode,repeat,rows[0].size(),rows[2].size()]
				for series: Array in rows:
					series.sort()
					out += ",%.3f,%.3f" % [series[series.size()/2],series[ceili(series.size()*.95)-1]]
				print(out)
	quit()

# Matched, uninterrupted 64-frame seed cycles after 128 warm-up frames.
# Capture both final displayed color (no HUD) and post-temporal linear AO.
func _variance(dir: String, modes: Array) -> void:
	DirAccess.make_dir_recursive_absolute(dir)
	viewport.size = Vector2i(1920,1080)
	for route in ["static","moving"]:
		for mode in modes:
			# Discard old history and align seed index zero to the first pose.
			ao.temporal = false
			await RenderingServer.frame_post_draw
			ao.variant = mode
			ao.temporal = true
			var prefix := dir.path_join("%s_%d" % [route,mode])
			var color := FileAccess.open(prefix+".rgb",FileAccess.WRITE)
			var raw := FileAccess.open(prefix+".rg8",FileAccess.WRITE)
			for i in 192:
				scene.pose(TAU*float(i%64)/64. if route=="moving" else 0.)
				await RenderingServer.frame_post_draw
				if i<128: continue
				var image := viewport.get_texture().get_image()
				image.convert(Image.FORMAT_RGB8)
				color.store_buffer(image.get_data())
				RenderingServer.call_on_render_thread(_append_ao.bind(raw))
			await RenderingServer.frame_post_draw
			raw.close()
			color.close()
			print("Captured: ",prefix)
	quit()

func _append_ao(file: FileAccess) -> void:
	file.store_buffer(ao.rd.texture_get_data(ao.last_ao,0))

func _sample(main: float,total: float,filter_ms: float,temporal_ms: float) -> void:
	if collecting:
		rows[0].append(main)
		rows[1].append(total)
		rows[3].append(filter_ms if ao.denoise else 0.0)
		rows[4].append(temporal_ms if ao.temporal else 0.0)

func _box(position: Vector3,size: Vector3) -> MeshInstance3D:
	var mesh := MeshInstance3D.new()
	mesh.mesh = BoxMesh.new()
	mesh.mesh.size = size
	scene.add_child(mesh)
	mesh.position = position
	return mesh

func _quality(dir: String) -> void:
	DirAccess.make_dir_recursive_absolute(dir)
	# Odd dimensions also exercise the last workgroup. Raw linear RG8, before display.
	# The replay supplies render poses, not physics ticks. Every variant must
	# evaluate the same camera pose, independent of the CPU/readback cadence.
	scene.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	viewport.size = Vector2i(641,361)
	for subject in ["sponza","contacts"]:
		ao.temporal = false
		var mover: MeshInstance3D
		if subject=="contacts":
			scene.get_node("Palace").hide()
			scene.get_node("Curtains").hide()
			_box(Vector3(0,-.2,0),Vector3(8,.4,7))
			_box(Vector3(0,1.5,-2),Vector3(8,3,.2))
			mover = _box(Vector3(-1,.6,0),Vector3(1,1.2,1))
			_box(Vector3(.8,.68,.1),Vector3(.08,1,.08))
			scene.origin = Transform3D(Basis.IDENTITY,Vector3(0,1.8,3.8)).looking_at(Vector3(0,.65,0))
		for pose_index in 6:
			scene.pose(pose_index*.045)
			# 0..4 are raw baseline/ring/reference; 5,6 filter the same B32/ring.
			for mode in 7:
				ao.variant = mode if mode < 5 else mode-3
				ao.denoise = mode >= 5
				for seed_index in (8 if mode == 4 else 1):
					ao.sample_seed = 12345 + 2654435761 * seed_index & 0xffffffff
					for i in 4: await RenderingServer.frame_post_draw
					var file := dir.path_join("%s_%d_%d_%d.rg8" % [subject,pose_index,mode,seed_index])
					RenderingServer.call_on_render_thread(_save.bind(file))
					await RenderingServer.frame_post_draw
					if FileAccess.get_file_as_bytes(file).size()!=641*361*2:
						push_error("Incomplete raw AO capture: "+file)
						quit(2)
						return
		# Replay at one pose per rendered frame; don't let the history settle at
		# each waypoint. Readbacks are queued AFTER drawing, outside profiling.
		scene.pose(0)
		ao.variant = 2
		ao.denoise = true
		ao.temporal = true
		for i in 24: await RenderingServer.frame_post_draw
		for pose_index in 6:
			scene.pose(pose_index*.045)
			await RenderingServer.frame_post_draw
			RenderingServer.call_on_render_thread(_save.bind(dir.path_join("%s_%d_7_0.rg8" % [subject,pose_index])))
		if not mover:
			# Same seed and pose: a hard cut must not reuse the old view, even
			# where both images happen to contain near-coplanar floor geometry.
			scene.get_node("Camera3D").translate_object_local(Vector3(3.0,0,0))
			await RenderingServer.frame_post_draw
			RenderingServer.call_on_render_thread(_save.bind(dir.path_join("cut.rg8")))
			ao.temporal = false
			for i in 4: await RenderingServer.frame_post_draw
			RenderingServer.call_on_render_thread(_save.bind(dir.path_join("cut_spatial.rg8")))
		if mover:
			# Fixed camera, moving foreground exposes the slab behind it. Capture
			# the first moved frame and an independent settled reference at that pose.
			mover.position.x += 1.25
			await RenderingServer.frame_post_draw
			RenderingServer.call_on_render_thread(_save.bind(dir.path_join("uncover.rg8")))
			ao.temporal = false
			ao.variant = 4
			ao.denoise = false
			for s in 8:
				ao.sample_seed = (12345 + 2654435761*s) & 0xffffffff
				for i in 4: await RenderingServer.frame_post_draw
				RenderingServer.call_on_render_thread(_save.bind(dir.path_join("uncover_ref_%d.rg8" % s)))
	await RenderingServer.frame_post_draw
	print("Linear AO captures in ",dir)
	quit()

func _save(path: String) -> void:
	var file := FileAccess.open(path,FileAccess.WRITE)
	file.store_buffer(ao.rd.texture_get_data(ao.last_ao,0))
