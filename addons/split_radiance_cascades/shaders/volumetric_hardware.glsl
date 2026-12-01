#[raygen]
#version 460
#extension GL_EXT_ray_tracing : require
#define SRC_RAYGEN
#define SRC_FROXEL
#include "trace_bindings.inc"
layout(rgba16f,set=0,binding=17) uniform writeonly image3D vol_out;
layout(set=0,binding=18) uniform sampler3D vol_in;
#include "rt_payload.inc"
#include "grid.inc"
#include "scene_light.inc"
#include "scene_query.inc"
#include "point_shadow_tiles.inc"
#include "volumetric_medium.inc"
#include "volumetric_source.inc"
#include "volumetric_light.inc"
void main() {
	ivec2 launch = ivec2(gl_LaunchIDEXT.xy);
	light_froxel(ivec3(launch.x,launch.y % FROXELS.y,launch.y / FROXELS.y));
}

#[closest_hit]
#version 460
#extension GL_EXT_ray_tracing : require
#include "rt_payload.inc"
#include "rt_closest.inc"

#[miss]
#version 460
#extension GL_EXT_ray_tracing : require
#include "rt_payload.inc"
layout(location=0) rayPayloadInEXT HitPayload payload;
void main() { payload.material = -1; }
