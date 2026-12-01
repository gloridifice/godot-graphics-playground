@tool
extends CompositorEffect
## Run the fog after alpha-blended surface decals without moving surface GI.
const Cascade := preload("cascade_effect.gd")
var source: Cascade

func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_color = true
	access_resolved_depth = true

func _render_callback(_type: int, data: RenderData) -> void:
	if source:
		source.render_volume(data)
