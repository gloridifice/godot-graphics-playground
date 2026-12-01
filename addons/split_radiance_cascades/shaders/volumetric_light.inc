const ivec3 FROXELS = ivec3(64,36,32);
const float FROXEL_NEAR = 0.2;
float slice_depth(float u) {
	return FROXEL_NEAR*pow(p.vol_medium.w/FROXEL_NEAR,u);
}
float depth_to_slice(float z) {
	return clamp(log(max(z,FROXEL_NEAR)/FROXEL_NEAR)/log(p.vol_medium.w/FROXEL_NEAR),0.0,1.0);
}
float slice_start(int slice) {
	return slice == 0 ? 0.0 : slice_depth(float(slice)/float(FROXELS.z));
}
vec2 froxel_uv(ivec2 xy) { return (vec2(xy)+0.5)/vec2(FROXELS.xy); }
float tile_depth(ivec2 xy) {
	float farthest = 0.0;
	for (int i = 0; i < 5; ++i) {
		vec2 delta = i == 4 ? vec2(0.5) : vec2(i&1,i>>1);
		ivec2 pixel = clamp(ivec2((vec2(xy)+delta)*vec2(p.grid.xy)/vec2(FROXELS.xy)),ivec2(0),p.grid.xy-1);
		float depth = texelFetch(depth_tex,pixel,0).r;
		if (depth <= 0.0) return p.vol_medium.w;
		vec2 uv = (vec2(pixel)+0.5)/vec2(p.grid.xy);
		farthest = max(farthest,-volume_view_point(uv,depth).z);
	}
	return farthest;
}
void light_froxel(ivec3 id) {
	vec2 uv = froxel_uv(id.xy);
	float z0 = slice_start(id.z), z1 = slice_depth(float(id.z+1)/float(FROXELS.z));
	if (z0 > tile_depth(id.xy)+0.5 || !any(greaterThan(p.vol_scatter.rgb,vec3(0)))) {
		imageStore(vol_out,id,vec4(0));
		return;
	}
	vec3 origin, dir;
	float cos_view;
	volume_camera_ray(uv,origin,dir,cos_view);
	if (z0 >= p.vol_medium.w*cos_view) {
		imageStore(vol_out,id,vec4(0));
		return;
	}
	z1 = min(z1,p.vol_medium.w*cos_view);
	uint seed = hash32(uint((id.z*FROXELS.y+id.y)*FROXELS.x+id.x));
	vec3 pos = origin+dir*(mix(z0,z1,volume_sequence(seed))/cos_view);
	float sigma = medium_density(pos);
	if (sigma <= 1e-6) {
		imageStore(vol_out,id,vec4(0));
		return;
	}
	vec3 j = sigma*volume_source(pos,dir,seed^0x6c8e9cf5u,false);
	if (any(notEqual(p.prev_clip[3],vec4(0))) || any(notEqual(p.prev_clip[2],vec4(0)))) {
		// Reproject the logarithmic slice center so a stationary camera lands
		// on the exact texel center without Z-slice drift.
		float z_mid = min(slice_depth((float(id.z)+0.5)/float(FROXELS.z)),p.vol_medium.w*cos_view);
		vec3 center = origin+dir*(z_mid/cos_view);
		vec4 prev = p.prev_clip*vec4(center,1);
		if (prev.w > 0.0) {
			vec3 ndc = prev.xyz/prev.w;
			vec2 prev_uv = ndc.xy*0.5+0.5;
			float prev_z = abs(p.inv_proj[2].w) < 1e-6 ? -volume_view_point(prev_uv,ndc.z).z : prev.w;
			if (all(greaterThanEqual(prev_uv,vec2(0))) && all(lessThanEqual(prev_uv,vec2(1))) && prev_z > 0.0 && prev_z <= p.vol_medium.w) {
				float prev_slice = depth_to_slice(prev_z);
				vec4 old = textureLod(vol_in,vec3(prev_uv,prev_slice),0.0);
				float curr_slice = (float(id.z)+0.5)/float(FROXELS.z);
				float motion = length(prev_uv-uv)*40.0 + abs(prev_slice-curr_slice)*float(FROXELS.z);
				float cap = mix(0.96,0.88,clamp(motion,0.0,1.0));
				float retention = min(p.vol_scale.z,cap);
				if (old.a > 1e-6) j = mix(j,old.rgb*sigma/old.a,retention);
			}
		}
	}
	imageStore(vol_out,id,vec4(clamp(j,0.0,65000.0),sigma));
}
