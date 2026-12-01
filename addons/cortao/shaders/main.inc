layout(local_size_x=8,local_size_y=8) in;
layout(push_constant,std430) uniform Push { CORTAOMainPassParameters p; };
layout(binding=0) uniform usampler2D packedTex;
layout(binding=1) uniform sampler2D normalTex;
layout(binding=2) uniform usampler3D lut;
layout(binding=3,rg8) uniform writeonly image2D outputAO;
uint cortao_samplePackedData(vec2 uv,float lod) { return textureLod(packedTex,uv,lod).r; }
vec3 cortao_loadNormal(ivec2 xy) { return normalize(texelFetch(normalTex,xy,0).xyz*2.-1.); }
uint cortao_sampleOccluderLookupTable(vec3 uvw) { return textureLod(lut,uvw,0.).r; }
void cortao_writeResult(ivec2 xy,float visibility,vec3 bent,mat3 basis,uint mask) {
    float extra=0.;
#ifdef DEPTH_BUDGET
    extra=float(pixelSamples)/32.; // same-frame diagnostic, survives both filters
#endif
#ifdef TILE_RING
    extra=float(bitCount(mask & ~nearMask))/float(CORTAO_RAY_COUNT);
#endif
    imageStore(outputAO,xy,vec4(visibility,extra,0,1));
}

#ifdef TILE_RING
shared uint elected;
void prepareRing(ivec2 xy,ivec2 size,uint centerPixel) {
    ivec2 base=ivec2(gl_WorkGroupID.xy)*8;
    ivec2 anchor=min(base+4,size-1);
    uint anchorData=texelFetch(packedTex,anchor,0).r;
    uint lane=gl_LocalInvocationIndex;
    // Uniform branch. At silhouettes, choose the closest valid pixel to the tile
    // center, never an unrelated second sampling pass for individual receivers.
    if(anchorData==0u) {
        if(lane==0u) elected=0xffffffffu;
        barrier();
        if(centerPixel!=0u) {
            ivec2 d=xy-anchor;
            atomicMin(elected,uint(d.x*d.x+d.y*d.y)*64u+lane);
        }
        barrier();
        if(elected!=0xffffffffu) {
            uint k=elected%64u;
            anchor=base+ivec2(k%8u,k/8u);
            anchorData=texelFetch(packedTex,anchor,0).r;
        }
    }
    if(lane<24u) {
        farSurface[lane]=vec4(0);
        if(anchorData!=0u) {
            vec2 uv=(vec2(anchor)+.5)/vec2(size);
            float z=cortao_unpackDepth(anchorData);
            float r=min(p.radius,z*p.maxApparentCircleRadiusCoefficient);
            float apparent=r*inversesqrt(z*z-r*r);
            vec3 center=cortao_unproject(p.unprojectParams,uv,z);
            vec3 viewDir=-normalize(center), t,b;
            cortao_constructSamplingBasis(viewDir,t,b);
            uvec2 random=cortao_hash(cortao_seed(gl_WorkGroupID.xy)+cortao_unpack16(p.randomSeed));
            // Equal-area strata between 0.45R and R. One spiral rotation per
            // tile/frame; physical disk areas sum to the outer annulus area.
            float area=(1.-nearFraction*nearFraction)/24.;
            float phase=float(random.x)*(CORTAO_PI2/4294967296.);
            float radius=sqrt(nearFraction*nearFraction+area*(float(lane)+float(random.y)/4294967296.));
            float angle=phase+float(lane)*CORTAO_GOLDEN_ANGLE;
            vec3 samplePos=center+(cos(angle)*t+sin(angle)*b)*(z*apparent*radius);
            vec2 sampleUV=(p.projectionParams.xy*samplePos.xy+p.projectionParams.zw*samplePos.z)/(-samplePos.z);
            float outer=sqrt(nearFraction*nearFraction+area*float(lane+1u));
            float lod=p.mipBias+log2(apparent*inversesqrt(viewDir.z)*outer);
            uint tap=cortao_samplePackedData(sampleUV,lod);
            if(tap!=0u) {
                farSurface[lane]=vec4(cortao_unproject(p.unprojectParams,sampleUV,cortao_unpackDepth(tap)),r*sqrt(area));
                farNormal[lane]=cortao_decodeNormal(tap);
            }
        }
    }
    barrier();
}
#endif

void main() {
    ivec2 xy=ivec2(gl_GlobalInvocationID.xy), size=ivec2(cortao_getResolution(p.packedResolution));
    bool inside=all(lessThan(xy,size));
    uint g=inside ? texelFetch(packedTex,xy,0).r : 0u;
#ifdef TILE_RING
    prepareRing(xy,size,g); // all lanes participate, including sky/partial tiles
#endif
    if(!inside) return;
    if(g==0u) { imageStore(outputAO,xy,vec4(1,0,0,1)); return; }
#ifdef DEPTH_BUDGET
    float z=uintBitsToFloat(g & ~1023u); // positive view-space meters, not reversed-Z
    pixelSamples=z<p.nearSplit ? 32u : (z<p.farSplit ? 16u : 8u);
    if (p.farHeavy!=0u) pixelSamples=256u/pixelSamples;
#endif
    cortao_mainPass(uvec2(xy),p);
}
