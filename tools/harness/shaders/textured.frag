#version 460
#extension GL_EXT_descriptor_heap : require
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_scalar_block_layout : require
layout(buffer_reference) readonly buffer Vertices { float unused; };
layout(push_constant, scalar) uniform Push { Vertices vertices; uint texture; uint sampler_index; } p;
layout(descriptor_heap) uniform texture2D textures[];
layout(descriptor_heap) uniform sampler samplers[];
layout(location = 0) in vec2 uv;
layout(location = 1) in vec4 color;
layout(location = 0) out vec4 out_color;
void main() {
    out_color = color * texture(sampler2D(textures[p.texture], samplers[p.sampler_index]), uv);
}
