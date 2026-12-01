#[compute]
#version 450
layout(local_size_x=8,local_size_y=8) in;
layout(binding=0) uniform sampler2D currentAO;
layout(binding=1) uniform usampler2D surface;
layout(binding=2) uniform sampler2D velocity;
layout(binding=3) uniform usampler2D history;
// x: previous geometry (pack pass); y: visibility + effective sample count.
layout(binding=4,rg32ui) uniform writeonly uimage2D nextHistory;
layout(binding=5,rg8) uniform writeonly image2D resolved;
layout(push_constant,std430) uniform Push {
    mat4 currentToPreviousView;
    vec4 unproject; // UV to view ray xy; z = -1
    vec2 jitterDeltaUV;
    uint valid;
    float maxHistorySamples; // w/(1-w): one current sample gives history fraction w
} p;

vec3 normal(uint packed) {
    vec2 e=vec2(bitfieldExtract(int(packed),0,5),bitfieldExtract(int(packed),5,5))/15.;
    float z=max(0.,1.-dot(e,e));
    return vec3(e*(2.*sqrt(z)),2.*z-1.);
}
float depth(uint packed) { return uintBitsToFloat(packed & ~1023u); }

void main() {
    ivec2 xy=ivec2(gl_GlobalInvocationID.xy), size=imageSize(resolved);
    if(any(greaterThanEqual(xy,size))) return;
    vec2 ao=texelFetch(currentAO,xy,0).rg;
    uint g=texelFetch(surface,xy,0).r;
    float count=1.;
    if(p.valid!=0u && g!=0u) {
        vec2 uv=(vec2(xy)+.5)/vec2(size);
        // Forward+ stores previous UV minus current UV, with camera jitter removed.
        vec2 prev=uv+texelFetch(velocity,xy,0).rg+p.jitterDeltaUV;
        if(all(greaterThanEqual(prev,vec2(0))) && all(lessThan(prev,vec2(1)))) {
            vec3 pos=vec3(uv*p.unproject.xy+p.unproject.zw,-1.)*depth(g);
            float expectedZ=-(p.currentToPreviousView*vec4(pos,1)).z;
            vec3 n=mat3(p.currentToPreviousView)*normal(g);
            vec2 at=prev*vec2(size)-.5, f=fract(at);
            ivec2 base=ivec2(floor(at));
            vec2 acc=vec2(0);
            float coverage=0.;
            // Validate before interpolation: a valid foreground corner must not
            // authorize the other three bilinear taps across a silhouette.
            for(int j=0;j<2;j++) for(int i=0;i<2;i++) {
                ivec2 q=clamp(base+ivec2(i,j),ivec2(0),size-1);
                uvec2 h=texelFetch(history,q,0).rg;
                if(h.x==0u || abs(depth(h.x)-expectedZ)>max(.015,.012*expectedZ) || dot(n,normal(h.x))<.86) continue;
                float w=(i==0 ? 1.-f.x : f.x)*(j==0 ? 1.-f.y : f.y);
                acc+=w*unpackHalf2x16(h.y);
                coverage+=w;
            }
            if(coverage>.25) {
                vec2 bounds=vec2(ao.r);
                for(int j=-1;j<=1;j++) for(int i=-1;i<=1;i++) {
                    float v=texelFetch(currentAO,clamp(xy+ivec2(i,j),ivec2(0),size-1),0).r;
                    bounds=vec2(min(bounds.x,v),max(bounds.y,v));
                }
                // Limit trails even when only the occluder (not the receiver) moved.
                float old=clamp(acc.x/coverage,bounds.x-.025,bounds.y+.025);
                // Shorten history on fast pans; repeated bilinear resampling
                // otherwise softens fine AO detail even on a matching surface.
                float travel=length((prev-uv)*vec2(size));
                float cap=mix(p.maxHistorySamples,min(2.,p.maxHistorySamples),smoothstep(.5,6.,travel));
                count=1.+min(cap,acc.y);
                ao.r=mix(old,ao.r,1./count);
            }
        }
    }
    imageStore(nextHistory,xy,uvec4(g,packHalf2x16(vec2(ao.r,count)),0,0));
    imageStore(resolved,xy,vec4(ao,0,1)); // diagnostics always describe this frame
}
