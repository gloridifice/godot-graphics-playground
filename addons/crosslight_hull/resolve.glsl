#[compute]
#version 450
layout(local_size_x=8, local_size_y=8) in;
layout(set=0,binding=0) uniform sampler2D scene_depth;
layout(set=0,binding=1) uniform sampler2D atlas;
layout(set=0,binding=2,rgba16f) uniform image2D color;
struct Face {
    mat4 projection;
    vec4 exit_time;
    vec4 tile;
};
layout(set=0,binding=3,std430) readonly buffer Hull {
    mat4 inv_projection;
    Face faces[5];
};
layout(push_constant,std430) uniform Settings {
    int count;
    int debug_faces;
    float far_z;
    float bias;
} settings;

vec3 view_point(ivec2 pixel, float z) {
    vec2 xy = (vec2(pixel)+0.5)*2.0/vec2(textureSize(scene_depth,0))-1.0;
    vec4 h = inv_projection * vec4(xy,z,1.0);
    return h.xyz/h.w;
}

// Prefer the same surface at silhouettes. Differentiate before face selection:
// a neighbouring pixel can have a completely different projection.
vec3 tangent(ivec2 p, ivec2 axis, float z, vec3 center) {
    ivec2 hi = textureSize(scene_depth,0)-1;
    ivec2 a = min(hi,p+axis), b = max(ivec2(0),p-axis);
    float za = texelFetch(scene_depth,a,0).r, zb = texelFetch(scene_depth,b,0).r;
    if (all(equal(p,b)) || (any(notEqual(p,a)) && abs(za-z)<abs(zb-z)))
        return view_point(a,za)-center;
    return center-view_point(b,zb);
}

vec3 differential(mat4 m, vec3 dp, vec3 nd, float w, vec2 size) {
    vec4 h = m * vec4(dp,0.0);
    return (h.xyz-nd*h.w)*vec3(size*0.5,1.0)/w;
}

void main() {
    ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
    if (any(greaterThanEqual(pixel,imageSize(color)))) return;
    float depth = texelFetch(scene_depth,pixel,0).r;
    if (depth<=0.0) return;
    vec4 p = vec4(view_point(pixel,depth),1.0);
    if (-p.z>settings.far_z) return;
    float first = 1e30;
    int id = 0;
    for (int i=0; i<settings.count; ++i) {
        float t = dot(faces[i].exit_time,p);
        if (t<first) { first=t; id=i; }
    }
    mat4 m = faces[id].projection;
    vec4 tile = faces[id].tile, q = m*p;
    if (q.w<=0.0 || any(greaterThan(abs(q.xy),vec2(q.w*1.0001)))) return;
    vec3 nd = q.xyz/q.w;
    vec3 dx = differential(m,tangent(pixel,ivec2(1,0),depth,p.xyz),nd,q.w,tile.zw);
    vec3 dy = differential(m,tangent(pixel,ivec2(0,1),depth,p.xyz),nd,q.w,tile.zw);
    vec3 plane = cross(dx,dy);
    vec2 slope = abs(plane.z)>1e-11 ? -plane.xy/plane.z : vec2(0.0);
    vec2 uv = (nd.xy*0.5+0.5)*tile.zw-0.5;
    float ref = nd.z-max(3e-7,settings.bias/q.w);
    float lit = 0.0;
    for (int j=0;j<4;++j) {
        vec2 offset = vec2(j&1,j>>1);
        vec2 weight = 1.0-abs(fract(uv)-offset);
        vec2 tap = clamp(floor(uv)+offset,vec2(0),tile.zw-1.0);
        float blocker = texelFetch(atlas,ivec2(tile.xy+tap),0).r;
        lit += weight.x*weight.y*step(ref+dot(slope,tap-uv),blocker);
    }
    vec4 c = imageLoad(color,pixel);
    c.rgb *= lit;
    if (settings.debug_faces!=0) {
        const vec3 tint[5] = vec3[](vec3(1,.3,.2),vec3(.2,1,.4),vec3(.2,.5,1),vec3(1,.8,.2),vec3(.8,.2,1));
        c.rgb = (0.04+0.6*lit)*tint[id];
    }
    imageStore(color,pixel,c);
}
