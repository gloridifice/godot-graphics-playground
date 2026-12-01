#[compute]
#version 450
#extension GL_EXT_control_flow_attributes : enable
#define CORTAO_GLSL 1
#define CORTAO_PERSPECTIVE_PROJECTION 1
#include "CORTAOBase.h"
#include "prepass.inc"
layout(local_size_x=8,local_size_y=8) in;
layout(push_constant,std430) uniform Push { CORTAOPrepassParameters p; };
layout(binding=0) uniform sampler2D depthTex;
layout(binding=1) uniform sampler2D normalTex;
layout(r32ui,binding=2) uniform writeonly uimage2D mip0;
layout(r32ui,binding=3) uniform writeonly uimage2D mip1;
layout(r32ui,binding=4) uniform writeonly uimage2D mip2;
layout(r32ui,binding=5) uniform writeonly uimage2D mip3;
float cortao_loadDepth(ivec2 xy) { return texelFetch(depthTex,xy,0).r; }
vec3 cortao_loadNormal(ivec2 xy) { return normalize(texelFetch(normalTex,xy,0).xyz*2.-1.); }
void cortao_writePackedData(ivec2 xy,int level,uint data) {
    if(level==0) imageStore(mip0,xy,uvec4(data));
    else if(level==1) imageStore(mip1,xy,uvec4(data));
    else if(level==2) imageStore(mip2,xy,uvec4(data));
    else imageStore(mip3,xy,uvec4(data));
}
void main() { cortao_prepass(gl_GlobalInvocationID.xy,p); }
