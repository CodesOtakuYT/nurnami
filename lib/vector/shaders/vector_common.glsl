// Shared layout of lib/vector's GPU scene (see Renderer.zig: same field order,
// scalar layout).
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_scalar_block_layout : require
#extension GL_EXT_shader_explicit_arithmetic_types_int64 : require

struct Shape {
    vec2 m0; vec2 m1; vec2 m2;   // shape space → document space (affine columns)
    uint pt_start; uint pt_count;
    uint curve_start; uint curve_count;
    uint seg_start; uint seg_count;
    uint fill_paint; uint stroke_paint;   // index, or 0xffffffff
    uint fill_rule;                       // 0 nonzero, 1 even-odd
    float stroke_width;                   // shape units
    float opacity;
    uint stroke_segs;                     // leading segments the stroke follows
    float trim_begin; float trim_end;     // stroked fraction of the length
    uint trim_each;                       // per subpath (else over the whole path)
};
struct ShapeOut {
    vec4 bbox;                       // pixels: x0 y0 x1 y1
    vec2 inv0; vec2 inv1; vec2 inv2; // pixels → shape space
    float stroke_half;               // pixels
};
struct Curve { uint shape; uint kind; uint p; uint seg; };   // kind 1 line, 3 cubic
struct Paint {
    uint kind; uint spread;          // 1 solid 2 linear 3 radial; 0 pad 1 reflect 2 repeat
    vec4 color;                      // sRGB, straight alpha
    vec4 g0; vec2 g1;                // linear x1 y1 x2 y2 | radial cx cy r fx, fy fr
    vec2 m0; vec2 m1; vec2 m2;       // gradient space → shape space
    uint stop_start; uint stop_count;
};
struct Stop { vec4 color; float offset; };

layout(buffer_reference, scalar) readonly buffer Shapes { Shape s[]; };
layout(buffer_reference, scalar) buffer ShapeOuts { ShapeOut s[]; };
layout(buffer_reference, scalar) readonly buffer Curves { Curve c[]; };
layout(buffer_reference, scalar) readonly buffer Points { vec2 p[]; };
layout(buffer_reference, scalar) buffer Segs { vec4 s[]; };
layout(buffer_reference, scalar) readonly buffer Paints { Paint p[]; };
layout(buffer_reference, scalar) readonly buffer Stops { Stop s[]; };
// Per segment: arc length at its start within its run, and the run's total
// (vector_measure.comp; runs = subpaths when trimming per subpath).
layout(buffer_reference, scalar) buffer SegMeta { vec2 m[]; };

layout(push_constant, scalar) uniform Push {
    Shapes shapes; ShapeOuts outs; Curves curves; Points points; Segs segs; Paints paints; Stops stops; SegMeta meta;
    uint n_shapes; uint n_curves;
    vec2 view_scale; vec2 view_offset;   // document → pixels
    uint target; uvec2 size;
    vec4 tint;                           // a > 0: solid paints take this color (icons)
} p;

vec2 apply(vec2 m0, vec2 m1, vec2 m2, vec2 v) { return m0 * v.x + m1 * v.y + m2; }

// Shape space → pixels.
vec2 toPixels(Shape s, vec2 v) { return apply(s.m0, s.m1, s.m2, v) * p.view_scale + p.view_offset; }

const uint none = 0xffffffffu;
