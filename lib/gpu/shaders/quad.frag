#version 460
#extension GL_EXT_descriptor_heap : require
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_scalar_block_layout : require
#extension GL_EXT_shader_explicit_arithmetic_types_int64 : require
// Modes: 0 solid, 1 image (premultiplied texture × color), 2 coverage (color × r),
// 3 gradient (color → color_end top to bottom, smoothstep-eased, dithered),
// 4 line (capsule distance: round caps, 1 px antialiased edge).
// Rounded corners by a signed-distance box with a one-pixel antialiased edge.
// Output is premultiplied (blend: one, one-minus-src-alpha).
layout(descriptor_heap) uniform texture2D textures[];
layout(descriptor_heap) uniform sampler samplers[];
layout(location = 0) in vec2 uv;
layout(location = 1) in vec4 color;
layout(location = 2) in vec2 local;
layout(location = 3) flat in vec2 half_size;
layout(location = 4) flat in float radius;
layout(location = 5) flat in uvec3 tex;
layout(location = 6) flat in vec4 color_end;
layout(location = 7) in float along;
layout(location = 8) flat in vec4 clip;
layout(location = 9) flat in float clip_radius;
layout(push_constant, scalar) uniform Push { uint64_t quads; vec2 target_size; vec2 origin; } p;

// Coverage of this pixel by the clip (rounded box), antialiased.
float clipCoverage() {
    vec2 pos = gl_FragCoord.xy - p.origin;
    vec2 half_c = clip.zw * 0.5;
    float r = min(clip_radius, min(half_c.x, half_c.y));
    vec2 d = abs(pos - (clip.xy + half_c)) - (half_c - r);
    float dist = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
    return clamp(0.5 - dist, 0.0, 1.0);
}
layout(location = 0) out vec4 out_color;
void main() {
    vec4 c = color;
    if (tex.z == 4u) {
        // Distance to the segment [0, len] along x, minus the half-width.
        float t = clamp(local.x, 0.0, half_size.x);
        float dist = length(local - vec2(t, 0.0)) - radius;
        out_color = c * clamp(0.5 - dist, 0.0, 1.0) * clipCoverage();
        return;
    }
    if (tex.z == 5u) {
        // Shadow: distance to the box (quad shrunk by the blur), soft over ±blur.
        float blur = max(uv.x, 0.5);
        vec2 hs = half_size - blur;
        float r = min(radius, min(hs.x, hs.y));
        vec2 d = abs(local) - (hs - r);
        float dist = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
        out_color = c * (1.0 - smoothstep(-blur, blur, dist)) * clipCoverage();
        return;
    }
    if (tex.z == 3u) {
        c = mix(color, color_end, smoothstep(0.0, 1.0, along));
        // ±½ LSB of 8-bit output: soft gradients don't band after the compositor's
        // conversion.
        float n = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
        c += (n - 0.5) / 255.0 * c.a;
    } else if (tex.z == 1u) c *= texture(sampler2D(textures[nonuniformEXT(tex.x)], samplers[nonuniformEXT(tex.y)]), uv);
    else if (tex.z == 2u) c *= texture(sampler2D(textures[nonuniformEXT(tex.x)], samplers[nonuniformEXT(tex.y)]), uv).r;
    if (radius > 0.0 && tex.z != 4u && tex.z != 5u) {
        vec2 d = abs(local) - (half_size - radius);
        float dist = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - radius;
        c *= clamp(0.5 - dist, 0.0, 1.0);
    }
    out_color = c * clipCoverage();
}
