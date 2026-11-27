// Shared by splat.comp and resolve.comp (frame interpolation, after codotaka2's
// Flow / splat.comp / video.frag). Positions are estimation pixels unless noted.
#extension GL_EXT_descriptor_heap : require
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_scalar_block_layout : require
#extension GL_EXT_samplerless_texture_functions : require
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_shader_explicit_arithmetic_types_int64 : require
#include "color.glsl"

layout(descriptor_heap) uniform texture2D frames[];
layout(descriptor_heap) uniform itexture2D flows[];
layout(descriptor_heap) uniform sampler samplers[];
layout(descriptor_heap) uniform writeonly image2D images[];

// Per estimation pixel: Σ color·w, Σ w; then one element whose x counts the
// vectors that hold (frame-level reliability).
layout(buffer_reference, scalar) buffer Accum { vec4 v[]; };

layout(push_constant, scalar) uniform Push {
    uint64_t accum;
    uvec2 est;           // estimation size
    uvec2 out_size;      // output size (resolve)
    uint a; uint b;      // frames (sampled, source-encoded RGB)
    uint smp;
    uint f01; uint f10;  // vectors: a → b (backward run output), b → a (forward)
    uint global_v;       // camera vector (b → a), 1×1
    uint dst;            // resolve's storage target
    uint mode;           // splat: 0 from a, 1 from b
    float t;
    vec3 z;              // splat importance weights: colour, consistency, motion contrast
    uint tf; float lmin; float lmax;
} p;

const float grid = 4.0;

vec2 vectorAt(uint field, ivec2 c) {
    ivec2 g = ivec2(p.est) / int(grid);
    return vec2(texelFetch(flows[field], clamp(c, ivec2(0), g - 1), 0).rg) / 32.0; // S10.5
}

// Bilinear vector field at estimation position x.
vec2 flowAt(uint field, vec2 x) {
    vec2 g = x / grid - 0.5;
    ivec2 b0 = ivec2(floor(g));
    vec2 f = fract(g);
    return mix(mix(vectorAt(field, b0), vectorAt(field, b0 + ivec2(1, 0)), f.x),
               mix(vectorAt(field, b0 + ivec2(0, 1)), vectorAt(field, b0 + ivec2(1, 1)), f.x), f.y);
}

// Source-encoded colour of a frame at estimation position x (bilinear).
vec3 encodedAt(uint frame, vec2 x) {
    return texture(sampler2D(frames[frame], samplers[p.smp]), x / vec2(p.est)).rgb;
}

vec3 linearOf(vec3 encoded) { return to_linear(encoded, p.tf, p.lmin, p.lmax); }

float colorDiff(vec3 x, vec3 y) {
    vec3 d = abs(x - y);
    return max(d.r, max(d.g, d.b));
}
