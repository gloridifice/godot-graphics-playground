extends Node3D

const Effect := preload("effect.gd")
@onready var sun: DirectionalLight3D = $Subject/Sun
@onready var gi := $WorldEnvironment/SplitRadianceCascades
@onready var world: WorldEnvironment = $WorldEnvironment
var hull := Effect.new()

func _ready() -> void:
	if RenderingServer.get_current_rendering_method() != "forward_plus" or not RenderingServer.get_rendering_device() or not hull.capture($Subject):
		push_warning("Crosslight Hull needs Forward+ and static casters; using native shadows.")
		sun.shadow_enabled = true
		set_process(false)
		set_process_unhandled_key_input(false)
		return
	_use_shadowed_dirt()
	$Camera3D.global_transform = $Views/Gallery.global_transform
	hull.sun_direction = sun.global_basis.z
	var compositor := Compositor.new()
	compositor.compositor_effects = [hull]
	world.compositor = compositor

# Transparent materials render after the shadow resolve. Use the same tint in
# both comparison modes without modifying the shared Sponza asset.
func _use_shadowed_dirt() -> void:
	var dirt := preload("res://assets/sponza/dirt_decal.tres")
	var overlay := ShaderMaterial.new()
	overlay.shader = preload("dirt_overlay.gdshader")
	for parameter in [&"base_color", &"opacity_map", &"opacity_factor"]:
		overlay.set_shader_parameter(parameter,dirt.get_shader_parameter(parameter))
	for node: MeshInstance3D in $Subject/Sponza.find_children("*", "MeshInstance3D", true, false):
		if not node.mesh: continue
		for i in node.mesh.get_surface_count():
			if node.get_active_material(i) == dirt: node.set_surface_override_material(i,overlay)

func _exit_tree() -> void:
	world.compositor = null
	RenderingServer.call_on_render_thread(hull.close)

func _process(delta: float) -> void:
	var turn := float(Input.is_physical_key_pressed(KEY_L))-float(Input.is_physical_key_pressed(KEY_J))
	if turn != 0.0: sun.rotation.y += turn*delta
	hull.sun_direction = sun.global_basis.z
	var mode := "Crosslight Hull   |   "+hull.status if hull.enabled else "Godot CSM"
	$HUD/Caption.text = mode+"\nH  Hull / CSM     V  Faces     G  Diagonal     J/L  Sun     I  Indirect\n1–3  Views     WASD + Q/E  Fly     Arrows  Look"

func _unhandled_key_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo: return
	match event.keycode:
		KEY_H:
			hull.enabled = not hull.enabled
			sun.shadow_enabled = not hull.enabled
		KEY_I: gi.enabled = not gi.enabled
		KEY_V: hull.debug_faces = not hull.debug_faces
		KEY_G: hull.allow_diagonal = not hull.allow_diagonal
