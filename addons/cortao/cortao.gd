@tool
extends CompositorEffect
## Mono perspective, Forward+, no MSAA. Composite is a preview, not a lighting term.
@export_enum("Baseline 8", "Baseline 16", "Baseline 32", "Tile Ring 8+24", "Reference 128", "Depth: near heavy", "Depth: far heavy") var variant := 2
@export_enum("Composite", "Visibility", "Far contribution / depth budget") var display := 0
@export_range(0.05, 5.0) var radius := 1.0
## Positive view-space meters separating near/middle/far for the depth-budget variants.
@export var depth_splits_m := Vector2(4.72,8.25):
	set(value):
		var near_end := maxf(.01,value.x)
		depth_splits_m = Vector2(near_end,maxf(near_end+.01,value.y))
@export var denoise := true
@export var temporal := true:
	set(value):
		temporal = value
		needs_motion_vectors = value
## Maximum fraction contributed by reprojected AO after history has settled.
@export_range(0.0, 0.95, 0.001) var history_weight_limit := 0.875
var profile := false
var sample_seed := 12345
signal measured(main_ms: float, total_ms: float, denoise_ms: float, temporal_ms: float)
const PROGRAMS := [preload("shaders/baseline8.glsl"), preload("shaders/baseline16.glsl"), preload("shaders/baseline32.glsl"), preload("shaders/tile_ring.glsl"), preload("shaders/reference128.glsl"), preload("shaders/pack.glsl"), preload("shaders/apply.glsl"), preload("shaders/denoise.glsl"), preload("shaders/temporal.glsl"), preload("shaders/depth_budget.glsl")]
const PACK := 5
const APPLY := 6
const DENOISE := 7
const TEMPORAL := 8
const DEPTH_BUDGET := 9
const NEAR_HEAVY := 5
const FAR_HEAVY := 6

# Held by the viewport's scene buffers, not by the shared effect resource.
class History:
	var previous := RID()
	var frame := -2
	var sequence := 0
	var eye := Transform3D.IDENTITY
	var projection := Projection()
	var config := Vector3.ZERO
	var splits := Vector2.ZERO
	var seed := 0
	var swap := false
const LUT := "res://addons/cortao/24x24x16x32_R32_UINT.bin"
var rd: RenderingDevice
var shaders: Array[RID] = []
var pipelines: Array[RID] = []
var point: RID
var border: RID
var lut: RID
var last_ao: RID
var context := StringName("CORTAO_%d" % absi(get_instance_id()))
var last_timing_frame := -1
var history_context := StringName("%s_history" % context)

func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_SKY
	needs_normal_roughness = true
	needs_motion_vectors = temporal

func _setup() -> void:
	rd = RenderingServer.get_rendering_device()
	for program: RDShaderFile in PROGRAMS:
		var spv := program.get_spirv()
		if not spv.compile_error_compute.is_empty():
			push_error(spv.compile_error_compute)
			enabled = false
			return
		var shader := rd.shader_create_from_spirv(spv)
		shaders.append(shader)
		pipelines.append(rd.compute_pipeline_create(shader))
	var sampler := RDSamplerState.new()
	sampler.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	sampler.repeat_v = sampler.repeat_u
	sampler.repeat_w = sampler.repeat_u
	point = rd.sampler_create(sampler)
	sampler.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_BORDER
	sampler.repeat_v = sampler.repeat_u
	sampler.border_color = RenderingDevice.SAMPLER_BORDER_COLOR_INT_TRANSPARENT_BLACK
	border = rd.sampler_create(sampler)
	var f := RDTextureFormat.new()
	f.texture_type = RenderingDevice.TEXTURE_TYPE_3D
	f.width = 24
	f.height = 24
	f.depth = 16
	f.format = RenderingDevice.DATA_FORMAT_R32_UINT
	f.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	lut = rd.texture_create(f,RDTextureView.new(),[FileAccess.get_file_as_bytes(LUT)])

func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and rd:
		# Freeing a shader invalidates its dependent pipelines and cached sets.
		for rid: RID in shaders + [point,border,lut]:
			if rid.is_valid(): rd.free_rid(rid)

func _render_callback(_type: int, data: RenderData) -> void:
	var b := data.get_render_scene_buffers() as RenderSceneBuffersRD
	var p := data.get_render_scene_data().get_cam_projection()
	if not b or p.w.w != 0 or b.get_view_count() != 1 or b.get_msaa_3d() != RenderingServer.VIEWPORT_MSAA_DISABLED: return
	var size := b.get_internal_size()
	if mini(size.x,size.y) < 8: return
	if not rd: _setup()
	if not enabled: return
	var usage := RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	var packed := b.create_texture(context,&"packed",RenderingDevice.DATA_FORMAT_R32_UINT,usage,RenderingDevice.TEXTURE_SAMPLES_1,size,1,4,true,false)
	last_ao = b.create_texture(context,&"ao",RenderingDevice.DATA_FORMAT_R8G8_UNORM,usage | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT,RenderingDevice.TEXTURE_SAMPLES_1,size,1,1,true,false)
	var normal := b.get_texture_slice(&"forward_clustered",&"normal_roughness",0,0,1,1)
	var h: History
	var valid := false
	var seed := sample_seed
	var eye := data.get_render_scene_data().get_cam_transform()
	var frame := Engine.get_frames_drawn()
	var config := Vector3(variant,radius,int(denoise))
	if temporal:
		if not b.has_meta(history_context): b.set_meta(history_context,History.new())
		h = b.get_meta(history_context)
		valid = h.frame+1 == frame and h.config == config and h.seed == sample_seed and h.previous.is_valid() and b.has_texture(history_context,&"a") and b.get_texture(history_context,&"a") == h.previous
		if variant >= NEAR_HEAVY: valid = valid and h.splits == depth_splits_m
		valid = valid and eye.origin.distance_to(h.eye.origin) < maxf(1.0,2.0*radius) and eye.basis.z.dot(h.eye.basis.z) > .85 and is_equal_approx(p.y.y,h.projection.y.y) and is_equal_approx(p.x.x,h.projection.x.x)
		h.sequence = (h.sequence+1)%64 if valid else 0
		seed = (sample_seed + h.sequence * 2654435761) & 0xffffffff
	elif b.has_meta(history_context):
		b.remove_meta(history_context)
		b.clear_context(history_context)
	var pre := PackedFloat32Array([0,1.0/p.w.z,p.z.z/p.w.z,0,0,0,0,0]).to_byte_array()
	var resolution := size.x | (size.y << 16)
	pre.encode_u32(0,resolution)
	pre.encode_u32(12,seed)
	pre.encode_u32(16,4)
	var inputs := [_tex(0,b.get_depth_layer(0)),_tex(1,normal)]
	for level in 4: inputs.append(_image(level+2,b.get_texture_slice(context,&"packed",0,level,1,1)))
	if profile:
		_read_timing()
		_mark(0)
	_dispatch(PACK,size,inputs,pre)
	var apparent := 0.4/absf(p.y.y)
	var main := PackedFloat32Array([0,0,sqrt(2.0)/(p.x.x*size.x),radius,2/p.x.x,2/p.y.y,(p.z.x-1)/p.x.x,(p.z.y-1)/p.y.y,p.x.x*.5,p.y.y*.5,(p.z.x-1)*.5,(p.z.y-1)*.5,apparent/sqrt(1+apparent*apparent),log(absf(p.y.y)*size.y*.5)/log(2)-4,.25,.5,0,0,depth_splits_m.x,depth_splits_m.y]).to_byte_array()
	main.encode_u32(0,resolution)
	main.encode_u32(4,seed)
	main.encode_u32(68,int(variant == FAR_HEAVY))
	if profile: _mark(1)
	_dispatch(DEPTH_BUDGET if variant >= NEAR_HEAVY else variant,size,[_tex(0,packed,border),_tex(1,normal),_tex(2,lut),_image(3,last_ao)],main)
	if profile: _mark(2)
	if denoise:
		var filtered := b.create_texture(context,&"denoised",RenderingDevice.DATA_FORMAT_R8G8_UNORM,usage | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT,RenderingDevice.TEXTURE_SAMPLES_1,size,1,1,true,false)
		_dispatch(DENOISE,size,[_tex(0,last_ao),_tex(1,packed),_image(2,filtered)],PackedByteArray())
		last_ao = filtered
	if profile: _mark(3)
	if temporal:
		var a := b.create_texture(history_context,&"a",RenderingDevice.DATA_FORMAT_R32G32_UINT,usage,RenderingDevice.TEXTURE_SAMPLES_1,size,1,1,true,false)
		var z := b.create_texture(history_context,&"b",RenderingDevice.DATA_FORMAT_R32G32_UINT,usage,RenderingDevice.TEXTURE_SAMPLES_1,size,1,1,true,false)
		var output := b.create_texture(history_context,&"resolved",RenderingDevice.DATA_FORMAT_R8G8_UNORM,usage | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT,RenderingDevice.TEXTURE_SAMPLES_1,size,1,1,true,false)
		var relative := Projection(h.eye.affine_inverse()*eye)
		var push := PackedFloat32Array()
		for column in 4:
			var v: Vector4 = relative[column]
			push.append_array([v.x,v.y,v.z,v.w])
		push.append_array([2/p.x.x,2/p.y.y,(p.z.x-1)/p.x.x,(p.z.y-1)/p.y.y,(p.z.x-h.projection.z.x)*.5,(p.z.y-h.projection.z.y)*.5,0,history_weight_limit/(1.0-history_weight_limit)])
		var bytes := push.to_byte_array()
		bytes.encode_u32(88,int(valid))
		_dispatch(TEMPORAL,size,[_tex(0,last_ao),_tex(1,packed),_tex(2,b.get_velocity_layer(0)),_tex(3,z if h.swap else a),_image(4,a if h.swap else z),_image(5,output)],bytes)
		last_ao = output
		h.previous = a
		h.swap = not h.swap
		h.eye = eye
		h.projection = p
		h.frame = frame
		h.config = config
		h.splits = depth_splits_m
		h.seed = sample_seed
	if profile: _mark(4)
	_dispatch(APPLY,size,[_tex(0,last_ao),_image(1,b.get_color_layer(0))],PackedInt32Array([display,0,0,0]).to_byte_array())
	if profile: _mark(5)

func _tex(slot: int, texture: RID, sampler := RID()) -> RDUniform:
	var u := RDUniform.new()
	u.binding = slot
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	u.add_id(sampler if sampler.is_valid() else point)
	u.add_id(texture)
	return u

func _image(slot: int, texture: RID) -> RDUniform:
	var u := RDUniform.new()
	u.binding = slot
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u.add_id(texture)
	return u

func _dispatch(stage: int, size: Vector2i, inputs: Array, push: PackedByteArray) -> void:
	var uniforms: Array[RDUniform] = []
	uniforms.assign(inputs)
	var bindings := UniformSetCacheRD.get_cache(shaders[stage],0,uniforms)
	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list,pipelines[stage])
	rd.compute_list_bind_uniform_set(list,bindings,0)
	if not push.is_empty(): rd.compute_list_set_push_constant(list,push,push.size())
	rd.compute_list_dispatch(list,(size.x+7)/8,(size.y+7)/8,1)
	rd.compute_list_end()

func _mark(i: int) -> void:
	rd.capture_timestamp(String(context)+str(i))

func _read_timing() -> void:
	var frame := rd.get_captured_timestamps_frame()
	if frame == last_timing_frame: return
	last_timing_frame = frame
	var times := PackedInt64Array()
	for i in rd.get_captured_timestamps_count():
		if rd.get_captured_timestamp_name(i) == String(context)+str(times.size()):
			times.append(rd.get_captured_timestamp_gpu_time(i))
	if times.size()==6 and times[0]>0 and times[2]>times[1]:
		measured.emit.call_deferred((times[2]-times[1])/1e6,(times[5]-times[0])/1e6,(times[3]-times[2])/1e6,(times[4]-times[3])/1e6)
