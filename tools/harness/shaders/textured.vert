#version 460
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_scalar_block_layout : require
// Vertex pulling: positions/uv/color read through a device address in push data.
struct Vertex { vec2 pos; vec2 uv; vec4 color; };
layout(buffer_reference, scalar) readonly buffer Vertices { Vertex v[]; };
layout(push_constant, scalar) uniform Push { Vertices vertices; uint texture; uint sampler_index; } p;
layout(location = 0) out vec2 uv;
layout(location = 1) out vec4 color;
void main() {
    Vertex v = p.vertices.v[gl_VertexIndex];
    gl_Position = vec4(v.pos, 0, 1);
    uv = v.uv;
    color = v.color;
}
