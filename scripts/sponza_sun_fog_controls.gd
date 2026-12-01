extends "res://addons/split_radiance_cascades/preview_controls.gd"

@onready var _indirect_strength: float = gi.volumetric_gi_strength

func _unhandled_key_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		match event.keycode:
			KEY_J:
				gi.volumetric_gi_strength = 0.0 if gi.volumetric_gi_strength > 0.0 else _indirect_strength
			KEY_M:
				gi.volumetric_enabled = not gi.volumetric_enabled
				if not gi.volumetric_enabled:
					gi.view = RC.View.COMPOSITE
			KEY_V:
				gi.view = RC.View.VOLUMETRIC_ONLY if gi.volumetric_enabled and gi.view == RC.View.COMPOSITE else RC.View.COMPOSITE
			_:
				super._unhandled_key_input(event)
				return
		_caption()
		get_viewport().set_input_as_handled()

func _caption() -> void:
	super._caption()
	$HUD/Caption.text += "\nSun only  |  J  Indirect fog: %s  |  V  Composite / Fog only" % ("ON" if gi.volumetric_gi_strength > 0.0 else "OFF (direct scattering still on)")
