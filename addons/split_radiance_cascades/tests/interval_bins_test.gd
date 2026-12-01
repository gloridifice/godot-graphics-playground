extends SceneTree
## Exercise the shipped gather / deposit / merge kernels on controlled rays. A
## rendered average cannot distinguish a missing direction from a valid black one,
## or two full deposits from two complementary ones in a uniform lighting field.
const ShaderFile := preload("../shaders/cascades.glsl")
var _owned: Array[RID] = []
var _failures := 0

func _initialize() -> void:
	if not RenderingServer.get_rendering_device():
		push_error("interval_bins_test requires a real RenderingDevice")
		quit(2)
		return
	root.unfocusable = true
	RenderingServer.call_on_render_thread(_run)

func _zeros(size: int) -> PackedByteArray:
	var bytes := PackedByteArray()
	bytes.resize(size)
	return bytes

func _run() -> void:
	var rd := RenderingServer.get_rendering_device()
	_run_case(rd, false)
	_run_case(rd, true)
	print("Split RC directional bins: %d failure(s)" % _failures)
	quit.call_deferred(1 if _failures else 0)

func _run_case(rd: RenderingDevice, fog: bool) -> void:
	var params := _zeros(352)
	if fog:
		params.encode_float(240, log(2.0)) # T(1m)=1/2, T(2m)=1/4
		params.encode_float(252, 24.0)
		params.encode_float(284, 1.0)
	# World origin lies one quarter of the way through the log-distance fade.
	params.encode_float(112, pow(2.0,0.65+0.35*0.25)) # camera translation x
	for c in 4:
		params.encode_u32(128+c*4,8) # one 8-way bucket per level
		params.encode_u32(144+c*4,c*8)
		params.encode_u32(160+c*4,[0,64,320,1344][c])
		params.encode_float(176+c*4,1.0)
		params.encode_u32(192+c*4,[3,1,1,1][c]) # three one-pixel tiles, frame 1
	var incoming := PackedVector4Array([
		Vector4(0,0,0,0.1), Vector4(0,0,0,8),  # C0 direction 1: black opaque hit
		Vector4(0,0,0,9.0), Vector4(0,0,0,16), # C0 direction 2: crossed interval
		Vector4(0,0,0,0.1), Vector4(3,0,0,24), # C0 direction 3: emissive hit
	])
	var bins := _zeros(5440*64)
	for b in range(64,320): # all C1 directions share the same known red background
		bins.encode_float(b*64+48,2.0)
		bins.encode_float(b*64+60,1.0)
	var volume := _zeros(32)
	if fog:
		for i in 3: # No volume-bank rays; inject one local scatter estimate on ray 1.
			incoming.append(Vector4(0,0,0,-1))
			incoming.append(Vector4.ZERO)
		var direction := Vector4(1,0,0,0)
		volume = PackedVector4Array([
			Vector4(0,0,0,-1), direction,
			Vector4(1,0,0,0.5), direction,
			Vector4(0,0,0,-1), direction,
		]).to_byte_array()
	var ids: Array[RID] = [rd.uniform_buffer_create(352,params)]
	for data: PackedByteArray in [_zeros(32*16),_zeros(64),_zeros(32*4),bins,incoming.to_byte_array(),_zeros(64),_zeros(64),_zeros(64),_zeros(64)]:
		ids.append(rd.storage_buffer_create(data.size(),data))
	_owned.append_array(ids)
	var fmt := RDTextureFormat.new()
	fmt.width = 1
	fmt.height = 1
	fmt.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
	fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	var sampler := rd.sampler_create(RDSamplerState.new())
	_owned.append(sampler)
	for i in 5:
		var texture := rd.texture_create(fmt,RDTextureView.new())
		ids.append(texture)
		_owned.append(texture)
	ids.append(ids[9]) # Empty shadow tile header for this lightless fixture.
	ids.append(rd.storage_buffer_create(volume.size(),volume))
	_owned.append(ids.back())
	var uniforms: Array[RDUniform] = []
	for i in ids.size():
		var u := RDUniform.new()
		u.binding = i
		u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		if i == 0: u.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
		elif i == 10 or i == 11 or i == 13:
			u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
			u.add_id(sampler)
		elif i == 12 or i == 14: u.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
		u.add_id(ids[i])
		uniforms.append(u)
	var shader := rd.shader_create_from_spirv(ShaderFile.get_spirv())
	var pipeline := rd.compute_pipeline_create(shader)
	var bindings := rd.uniform_set_create(uniforms,shader,0)
	for stage in [2,3,4,5]: # gather two C0 slots, allocate parents, split rays, merge C0
		var list := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(list,pipeline)
		rd.compute_list_bind_uniform_set(list,bindings,0)
		rd.compute_list_set_push_constant(list,PackedInt32Array([stage,0,0,0]).to_byte_array(),16)
		rd.compute_list_dispatch(list,2 if stage == 5 else 1,1,1)
		rd.compute_list_end()
	var slots := rd.buffer_get_data(ids[1],0,8*16)
	var result := rd.buffer_get_data(ids[4],0,64*64)
	var levels := 0
	for id in 8:
		var key := slots.decode_u32(id*16)
		if key == 0: continue
		var level := (key-1)>>27
		levels |= 1<<level
		var expected_mass := 0.84375 if level == 0 else 0.15625 # complementary smoothstep weights
		for d in 4:
			var offset := (id*8+d)*64
			var red := result.decode_float(offset+48)
			var weight := result.decode_float(offset+60)
			var expected_red: float = [0.0,0.0,2.0,3.0][d]
			var expected_t := 0.0
			if d == 2:
				expected_t = pow(0.5,1 << level) if fog else 1.0
				if fog: expected_red = sqrt(0.5) + 2.0*expected_t
			elif d == 3 and fog:
				expected_red *= pow(0.5,0.1)
			var transmission := result.decode_float(offset+44)
			var expected_weight := 0.0 if d == 0 else expected_mass
			var label: String = ["unsampled","blocked","transmitted","emissive"][d]
			_check(absf(red-expected_red) < 0.01 and absf(weight-expected_weight) < 0.005 and absf(transmission-expected_t) < 0.0003,
				"fog=%s LOD %d %s: red=%.3f weight=%.3f T=%.4f (expected %.3f / %.3f / %.4f)" % [fog,level,label,red,weight,transmission,expected_red,expected_weight,expected_t])
	_check(levels == 3,"both overlapping LODs contributed")
	if fog:
		# C1 deposit is still intact; its transmission must exclude C0.
		var parents := rd.buffer_get_data(ids[1],8*16,8*16)
		var outer := rd.buffer_get_data(ids[4],64*64,256*64)
		var checked := 0
		for id in 8:
			var key := parents.decode_u32(id*16)
			if key == 0: continue
			var level := (key-1)>>27
			var offset := (id*32+4)*64 # ray 1: finest direction 16, ancestor 4
			var mass := outer.decode_u32(offset+16)
			var t := float(outer.decode_u32(offset+12))/maxf(1,mass*64)
			var expected_t := pow(0.5,3 << level)
			_check(mass > 0 and absf(t-expected_t) < 0.0003,"C1 LOD %d local transmission %.5f (expected %.5f)" % [level,t,expected_t])
			checked |= 1<<level
		_check(checked == 3,"both outer LODs received the crossing ray")
	for rid: RID in [bindings,pipeline,shader]: rd.free_rid(rid)
	for rid in _owned: rd.free_rid(rid)
	_owned.clear()

func _check(ok: bool, message: String) -> void:
	if ok: print("PASS: ",message)
	else:
		_failures += 1
		push_error(message)
