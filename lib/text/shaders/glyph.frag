#version 460
#extension GL_EXT_descriptor_heap : require
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_scalar_block_layout : require
layout(buffer_reference) readonly buffer Glyphs { float unused; };
layout(push_constant, scalar) uniform Push { Glyphs glyphs; vec2 target_size; uint atlas; uint sampler_index; } p;
layout(descriptor_heap) uniform texture2D textures[];
layout(descriptor_heap) uniform sampler samplers[];
layout(location = 0) in vec2 uv;
layout(location = 1) in vec4 color;
layout(location = 0) out vec4 out_color;
void main() {
    float coverage = texture(sampler2D(textures[p.atlas], samplers[p.sampler_index]), uv).r;
    out_color = vec4(color.rgb, 1.0) * color.a * coverage; // premultiplied
}
