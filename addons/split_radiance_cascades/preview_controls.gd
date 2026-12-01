extends Node3D
## Shared controls for the room and Sponza. Never registers global input actions.
const RC := preload("split_radiance_cascades.gd")
const VIEWS := ["Composite", "Indirect only", "Stable probe slots", "Distance LOD", "Local interval", "Direct only", "Volumetric only"]
@export var navigation_hint := "← →  orbit"
@onready var gi: RC = $WorldEnvironment/SplitRadianceCascades
@onready var camera: Camera3D = $Camera3D

func _ready() -> void:
	_caption()

func _unhandled_key_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo:
		return
	match event.keycode:
		KEY_G: gi.enabled = not gi.enabled
		KEY_B: gi.multi_bounce = not gi.multi_bounce
		KEY_M: gi.volumetric_enabled = not gi.volumetric_enabled
		KEY_V:
			var next := int(gi.view)+1
			if next == RC.View.DIRECT_ONLY: next = RC.View.VOLUMETRIC_ONLY
			if next == RC.View.VOLUMETRIC_ONLY and not gi.volumetric_enabled: next = RC.View.COMPOSITE
			gi.view = next % VIEWS.size() as RC.View
		KEY_C: gi.debug_cascade = (gi.debug_cascade+1) % 4
		_: return
	_caption()
	get_viewport().set_input_as_handled()

func _caption() -> void:
	var view_name: String = VIEWS[gi.view] if gi.enabled else "Effect off"
	$HUD/Caption.text = "Split Radiance Cascades   |   %s   ·   %s   ·   C%d\nG  effect     B  bounces     V  view     C  cascade     P  timings     M  fog (%s)\n%s" % [view_name, "Multi-bounce" if gi.multi_bounce else "Single bounce", gi.debug_cascade, "on" if gi.volumetric_enabled else "off", navigation_hint]
