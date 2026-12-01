float volume_light_factor(SceneLight lamp, vec3 pos, vec3 view_dir, out vec3 l, out float reach) {
	float factor = light_scale(lamp,pos,l,reach);
	if (factor <= 0.0 || !any(greaterThan(lamp.direct_falloff.rgb,vec3(0)))) return 0.0;
	if (lamp.position_range.w > 0.0) {
		// Soften the point-light core singularity inside participating media
		// without changing distant attenuation.
		float r_raw = max(0.1,reach);
		float r_soft = sqrt(reach*reach + 0.1225);
		factor *= pow(r_raw/r_soft,lamp.direct_falloff.w);
	}
	float t = exp(-optical_depth(pos,l,0.0,min(reach,p.vol_medium.w)));
	return factor*t*phase_hg(dot(l,view_dir),p.vol_scatter.w);
}
vec3 volume_source(vec3 pos, vec3 view_dir, uint seed, bool trace_sample) {
	vec3 result = vec3(0);
	if (p.vol_scale.x > 0.0 && p.options.w > 0) {
		if (!trace_sample && p.options.w <= 4) {
			// Evaluate every in-range lamp directly to avoid light-selection noise.
			for (int i = 0; i < p.options.w; ++i) {
				vec3 l;
				float reach;
				float f = volume_light_factor(lights[i],pos,view_dir,l,reach);
				if (f > 0.0 && light_visible(i,pos,l,reach))
					result += lights[i].direct_falloff.rgb*f;
			}
		} else if (trace_sample && p.options.w <= 2) {
			for (int i = 0; i < p.options.w; ++i) {
				vec3 l;
				float reach;
				float f = volume_light_factor(lights[i],pos,view_dir,l,reach);
				if (f > 0.0 && light_visible(i,pos,l,reach))
					result += lights[i].direct_falloff.rgb*f;
			}
		} else {
			// Importance-sample one in-range lamp proportional to unshadowed scatter
			// weight (streaming RIS) so out-of-range lamps never cause zero-frames.
			uint rng = seed ^ hash32(uint(p.grid.w));
			float total_w = 0.0, chosen_w = 0.0, chosen_f = 0.0;
			int chosen = -1;
			vec3 chosen_l = vec3(0);
			float chosen_reach = 0.0;
			for (int i = 0; i < p.options.w; ++i) {
				vec3 l;
				float reach;
				float f = volume_light_factor(lights[i],pos,view_dir,l,reach);
				float w = f*dot(lights[i].direct_falloff.rgb,vec3(0.2126,0.7152,0.0722));
				if (w <= 0.0) continue;
				total_w += w;
				rng = hash32(rng + uint(i)*0x9e3779b9u + 1u);
				if (float(rng >> 8)*(1.0/16777216.0)*total_w < w) {
					chosen = i;
					chosen_w = w;
					chosen_f = f;
					chosen_l = l;
					chosen_reach = reach;
				}
			}
			if (chosen >= 0 && light_visible(chosen,pos,chosen_l,chosen_reach))
				result = lights[chosen].direct_falloff.rgb*(chosen_f*(total_w/chosen_w));
		}
		result *= p.vol_scale.x;
	}
	if (p.vol_scale.y > 0.0) result += p.vol_scale.y*volumetric_radiance(pos,view_dir);
	return p.vol_scatter.rgb*result;
}
