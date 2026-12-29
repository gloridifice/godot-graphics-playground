shader_type spatial;
render_mode unshaded, blend_mul, depth_draw_never, fog_disabled;

uniform sampler2D base_color : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D opacity_map : filter_linear_mipmap, repeat_enable;
uniform float opacity_factor : hint_range(0.0, 1.0) = 0.35;

void fragment() {
	// Tint the already lit stone, including its shadow and indirect light.
	float coverage = texture(opacity_map, UV).r * opacity_factor;
	ALBEDO = mix(vec3(1.0), texture(base_color, UV).rgb, coverage);
	ALPHA = 1.0;
}
