#[compute]
#version 450
layout(local_size_x=8,local_size_y=8,local_size_z=1) in;
#define SRC_FROXEL
#include "trace_bindings.inc"
layout(push_constant,std430) uniform Command { int stage, pad0, pad1, pad2; } cmd;
layout(set=0,binding=6,std430) readonly buffer Nodes { vec4 nodes[]; };
layout(set=0,binding=7,std430) readonly buffer Triangles { vec4 triangles[]; };
layout(rgba16f,set=0,binding=12) uniform image2D color_tex;
layout(rgba16f,set=0,binding=17) uniform writeonly image3D vol_out;
layout(set=0,binding=18) uniform sampler3D vol_in;
#include "grid.inc"
#include "scene_light.inc"
#include "scene_query.inc"
#include "point_shadow_tiles.inc"
#include "volumetric_medium.inc"
#include "volumetric_source.inc"
#include "volumetric_light.inc"

void integrate(ivec2 xy) {
	vec3 origin, dir;
	float cos_view;
	volume_camera_ray(froxel_uv(xy),origin,dir,cos_view);
	vec3 radiance = vec3(0);
	float transmission = 1.0, s0 = 0.0;
	for (int z = 0; z < FROXELS.z; ++z) {
		ivec3 id = ivec3(xy,z);
		vec4 center = texelFetch(vol_in,id,0);
		vec3 filtered_j = vec3(0);
		if (center.a > 1e-6) {
			// Density-aware 3x3 XY Gaussian filter excludes depth-culled zeros.
			float wsum = 0.0;
			for (int dy = -1; dy <= 1; ++dy) {
				for (int dx = -1; dx <= 1; ++dx) {
					ivec2 nxy = clamp(xy+ivec2(dx,dy),ivec2(0),FROXELS.xy-1);
					vec4 n = texelFetch(vol_in,ivec3(nxy,z),0);
					if (n.a <= 1e-6) continue;
					float w = (dx == 0 ? 2.0 : 1.0)*(dy == 0 ? 2.0 : 1.0);
					filtered_j += n.rgb*(w*(center.a/n.a));
					wsum += w;
				}
			}
			if (wsum > 0.0) filtered_j /= wsum;
		}
		float s1 = min(slice_depth(float(z+1)/float(FROXELS.z))/cos_view,p.vol_medium.w);
		float tau = optical_depth(origin,dir,s0,s1);
		float t = exp(-tau);
		float scatter = tau < 1e-4 ? tau*(1.0-0.5*tau) : 1.0-t;
		if (center.a > 1e-6) radiance += transmission*(scatter/center.a)*filtered_j;
		transmission *= t;
		imageStore(vol_out,id,vec4(min(radiance,vec3(65000)),transmission));
		s0 = s1;
	}
}
void apply_volume(ivec2 pixel) {
	if (p.options.y != 0 && p.options.y != 6) return;
	vec2 uv = (vec2(pixel)+0.5)/vec2(p.grid.xy);
	vec3 origin, dir;
	float cos_view;
	volume_camera_ray(uv,origin,dir,cos_view);
	float depth = texelFetch(depth_tex,pixel,0).r;
	float dist = depth > 0.0 ? min(-volume_view_point(uv,depth).z/cos_view,p.vol_medium.w) : p.vol_medium.w;
	float z = dist*cos_view;
	// Integrated data lives at each slice's far boundary, not at the center.
	float half_slice = 0.5/float(FROXELS.z);
	float first_z = slice_depth(1.0/float(FROXELS.z));
	float slice_w = clamp(depth_to_slice(z)-half_slice,half_slice,1.0-half_slice);
	vec3 scattering = textureLod(vol_in,vec3(uv,slice_w),0).rgb;
	if (z < first_z) scattering *= clamp(z/first_z,0.0,1.0);
	vec4 original = imageLoad(color_tex,pixel);
	if (p.options.y == 0) scattering += original.rgb*exp(-optical_depth(origin,dir,0.0,dist));
	imageStore(color_tex,pixel,vec4(scattering,original.a));
}
void main() {
	ivec3 id = ivec3(gl_GlobalInvocationID);
	if (cmd.stage == 2) {
		if (all(lessThan(id.xy,p.grid.xy))) apply_volume(id.xy);
	} else if (all(lessThan(id,FROXELS))) {
		if (cmd.stage == 0) light_froxel(id);
		else integrate(id.xy);
	}
}
