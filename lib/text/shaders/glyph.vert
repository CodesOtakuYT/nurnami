#version 460
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_scalar_block_layout : require
// One instance per glyph quad; corners generated from gl_VertexIndex (6 per quad).
struct Glyph { vec2 pos; vec2 size; vec2 uv; vec4 color; };
layout(buffer_reference, scalar) readonly buffer Glyphs { Glyph g[]; };
layout(push_constant, scalar) uniform Push { Glyphs glyphs; vec2 target_size; uint atlas; uint sampler_index; } p;
layout(location = 0) out vec2 uv;
layout(location = 1) out vec4 color;
const vec2 corners[6] = vec2[](vec2(0,0), vec2(1,0), vec2(0,1), vec2(1,0), vec2(1,1), vec2(0,1));
void main() {
    Glyph g = p.glyphs.g[gl_InstanceIndex];
    vec2 c = corners[gl_VertexIndex];
    vec2 px = g.pos + c * g.size;
    gl_Position = vec4(px / p.target_size * 2.0 - 1.0, 0, 1);
    uv = (g.uv + c * g.size) / 2048.0;
    color = g.color;
}
