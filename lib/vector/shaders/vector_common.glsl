// Shared layout of lib/vector's GPU scene (see Renderer.zig: same field order,
// scalar layout).
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_scalar_block_layout : require
#extension GL_EXT_shader_explicit_arithmetic_types_int64 : require

struct Shape {
    vec2 m0; vec2 m1; vec2 m2;   // shape space → document space (affine columns)
    uint pt_start; uint pt_count;
    uint curve_start; uint curve_count;
    uint seg_start; uint seg_cap;         // reserved segment range (worst case); used: ShapeOut
    uint fill_paint; uint stroke_paint;   // index, or 0xffffffff
    uint fill_rule;                       // 0 nonzero, 1 even-odd
    float stroke_width;                   // shape units
    float opacity;
    uint stroke_curves;                   // leading curves the stroke follows (the rest close subpaths for the fill)
    float trim_begin; float trim_end;     // stroked fraction of the length
    uint trim_each;                       // per subpath (else over the whole path)
    uint cap; uint join;                  // 0 butt/miter, 1 round, 2 square/bevel
    float miter_limit;
    uint dash_start; uint dash_count;     // into Dashes (shape units), 0 = solid
    float dash_offset;
    uint out_start; uint out_cap;         // stroke outline edges reserved in Segs (vector_stroke)
};
struct ShapeOut {
    vec4 bbox;                       // pixels: x0 y0 x1 y1
    vec2 inv0; vec2 inv1; vec2 inv2; // pixels → shape space
    float stroke_half;               // pixels
    uint seg_count;                  // segments flattened (from seg_start; adaptive)
    uint stroke_segs;                // leading segments the stroke follows
    uint out_count;                  // stroke outline edges written (vector_stroke)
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
layout(buffer_reference, scalar) buffer Curves { Curve c[]; }; // .seg written by vector_bounds
layout(buffer_reference, scalar) readonly buffer Points { vec2 p[]; };
layout(buffer_reference, scalar) buffer Segs { vec4 s[]; };
layout(buffer_reference, scalar) readonly buffer Paints { Paint p[]; };
layout(buffer_reference, scalar) readonly buffer Stops { Stop s[]; };
// Per segment, for strokes: arc length at its start within its run and the run's
// total (runs = subpaths when trimming per subpath), the previous segment's
// direction (for the join at its start), and flags (vector_flatten/measure).
struct Meta { float at; float total; vec2 prev_dir; uint flags; };
const uint seg_smooth = 1u;     // starts inside a curve (joined smoothly to the previous)
const uint seg_joined = 2u;     // has a previous segment at its start (a join)
const uint seg_cap_start = 4u;  // starts an open subpath (a cap)
const uint seg_cap_end = 8u;    // ends an open subpath (a cap)
const uint seg_closure_start = 16u; // first segment of a closed subpath (joined to its last)
const uint seg_closes = 32u;        // last segment of a closed subpath (its end joins the first)
layout(buffer_reference, scalar) buffer SegMeta { Meta m[]; };
layout(buffer_reference, scalar) readonly buffer Dashes { float d[]; };
// Paint order: draw a shape (arg = shape) or a layer operation (tvg_glue.h).
struct Op { uint kind; uint arg; float opacity; };
const uint op_draw = 0u, op_begin_layer = 1u, op_begin_mask = 2u, op_apply_mask = 3u, op_end_layer = 4u;
const uint max_depth = 8u;
layout(buffer_reference, scalar) readonly buffer Ops { Op o[]; };
// Tile bins (vector_bin.comp): n_words words of layer-op bits shared by every
// tile, then n_words per tile (row-major) of draw-op bits.
layout(buffer_reference, scalar) buffer Bins { uint w[]; };

layout(push_constant, scalar) uniform Push {
    Shapes shapes; ShapeOuts outs; Curves curves; Points points; Segs segs; Paints paints; Stops stops; SegMeta meta; Dashes dashes; Ops ops; Bins bins;
    uint n_shapes; uint n_ops; uint n_curves; uint n_words;
    vec2 view_scale; vec2 view_offset;   // document → pixels
    uint target; uvec2 size;
    vec4 tint;                           // a > 0: solid paints take this color (icons)
    uint mode;                           // 0 replace (write linear premultiplied), 1 over the target's encoded content
} p;

vec2 apply(vec2 m0, vec2 m1, vec2 m2, vec2 v) { return m0 * v.x + m1 * v.y + m2; }

// Shape space → pixels.
vec2 toPixels(Shape s, vec2 v) { return apply(s.m0, s.m1, s.m2, v) * p.view_scale + p.view_offset; }

const uint none = 0xffffffffu;

// Adaptive flattening: segments for a cubic in pixel space so the polyline stays
// within `flatten_tolerance` px of the curve (Wang's formula: n = ⌈√(3·2/8 · M/tol)⌉,
// M the larger second difference of the control points). vector_bounds sizes the
// ranges with it and vector_flatten emits them: same inputs, same count.
const float flatten_tolerance = 0.05; // px: ≤ ~13/255 of edge coverage
const uint max_cubic_segments = 128u; // = root.zig's reservation per cubic
// Segments per half turn for round joins/caps of half width hw (px): each chord
// within `flatten_tolerance` of the arc. root.zig mirrors it for reservations.
uint arcSegments(float hw) {
    float x = clamp(1.0 - flatten_tolerance / max(hw, 1e-6), -1.0, 1.0);
    return clamp(uint(ceil(3.14159265 / (2.0 * acos(x)))), 1u, 32u);
}

uint cubicSegments(vec2 a, vec2 b, vec2 c, vec2 d) {
    float m = max(length(a - 2.0 * b + c), length(b - 2.0 * c + d));
    return clamp(uint(ceil(sqrt(0.75 * m / flatten_tolerance))), 1u, max_cubic_segments);
}
