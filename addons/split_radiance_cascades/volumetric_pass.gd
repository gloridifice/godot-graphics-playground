@tool
extends RefCounted
## Render-thread Froxel texture ownership, reprojection and dispatch.
const ShaderFile := preload("shaders/volumetric.glsl")
const HardwareTrace := preload("hardware_trace.gd")
const Profiler := preload("stage_profiler.gd")
const DIMS := Vector3i(64,36,32)
enum Stage { LIGHT, INTEGRATE, APPLY }
var _rd: RenderingDevice
var _shader: RID
var _pipeline: RID
var _sampler: RID
var _textures: Array[RID] = [] # two light fields, then the integrated field
var _next := 0
var _target: RID
var _size := Vector2i.ZERO
var _camera := Transform3D.IDENTITY
var _lens := Vector4.ZERO
var _clip := Projection()

func reset() -> void:
	_target = RID()

func previous_clip(target: RID, size: Vector2i, camera: Transform3D, projection: Projection, clip: Projection, reach: float) -> PackedByteArray:
	var lens := Vector4(projection.x.x,projection.y.y,projection.z.z,projection.w.z)
	var reuse := _target == target and size == _size and lens.is_equal_approx(_lens) and \
		camera.origin.distance_to(_camera.origin) < minf(4.0,reach*0.25) and \
		camera.basis.z.dot(_camera.basis.z) > 0.8 and camera.basis.y.dot(_camera.basis.y) > 0.8
	var previous := PackedByteArray()
	if reuse:
		previous = PackedVector4Array([_clip.x,_clip.y,_clip.z,_clip.w]).to_byte_array()
	else:
		previous.resize(64)
	_target = target
	_size = size
	_camera = camera
	_lens = lens
	_clip = clip
	return previous

func _initialize(rd: RenderingDevice) -> bool:
	if _pipeline.is_valid(): return true
	_rd = rd
	var spirv := ShaderFile.get_spirv()
	if not spirv or not spirv.compile_error_compute.is_empty():
		push_error("Split RC: volume compute import failed: " + (spirv.compile_error_compute if spirv else "missing SPIR-V"))
		return false
	_shader = rd.shader_create_from_spirv(spirv)
	if not _shader.is_valid(): return false
	var sampler := RDSamplerState.new()
	sampler.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	sampler.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	sampler.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	sampler.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	sampler.repeat_w = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	_sampler = rd.sampler_create(sampler)
	var fmt := RDTextureFormat.new()
	fmt.texture_type = RenderingDevice.TEXTURE_TYPE_3D
	fmt.width = DIMS.x
	fmt.height = DIMS.y
	fmt.depth = DIMS.z
	fmt.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
	fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	for i in 3:
		_textures.append(rd.texture_create(fmt,RDTextureView.new()))
		if not _textures.back().is_valid(): return false
	_pipeline = rd.compute_pipeline_create(_shader)
	return _pipeline.is_valid() and _sampler.is_valid()

func draw(rd: RenderingDevice, size: Vector2i, base_bindings: Array[RDUniform], rt: HardwareTrace, profiler: Profiler) -> bool:
	if not _initialize(rd): return false
	var curr := _textures[_next]
	var prev := _textures[1-_next]
	var integrated := _textures[2]
	var light_shader := rt.volumetric_shader() if rt else _shader
	if not light_shader.is_valid(): return false
	var light := _bindings(light_shader,base_bindings,curr,prev,rt != null)
	var integral := _bindings(_shader,base_bindings,integrated,curr,false)
	# The apply stage doesn't write vol_out. Bind a different image from vol_in.
	var apply := _bindings(_shader,base_bindings,prev,integrated,false)
	if not light.is_valid() or not integral.is_valid() or not apply.is_valid(): return false
	if rt:
		rt.dispatch_volumetric(light,DIMS)
	else:
		_dispatch(light,Stage.LIGHT,Vector3i(DIMS.x/8,(DIMS.y+7)/8,DIMS.z))
	if profiler: profiler.end_stage(rd,Profiler.STAGES.size()+Profiler.DIRECT_STAGES.size())
	_dispatch(integral,Stage.INTEGRATE,Vector3i(DIMS.x/8,(DIMS.y+7)/8,1))
	_dispatch(apply,Stage.APPLY,Vector3i((size.x+7)/8,(size.y+7)/8,1))
	if profiler: profiler.end_stage(rd,Profiler.STAGES.size()+Profiler.DIRECT_STAGES.size()+1)
	_next = 1-_next
	return true

func _bindings(shader: RID, base: Array[RDUniform], output: RID, input: RID, hardware: bool) -> RID:
	var uniforms: Array[RDUniform] = []
	for u in base:
		if not hardware or u.binding in [0,1,4,9,10]: uniforms.append(u)
	var dst := RDUniform.new()
	dst.binding = 17
	dst.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	dst.add_id(output)
	var src := RDUniform.new()
	src.binding = 18
	src.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	src.add_id(_sampler)
	src.add_id(input)
	uniforms.append_array([dst,src])
	return UniformSetCacheRD.get_cache(shader,0,uniforms)

func _dispatch(bindings: RID, stage: Stage, groups: Vector3i) -> void:
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list,_pipeline)
	_rd.compute_list_bind_uniform_set(list,bindings,0)
	_rd.compute_list_set_push_constant(list,PackedInt32Array([stage,0,0,0]).to_byte_array(),16)
	_rd.compute_list_dispatch(list,groups.x,groups.y,groups.z)
	_rd.compute_list_end()

func close() -> void:
	for rid: RID in [_pipeline,_shader,_sampler] + _textures:
		if rid.is_valid(): _rd.free_rid(rid)
