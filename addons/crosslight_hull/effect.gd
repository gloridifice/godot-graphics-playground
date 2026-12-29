extends CompositorEffect
## Single-view Forward+ directional shadow resolve for sun-only opaque scenes.
const Hull := preload("hull.gd")
const Cast := preload("cast.glsl")
const Resolve := preload("resolve.glsl")

var sun_direction := Vector3.UP
var debug_faces := false
var allow_diagonal := true
var status := ""
var _geometry: PackedVector3Array
var _probes := TriangleMesh.new()
var _bounds := AABB()
var _rd: RenderingDevice
var _resources: Array[RID] = []
var _cast: RID
var _resolve: RID
var _compute: RID
var _atlas: RID
var _framebuffer: RID
var _vertices: RID
var _sampler: RID
var _parameters: RID
var _last_key: Array = []
var _hull: Hull
var _closed := false

func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_OPAQUE
	access_resolved_depth = true
	access_resolved_color = true

# Snapshot before attaching to the compositor. Hidden tracing proxies must not
# be drawn over the full-resolution meshes.
func capture(root: Node3D) -> bool:
	for node: MeshInstance3D in root.find_children("*", "MeshInstance3D", true, false):
		if not node.mesh or not node.is_visible_in_tree() or node.skin: continue
		if node.cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_OFF: continue
		var box := node.global_transform * node.get_aabb()
		_bounds = box if _geometry.is_empty() else _bounds.merge(box)
		_geometry.append_array(node.global_transform * _opaque_faces(node))
	return not _geometry.is_empty() and _probes.create_from_faces(_geometry)

# get_faces() includes blended surface overlays. A decal floating millimetres
# above a wall would become a solid occluder over the entire wall.
func _opaque_faces(node: MeshInstance3D) -> PackedVector3Array:
	var mesh := node.mesh
	var opaque := PackedInt32Array()
	for i in mesh.get_surface_count():
		var material := node.get_active_material(i)
		if material and (not material is BaseMaterial3D or material.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED): continue
		if mesh is ArrayMesh and mesh.surface_get_primitive_type(i) != Mesh.PRIMITIVE_TRIANGLES: continue
		opaque.append(i)
	if opaque.size() == mesh.get_surface_count(): return mesh.get_faces()
	var faces := PackedVector3Array()
	for i in opaque:
		var arrays := mesh.surface_get_arrays(i)
		var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		if arrays[Mesh.ARRAY_INDEX] == null:
			faces.append_array(vertices)
		else:
			for index in arrays[Mesh.ARRAY_INDEX]: faces.append(vertices[index])
	return faces

func _own(rid: RID) -> RID:
	if rid.is_valid(): _resources.append(rid)
	return rid

func _initialize() -> bool:
	_rd = RenderingServer.get_rendering_device()
	_cast = _own(_rd.shader_create_from_spirv(Cast.get_spirv()))
	_resolve = _own(_rd.shader_create_from_spirv(Resolve.get_spirv()))
	if not _cast.is_valid() or not _resolve.is_valid(): return false
	_compute = _own(_rd.compute_pipeline_create(_resolve))
	_sampler = _own(_rd.sampler_create(RDSamplerState.new()))
	_parameters = _own(_rd.storage_buffer_create(64+5*96))
	var attr := RDVertexAttribute.new()
	attr.format = RenderingDevice.DATA_FORMAT_R32G32B32_SFLOAT
	attr.stride = 12
	var format := _rd.vertex_format_create([attr])
	var bytes := _geometry.to_byte_array()
	var buffer := _own(_rd.vertex_buffer_create(bytes.size(),bytes))
	_vertices = _own(_rd.vertex_array_create(_geometry.size(),format,[buffer]))
	_geometry.clear()
	var texture := RDTextureFormat.new()
	texture.width = Hull.SIZE.x
	texture.height = Hull.SIZE.y
	texture.format = RenderingDevice.DATA_FORMAT_D32_SFLOAT
	texture.usage_bits = RenderingDevice.TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	_atlas = _own(_rd.texture_create(texture,RDTextureView.new()))
	if not _atlas.is_valid(): return false
	_framebuffer = _own(_rd.framebuffer_create([_atlas]))
	if not _framebuffer.is_valid(): return false
	var depth := RDPipelineDepthStencilState.new()
	depth.enable_depth_test = true
	depth.enable_depth_write = true
	depth.depth_compare_operator = RenderingDevice.COMPARE_OP_LESS
	var raster := RDPipelineRasterizationState.new()
	raster.cull_mode = RenderingDevice.POLYGON_CULL_DISABLED
	_cast = _own(_rd.render_pipeline_create(_cast,_rd.framebuffer_get_format(_framebuffer),format,
		RenderingDevice.RENDER_PRIMITIVE_TRIANGLES,raster,RDPipelineMultisampleState.new(),depth,RDPipelineColorBlendState.new()))
	return _cast.is_valid() and _compute.is_valid() and _vertices.is_valid() and _sampler.is_valid() and _parameters.is_valid()

func _append_matrix(data: PackedVector4Array, m: Projection) -> void:
	for i in 4: data.append(m[i])

func _draw(view: Transform3D, projection: Projection, sun: Vector3, diagonal: bool, far_z: float) -> void:
	_hull = Hull.new()
	var radius := view.origin.distance_to(_bounds.get_center())+_bounds.size.length()*0.5+1.0
	_hull.build(view,projection,sun,_probes,far_z,radius,diagonal)
	var data := PackedVector4Array()
	_append_matrix(data,projection.inverse())
	var world_to_view := Projection(view.inverse())
	var list := _rd.draw_list_begin(_framebuffer,RenderingDevice.DRAW_CLEAR_DEPTH, PackedColorArray(),1.0)
	_rd.draw_list_bind_render_pipeline(list,_cast)
	_rd.draw_list_bind_vertex_array(list,_vertices)
	for face in _hull.faces:
		var rect := face.tile
		_append_matrix(data,face.matrix)
		data.append(face.time)
		data.append(Vector4(rect.position.x,rect.position.y,rect.size.x,rect.size.y))
		var pc := PackedVector4Array()
		_append_matrix(pc,face.matrix*world_to_view)
		var scale := Vector2(rect.size)/Vector2(Hull.SIZE)
		var center := 2.0*Vector2(rect.position)/Vector2(Hull.SIZE)+scale-Vector2.ONE
		pc.append(Vector4(center.x,center.y,scale.x,scale.y))
		_rd.draw_list_enable_scissor(list,rect)
		_rd.draw_list_set_push_constant(list,pc.to_byte_array(),80)
		_rd.draw_list_draw(list,false,1)
	_rd.draw_list_end()
	var bytes := data.to_byte_array()
	_rd.buffer_update(_parameters,0,bytes.size(),bytes)
	status = "%d pass   |   %s   |   knee %.2f m" % [_hull.faces.size(),"diagonal" if _hull.diagonal else "frustum",_hull.knee]

func _uniform(binding: int, type: RenderingDevice.UniformType, rid: RID) -> RDUniform:
	var u := RDUniform.new()
	u.binding = binding
	u.uniform_type = type
	if type == RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE: u.add_id(_sampler)
	u.add_id(rid)
	return u

func _render_callback(_type: int, render_data: RenderData) -> void:
	if _closed: return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	if not buffers or buffers.get_view_count() != 1: return
	var camera := render_data.get_render_scene_data()
	var projection := camera.get_cam_projection()
	if projection.w.w != 0.0: return
	if not _rd and not _initialize():
		push_error("Crosslight Hull: could not create shadow resources")
		close()
		return
	var view := camera.get_cam_transform()
	var sun := sun_direction
	var diagonal := allow_diagonal
	var key := [view,projection,sun,diagonal]
	const FAR_Z := 60.0
	if key != _last_key:
		_draw(view,projection,sun,diagonal,FAR_Z)
		_last_key = key
	var uniforms := UniformSetCacheRD.get_cache(_resolve,0,[
		_uniform(0,RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE,buffers.get_depth_layer(0)),
		_uniform(1,RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE,_atlas),
		_uniform(2,RenderingDevice.UNIFORM_TYPE_IMAGE,buffers.get_color_layer(0)),
		_uniform(3,RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER,_parameters)])
	var pc := PackedInt32Array([_hull.faces.size(),int(debug_faces)]).to_byte_array()
	pc.append_array(PackedFloat32Array([FAR_Z,0.0015*_hull.depth_scale]).to_byte_array())
	var size := buffers.get_internal_size()
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list,_compute)
	_rd.compute_list_bind_uniform_set(list,uniforms,0)
	_rd.compute_list_set_push_constant(list,pc,pc.size())
	_rd.compute_list_dispatch(list,ceili(size.x/8.0),ceili(size.y/8.0),1)
	_rd.compute_list_end()

func close() -> void:
	_closed = true
	_resources.reverse()
	for rid in _resources: _rd.free_rid(rid)
	_resources.clear()
