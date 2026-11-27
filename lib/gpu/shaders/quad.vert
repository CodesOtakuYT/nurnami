#version 460
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_scalar_block_layout : require
// Batched quads (gpu.Quads): one instance per quad, 6 vertices from gl_VertexIndex.
struct Quad { vec4 rect; vec4 uv; vec4 color; float radius; uint texture; uint sampler_index; uint mode; vec4 color_end; vec4 clip; float clip_radius; };
layout(buffer_reference, scalar) readonly buffer Quads { Quad q[]; };
layout(push_constant, scalar) uniform Push { Quads quads; vec2 target_size; vec2 origin; } p;
layout(location = 0) out vec2 uv;
layout(location = 1) out vec4 color;
layout(location = 2) out vec2 local;           // pixels from the quad's center
layout(location = 3) flat out vec2 half_size;
layout(location = 4) flat out float radius;
layout(location = 5) flat out uvec3 tex;       // texture, sampler, mode
layout(location = 6) flat out vec4 color_end;
layout(location = 7) out float along;          // 0 at the top edge, 1 at the bottom
layout(location = 8) flat out vec4 clip;       // area pixels
layout(location = 9) flat out float clip_radius;
const vec2 corners[6] = vec2[](vec2(0,0), vec2(1,0), vec2(0,1), vec2(1,0), vec2(1,1), vec2(0,1));
void main() {
    Quad q = p.quads.q[gl_InstanceIndex];
    vec2 c = corners[gl_VertexIndex];
    if (q.mode == 4u) {
        // Line: an oriented box around the segment, padded by the half-width + 1 px
        // for the antialiased edge; `local` is in the segment's frame (along, across).
        vec2 a = q.rect.xy, b = q.rect.zw;
        vec2 d = b - a;
        float len = max(length(d), 1e-4);
        vec2 dir = d / len, nrm = vec2(-dir.y, dir.x);
        float pad = q.radius + 1.0;
        vec2 lp = vec2(mix(-pad, len + pad, c.x), mix(-pad, pad, c.y));
        vec2 px = a + dir * lp.x + nrm * lp.y;
        gl_Position = vec4(px / p.target_size * 2.0 - 1.0, 0, 1);
        uv = vec2(0);
        color = q.color;
        half_size = vec2(len, 0);
        local = lp;
        radius = q.radius;
        tex = uvec3(q.texture, q.sampler_index, q.mode);
        color_end = q.color_end;
        along = c.y;
        clip = q.clip;
        clip_radius = q.clip_radius;
        return;
    }
    vec2 px = q.rect.xy + c * q.rect.zw;
    gl_Position = vec4(px / p.target_size * 2.0 - 1.0, 0, 1);
    uv = mix(q.uv.xy, q.uv.zw, c);
    color = q.color;
    half_size = q.rect.zw * 0.5;
    local = (c - 0.5) * q.rect.zw;
    radius = q.radius;
    tex = uvec3(q.texture, q.sampler_index, q.mode);
    color_end = q.color_end;
    along = c.y;
    clip = q.clip;
    clip_radius = q.clip_radius;
}
