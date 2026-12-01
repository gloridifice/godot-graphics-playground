float medium_density(vec3 pos) {
	return p.vol_medium.x * exp(-p.vol_medium.y * max(0.0,pos.y-p.vol_medium.z));
}
float optical_depth(vec3 origin, vec3 dir, float s0, float s1) {
	float ds = max(0.0,s1-s0), k = p.vol_medium.y;
	if (k == 0.0 || ds == 0.0) return p.vol_medium.x*ds;
	float y0 = origin.y + dir.y*s0 - p.vol_medium.z;
	float y1 = origin.y + dir.y*s1 - p.vol_medium.z;
	// Integrate uphill even for descending rays: exp() never sees a large
	// positive argument, so a dilute start cannot multiply by infinity.
	float lo = min(y0,y1), hi = max(y0,y1);
	if (hi <= 0.0) return p.vol_medium.x*ds;
	float below = lo < 0.0 ? ds*(-lo)/(hi-lo) : 0.0;
	float u = k*max(0.0,hi-max(lo,0.0));
	float f = u < 1e-4 ? 1.0-u*0.5+u*u/6.0 : (1.0-exp(-u))/u;
	return p.vol_medium.x*(below+(ds-below)*exp(-k*max(lo,0.0))*f);
}
float phase_hg(float mu, float g) {
	float x = max(1e-4,1.0+g*g-2.0*g*mu);
	return (1.0-g*g)/(4.0*PI*x*sqrt(x));
}
float volume_random(uint seed) { return float(hash32(seed) >> 8)*(1.0/16777216.0); }
float volume_sequence(uint seed) {
	return fract(volume_random(seed)+float(p.grid.w % 16384)*0.6180339887);
}
vec4 volume_probe(uint id, vec3 view_dir) {
	if (id == NONE || slots[id].z == 0u) return vec4(0);
	uint base = bin_start(id,0);
	float g = p.vol_scatter.w*0.5;
	vec4 sum = vec4(0);
	float bins_weight = 0.0;
	for (int b = 0; b < 8; ++b) {
		vec4 v = bins[base+b].merged;
		if (v.a > 0.0) {
			float c = min(1.0,v.a);
			sum += vec4(v.rgb,1) * (phase_hg(dot(base_direction(b),view_dir),g)*c);
			bins_weight += c;
		}
	}
	// Weight corner probes by directional coverage so 1-sample air cells do not pop.
	float confidence = clamp(bins_weight*0.125,0.05,1.0);
	return sum.w > 0.0 ? vec4((sum.rgb/sum.w)*confidence,confidence) : vec4(0);
}
vec4 volume_grid(vec3 pos, vec3 view_dir, int tag) {
	vec3 grid_pos = pos/spacing(tag,0)-0.5;
	ivec3 base = ivec3(floor(grid_pos));
	vec3 f = fract(grid_pos);
	vec4 sum = vec4(0);
	for (int i = 0; i < 8; ++i) {
		ivec3 corner = (ivec3(i) >> ivec3(0,1,2)) & 1;
		vec3 w = mix(1.0-f,f,vec3(corner));
		sum += w.x*w.y*w.z*volume_probe(lookup(0,key_for(base+corner,tag)),view_dir);
	}
	return sum.w > 0.0 ? vec4(sum.rgb/sum.w,1) : vec4(0);
}
vec3 volumetric_radiance(vec3 pos, vec3 view_dir) {
	float lod = lod_at(pos);
	int tag = 8+int(lod);
	vec4 v = volume_grid(pos,view_dir,tag);
	if (fract(lod) > 0.0) v = mix(v,volume_grid(pos,view_dir,tag+1),fract(lod));
	return v.w > 0.0 ? v.rgb/v.w : vec3(0);
}
vec3 volume_view_point(vec2 uv, float depth) {
	vec4 h = p.inv_proj * vec4(uv*2.0-1.0,depth,1.0);
	return h.xyz/h.w;
}
// Point along the camera ray at one meter of view Z, plus the ray's origin.
void volume_camera_ray(vec2 uv, out vec3 origin, out vec3 dir, out float cos_view) {
	vec3 near_point = volume_view_point(uv,1.0);
	bool orthographic = abs(p.inv_proj[2].w) < 1e-6;
	vec3 d = orthographic ? vec3(0,0,-1) : normalize(near_point);
	vec3 o = orthographic ? vec3(near_point.xy,0) : vec3(0);
	origin = (p.camera*vec4(o,1)).xyz;
	dir = normalize(mat3(p.camera)*d);
	cos_view = max(1e-4,-d.z);
}
