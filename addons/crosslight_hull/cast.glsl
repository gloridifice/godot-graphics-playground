#[vertex]
#version 450
layout(location=0) in vec3 position;
layout(push_constant, std430) uniform Draw {
    mat4 world_to_face;
    vec4 rect;
} draw;
void main() {
    vec4 p = draw.world_to_face * vec4(position, 1.0);
    // rect is the tile's center in atlas NDC and its fractional extent.
    p.xy = draw.rect.xy * p.w + draw.rect.zw * p.xy;
    gl_Position = p;
}

#[fragment]
#version 450
void main() {}
