#[compute]
#version 450
// 5x5 cross-bilateral filter in linear visibility space. An 8x8 group
// cooperatively fetches its halo once; reads and writes use separate images.
layout(local_size_x=8, local_size_y=8) in;
layout(binding=0) uniform sampler2D visibility;
layout(binding=1) uniform usampler2D surface;
layout(binding=2, rg8) uniform writeonly image2D filtered;
shared vec2 aoTile[144];
shared uint geometry[144];

float depth(uint p) { return uintBitsToFloat(p & ~1023u); }
vec2 normalCode(uint p) { return vec2(bitfieldExtract(int(p),0,5),bitfieldExtract(int(p),5,5)); }
// A one-pixel silhouette is a local depth extremum, not a slope.
float slope(float a,float b) { return a*b<=0. ? 0. : (abs(a)<abs(b) ? a : b); }

void main() {
    ivec2 size = imageSize(filtered);
    ivec2 base = ivec2(gl_WorkGroupID.xy)*8;
    for (int i=int(gl_LocalInvocationIndex); i<144; i+=64) {
        ivec2 xy = clamp(base+ivec2(i%12,i/12)-2, ivec2(0), size-1);
        aoTile[i] = texelFetch(visibility,xy,0).rg;
        geometry[i] = texelFetch(surface,xy,0).r;
    }
    barrier();
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (any(greaterThanEqual(pixel,size))) return;
    int c = int(gl_LocalInvocationID.y+2u)*12 + int(gl_LocalInvocationID.x+2u);
    float z = depth(geometry[c]);
    vec2 result = aoTile[c];  // g is the center's far-field diagnostic, never averaged.
    if (z>0.) {
        // Reject depth discontinuities, not depth changes along a sloped surface.
        // Use the smoother one-sided derivative to avoid extrapolating a step.
        vec2 dz = vec2(slope(z-depth(geometry[c-1]),depth(geometry[c+1])-z),
                       slope(z-depth(geometry[c-12]),depth(geometry[c+12])-z));
        vec2 n = normalCode(geometry[c]);
        float sum=0., weights=0.;
        for (int y=-2; y<=2; ++y) for (int x=-2; x<=2; ++x) {
            int i = c+y*12+x;
            float q = depth(geometry[i]);
            vec2 d = vec2(x,y), dn = normalCode(geometry[i])-n;
            float error = abs((q-z)-dot(d,dz))*(384./z);
            float w = q==0. ? 0. : exp2(-0.26*dot(d,d)-0.25*dot(dn,dn)-error);
            sum += w*aoTile[i].r;
            weights += w;
        }
        result.r = sum/weights;
    }
    imageStore(filtered,pixel,vec4(result,0.,1.));
}
