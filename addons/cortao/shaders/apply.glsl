#[compute]
#version 450
layout(local_size_x=8,local_size_y=8) in;
layout(push_constant) uniform Push { ivec4 mode; };
layout(binding=0) uniform sampler2D ao;
layout(binding=1,rgba16f) uniform image2D color;
void main() {
    ivec2 xy=ivec2(gl_GlobalInvocationID.xy);
    if(any(greaterThanEqual(xy,imageSize(color)))) return;
    vec2 sampleAO=texelFetch(ao,xy,0).rg;
    vec4 c=imageLoad(color,xy);
    if(mode.x==0) c.rgb*=sampleAO.r;
    else if(mode.x==1) c.rgb=vec3(sampleAO.r);
    else c.rgb=vec3(sampleAO.g); // far-only occlusion (tile ring) or normalized per-pixel budget
    imageStore(color,xy,c);
}
