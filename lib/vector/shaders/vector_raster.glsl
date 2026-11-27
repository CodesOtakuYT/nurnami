// The tiled raster (entry points: vector_raster.comp, vector_raster_intervals.comp).
#include "vector_common.glsl"
#include "color.glsl" // API colors are SDR-encoded (pure 2.2, as everywhere: lib/gpu/color.zig)
// Tiled raster: one workgroup per 16×16 tile. For each shape whose bbox touches
// the tile (paint order), the workgroup streams its segments 256 at a time through
// shared memory, one per thread, and keeps only what matters here:
//   fill   — segments crossing the tile's rows into a local list; segments wholly
//            left of the tile become a per-row winding "backdrop" (fixed point);
//   stroke — segments within the stroke's reach of the tile;
// then each pixel evaluates only the local list: exact signed-area coverage
// (nonzero / even-odd) for fills, distance coverage (with trims) for strokes.
// Paints (solid / linear / radial) are composited "over" on sRGB-encoded values
// as SVG/Lottie define, converted to linear premultiplied once at the end.
// Every loop is bounded by real counts; barriers sit in uniform control flow.
layout(local_size_x = 16, local_size_y = 16) in;
layout(descriptor_heap) uniform writeonly image2D images[];

const uint chunk = 256u;
const float fixed_one = 65536.0;
shared vec4 local_seg[chunk];
shared Meta local_meta[chunk];
shared uint n_local;
shared int backdrop[16];

// Antiderivative of g(u) = clamp(1 − u, 0, 1): the fraction of a pixel row lying
// to the right of an edge at u (u = edge x − pixel left).
float H(float u) { return u <= 0.0 ? u : (u < 1.0 ? u - 0.5 * u * u : 0.5); }

// Signed area of pixel `px` (unit box) right of segment a→b: its winding
// contribution — the y-extent inside the pixel times the average covered fraction.
float area(vec2 a, vec2 b, vec2 px) {
    float y0 = max(min(a.y, b.y), px.y), y1 = min(max(a.y, b.y), px.y + 1.0);
    if (y1 <= y0) return 0.0;
    float dir = b.y > a.y ? 1.0 : -1.0;
    float inv = (b.x - a.x) / (b.y - a.y);
    float xa = a.x + (y0 - a.y) * inv - px.x, xb = a.x + (y1 - a.y) * inv - px.x;
    float lo = min(xa, xb), hi = max(xa, xb);
    float avg = hi - lo < 1e-4 ? clamp(1.0 - 0.5 * (lo + hi), 0.0, 1.0) : (H(hi) - H(lo)) / (hi - lo);
    return dir * (y1 - y0) * avg;
}

float distSeg(vec2 q, vec2 a, vec2 b) {
    vec2 ab = b - a;
    float t = clamp(dot(q - a, ab) / max(dot(ab, ab), 1e-12), 0.0, 1.0);
    return length(q - (a + t * ab));
}

bool trimmed(Shape s) { return s.trim_begin > 0.0001 || s.trim_end < 0.9999; }

// ── exact stroke geometry: signed distances to the convex pieces of a stroke ──

// Box along a→b, `hw` either side, extended by e0 before a and e1 after b.
float sdSegBox(vec2 q, vec2 a, vec2 b, float hw, float e0, float e1) {
    vec2 d = b - a;
    float L = length(d);
    vec2 u = L > 1e-6 ? d / L : vec2(1, 0);
    vec2 r = q - a;
    float x = dot(r, u), y = dot(r, vec2(-u.y, u.x));
    float cx = (L + e1 - e0) * 0.5, hx = (L + e1 + e0) * 0.5;
    vec2 dd = abs(vec2(x - cx, y)) - vec2(hx, hw);
    return length(max(dd, 0.0)) + min(max(dd.x, dd.y), 0.0);
}

// Convex quad v0..v3 (a triangle repeats a vertex), signed: negative inside. Edge
// by edge with no local array (an indexed array keeps every vertex live at once:
// registers for the whole kernel).
void quadEdge(vec2 q, vec2 a, vec2 b, inout float d2, inout float side) {
    vec2 e = b - a, w = q - a;
    vec2 bb = w - e * clamp(dot(w, e) / max(dot(e, e), 1e-12), 0.0, 1.0);
    d2 = min(d2, dot(bb, bb));
    // Inside a convex polygon: on the same side of every edge (cross products agree).
    float cr = e.x * w.y - e.y * w.x;
    side = dot(e, e) > 1e-12 ? (side == 0.0 ? sign(cr) : (sign(cr) == side ? side : 2.0)) : side;
}
float sdQuad(vec2 q, vec2 v0, vec2 v1, vec2 v2, vec2 v3) {
    float d2 = 1e30, side = 0.0;
    quadEdge(q, v0, v1, d2, side);
    quadEdge(q, v1, v2, d2, side);
    quadEdge(q, v2, v3, d2, side);
    quadEdge(q, v3, v0, d2, side);
    float d = sqrt(d2);
    return side == 2.0 ? d : -d;
}

// The join piece at vertex v between incoming direction pd and outgoing cd. Pieces
// of a union must overlap, not touch: where two share an edge inside the stroke the
// minimum distance is 0 there (half coverage — a seam). So the wedge's inner corner
// moves into the stroke and its outer corners slide back along the boxes' outer
// edges; the only shared edges are on the true outline.
float sdJoin(vec2 q, vec2 v, vec2 pd, vec2 cd, float hw, uint join, float miter_limit, bool smooth_) {
    float turn = pd.x * cd.y - pd.y * cd.x;
    bool straight = abs(turn) < 1e-4 && dot(pd, cd) > 0.0;
    // Round joins, curve interiors and straight continuations: a disc covers the seam.
    if (smooth_ || join == 1u || straight) return length(q - v) - hw;
    float sgn = turn > 0.0 ? 1.0 : -1.0;
    vec2 np = vec2(-pd.y, pd.x) * hw, nc = vec2(-cd.y, cd.x) * hw;
    float back = min(hw, 1.0); // slide-back along the outer edges (inside the boxes)
    vec2 A = v - sgn * np - pd * back, B = v - sgn * nc + cd * back;
    vec2 inner = v + sgn * normalize(np + nc + vec2(1e-6)) * min(hw, 1.0) * 0.5;
    vec2 Ae = v - sgn * np, Be = v - sgn * nc; // exact outer corners
    if (join == 0u) {
        // Miter tip: |m| = hw / cos(θ/2); past the limit it's a bevel.
        float den = hw * hw + dot(np, nc);
        if (den > 1e-9) {
            vec2 m = (np + nc) * (hw * hw / den);
            if (length(m) <= miter_limit * hw) return min(sdQuad(q, inner, A, Ae, v - sgn * m), sdQuad(q, inner, v - sgn * m, Be, B));
        }
    }
    return min(sdQuad(q, inner, A, Ae, Be), sdQuad(q, inner, Be, B, B)); // bevel
}

// Signed distance to the kept part of one stroke segment: its pieces between
// [r0, r1] of arc length (dash/trim intervals), caps where an interval or an open
// subpath ends, the join at its start when that vertex is kept.
float strokePiece(vec2 q, vec4 sg, Meta mt, float r0, float r1, float hw, Shape s) {
    float len = length(sg.zw - sg.xy);
    float at = mt.at;
    float t0 = clamp((r0 - at) / max(len, 1e-6), 0.0, 1.0), t1 = clamp((r1 - at) / max(len, 1e-6), 0.0, 1.0);
    if (t1 <= t0 && len > 1e-6) return 1e30;
    vec2 p0 = mix(sg.xy, sg.zw, t0), p1 = mix(sg.xy, sg.zw, t1);
    // A piece starts/ends with a cap where the kept interval ends inside the segment,
    // or at an open subpath's end; otherwise it continues into a join.
    bool cap0 = r0 > at + 1e-3 || (mt.flags & seg_cap_start) != 0u;
    bool cap1 = r1 < at + len - 1e-3 || (mt.flags & seg_cap_end) != 0u;
    float e0 = cap0 && s.cap == 2u ? hw : 0.0, e1 = cap1 && s.cap == 2u ? hw : 0.0;
    float d = sdSegBox(q, p0, p1, hw, e0, e1);
    if (s.cap == 1u) {
        if (cap0) d = min(d, length(q - p0) - hw);
        if (cap1) d = min(d, length(q - p1) - hw);
    }
    if (!cap0 && (mt.flags & seg_joined) != 0u && t0 == 0.0) {
        vec2 cd = len > 1e-6 ? (sg.zw - sg.xy) / len : mt.prev_dir;
        d = min(d, sdJoin(q, sg.xy, mt.prev_dir, cd, hw, s.join, s.miter_limit, (mt.flags & seg_smooth) != 0u));
    }
    return d;
}

// The stroke's signed distance at q from one segment: its kept intervals — the
// trim range(s) intersected with the dash pattern's "on" spans — as pieces.
float strokeDistance(vec2 q, vec4 sg, Meta mt, float hw, float px_per_unit, Shape s) {
    float len = length(sg.zw - sg.xy);
    float at = mt.at, total = mt.total;
    float d = 1e30;
#ifndef STROKE_INTERVALS
    // This variant renders scenes without dashes or trims (Scene.intervals): the
    // whole segment. The interval loops cost the kernel 16 registers — occupancy
    // for every pixel of every shape — so only scenes that need them pay for them.
    return strokePiece(q, sg, mt, at, at + len, hw, s);
#else
    bool trim = trimmed(s);
    if (!trim && s.dash_count == 0u) return strokePiece(q, sg, mt, at, at + len, hw, s);
    float tb = s.trim_begin * total, te = s.trim_end * total;
    for (int tr = 0; tr < 2; tr++) {
        // Trim ranges: [b, e], or wrapping [b, total] then [0, e].
        float lo, hi;
        if (!trim) { if (tr == 1) break; lo = -1e30; hi = 1e30; }
        else if (te >= tb) { if (tr == 1) break; lo = tb; hi = te; }
        else { lo = tr == 0 ? tb : -1e30; hi = tr == 0 ? 1e30 : te; }
        lo = max(lo, at);
        hi = min(hi, at + len);
        if (hi < lo || (hi == lo && len > 1e-6)) continue;
        if (s.dash_count == 0u) {
            d = min(d, strokePiece(q, sg, mt, lo, hi, hw, s));
            continue;
        }
        // Dash spans (pattern in shape units → pixels), cycles overlapping [lo, hi].
        float period = 0.0;
        for (uint k = 0; k < s.dash_count; k++) period += p.dashes.d[s.dash_start + k];
        period *= px_per_unit;
        if (period < 1e-3) { d = min(d, strokePiece(q, sg, mt, lo, hi, hw, s)); continue; }
        float off = s.dash_offset * px_per_unit;
        float cycle = floor((lo + off) / period) * period - off;
        for (int n = 0; n < 64 && cycle < hi; n++, cycle += period) {
            float x = cycle;
            for (uint k = 0; k < s.dash_count; k++) {
                float dl = p.dashes.d[s.dash_start + k] * px_per_unit;
                if (k % 2u == 0u) {
                    float a0 = max(x, lo), a1 = min(x + dl, hi);
                    if (a1 > a0 || (dl == 0.0 && x >= lo && x <= hi)) d = min(d, strokePiece(q, sg, mt, a0, max(a1, a0), hw, s));
                }
                x += dl;
            }
        }
    }
    return d;
#endif
}


float spreadT(float t, uint spread) {
    if (spread == 1u) { float m = mod(t, 2.0); return m > 1.0 ? 2.0 - m : m; }
    if (spread == 2u) return fract(t);
    return clamp(t, 0.0, 1.0);
}

// Paint at shape-space point `q` (straight sRGB).
vec4 paint(uint idx, vec2 q) {
    Paint pt = p.paints.p[idx];
    if (pt.kind == 1u) return p.tint.a > 0.0 ? vec4(p.tint.rgb, p.tint.a * pt.color.a) : pt.color;
    float det = pt.m0.x * pt.m1.y - pt.m1.x * pt.m0.y;
    float id = abs(det) > 1e-12 ? 1.0 / det : 0.0;
    vec2 r = q - pt.m2;
    vec2 g = vec2(pt.m1.y * r.x - pt.m1.x * r.y, -pt.m0.y * r.x + pt.m0.x * r.y) * id;
    float t;
    if (pt.kind == 2u) {
        vec2 a = pt.g0.xy, d = pt.g0.zw - pt.g0.xy;
        t = dot(g - a, d) / max(dot(d, d), 1e-12);
    } else {
        t = length(g - pt.g0.xy) / max(pt.g0.z, 1e-6);
    }
    t = spreadT(t, pt.spread);
    if (pt.stop_count == 0u) return vec4(0);
    Stop prev = p.stops.s[pt.stop_start];
    if (t <= prev.offset) return prev.color;
    for (uint k = 1; k < pt.stop_count; k++) {
        Stop s = p.stops.s[pt.stop_start + k];
        if (t <= s.offset) return mix(prev.color, s.color, (t - prev.offset) / max(s.offset - prev.offset, 1e-6));
        prev = s;
    }
    return prev.color;
}

// Premultiplied "over" on sRGB-encoded values.
vec4 over(vec4 dst, vec4 srgb_straight, float cov) {
    float a = srgb_straight.a * cov;
    vec4 src = vec4(srgb_straight.rgb * a, a);
    return src + dst * (1.0 - src.a);
}

// ── layers: masks and blend modes (premultiplied, sRGB-encoded like `over`) ──

float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }

// Content × mask (ThorVG MaskMethod). The compositing methods (5–10) combine a
// mask with the masks under it in ThorVG; applied to content they reduce to the
// mask's alpha (add, intersect, lighten, darken) or its complement (subtract,
// difference) — what they produce for a single mask.
vec4 applyMask(vec4 content, vec4 mask, uint method) {
    float m;
    switch (method) {
    case 1u: case 5u: case 7u: case 9u: case 10u: m = mask.a; break;
    case 2u: case 6u: case 8u: m = 1.0 - mask.a; break;
    case 3u: m = luma(mask.rgb); break;           // premultiplied: luma × alpha
    case 4u: m = mask.a - luma(mask.rgb) + (1.0 - mask.a); break; // luma of the complement, over transparent = 1
    default: m = 1.0;
    }
    return content * clamp(m, 0.0, 1.0);
}

float blendChannel(float s, float d, uint mode) {
    switch (mode) {
    case 1u: return s * d;                                                    // multiply
    case 2u: return s + d - s * d;                                            // screen
    case 3u: return d <= 0.5 ? 2.0 * s * d : 1.0 - 2.0 * (1.0 - s) * (1.0 - d); // overlay
    case 4u: return min(s, d);                                                // darken
    case 5u: return max(s, d);                                                // lighten
    case 6u: return d <= 0.0 ? 0.0 : s >= 1.0 ? 1.0 : min(1.0, d / (1.0 - s)); // color dodge
    case 7u: return d >= 1.0 ? 1.0 : s <= 0.0 ? 0.0 : 1.0 - min(1.0, (1.0 - d) / s); // color burn
    case 8u: return s <= 0.5 ? 2.0 * s * d : 1.0 - 2.0 * (1.0 - s) * (1.0 - d); // hard light
    case 9u: {                                                                // soft light
        float g = d <= 0.25 ? ((16.0 * d - 12.0) * d + 4.0) * d : sqrt(d);
        return s <= 0.5 ? d - (1.0 - 2.0 * s) * d * (1.0 - d) : d + (2.0 * s - 1.0) * (g - d);
    }
    case 10u: return abs(s - d);                                              // difference
    case 11u: return s + d - 2.0 * s * d;                                     // exclusion
    case 16u: return min(s + d, 1.0);                                         // add
    default: return s;
    }
}

// Non-separable modes (W3C compositing: hue, saturation, color, luminosity).
float lum(vec3 c) { return dot(c, vec3(0.3, 0.59, 0.11)); }
vec3 clipColor(vec3 c) {
    float l = lum(c), n = min(min(c.r, c.g), c.b), x = max(max(c.r, c.g), c.b);
    if (n < 0.0) c = l + (c - l) * l / max(l - n, 1e-6);
    if (x > 1.0) c = l + (c - l) * (1.0 - l) / max(x - l, 1e-6);
    return c;
}
vec3 setLum(vec3 c, float l) { return clipColor(c + (l - lum(c))); }
float sat(vec3 c) { return max(max(c.r, c.g), c.b) - min(min(c.r, c.g), c.b); }
vec3 setSat(vec3 c, float s) {
    float n = min(min(c.r, c.g), c.b), x = max(max(c.r, c.g), c.b);
    return x > n ? (c - n) * s / (x - n) : vec3(0);
}

vec3 blendColor(vec3 s, vec3 d, uint mode) {
    switch (mode) {
    case 12u: return setLum(setSat(s, sat(d)), lum(d)); // hue
    case 13u: return setLum(setSat(d, sat(s)), lum(d)); // saturation
    case 14u: return setLum(s, lum(d));                 // color
    case 15u: return setLum(d, lum(s));                 // luminosity
    default: return vec3(blendChannel(s.r, d.r, mode), blendChannel(s.g, d.g, mode), blendChannel(s.b, d.b, mode));
    }
}

// Composite a layer (premultiplied) onto what's below with a blend mode:
// result = (1 − αs)·D + (1 − αd)·S + αs·αd·B(Cs, Cd).
vec4 blendLayer(vec4 dst, vec4 src, uint mode) {
    if (mode == 0u || src.a <= 0.0) return src + dst * (1.0 - src.a);
    if (dst.a <= 0.0) return src;
    vec3 cs = src.rgb / src.a, cd = dst.rgb / dst.a;
    vec3 b = blendColor(cs, cd, mode);
    return vec4((1.0 - src.a) * dst.rgb + (1.0 - dst.a) * src.rgb + src.a * dst.a * b, src.a + dst.a * (1.0 - src.a));
}

void main() {
    uint t = gl_LocalInvocationIndex;
    vec2 tile0 = vec2(gl_WorkGroupID.xy * 16u);
    vec2 tile1 = tile0 + 16.0;
    uvec2 id = gl_GlobalInvocationID.xy;
    bool inside = all(lessThan(id, p.size));
    vec2 px = vec2(id);
    vec2 c = px + 0.5;
    uint row = gl_LocalInvocationID.y;
    vec4 acc = vec4(0);
    vec4 stack[max_depth];
    uint depth = 0u;

    // Paint order: shapes draw into `acc`; layers and masks push it (uniform per
    // workgroup — every thread follows the same ops).
    // Only the ops binned to this tile (vector_bin.comp), 32 at a time, in order.
    uint tile_words = p.n_words + (gl_WorkGroupID.y * gl_NumWorkGroups.x + gl_WorkGroupID.x) * p.n_words;
    for (uint wi = 0; wi < p.n_words; wi++) {
      uint bits = p.bins.w[wi] | p.bins.w[tile_words + wi];
      while (bits != 0u) {
        uint oi = wi * 32u + uint(findLSB(bits));
        bits &= bits - 1u;
        Op op = p.ops.o[oi];
        if (op.kind == op_begin_layer || op.kind == op_begin_mask) {
            stack[depth++] = acc;
            acc = vec4(0);
            continue;
        }
        if (op.kind == op_apply_mask) {
            acc = applyMask(stack[--depth], acc, op.arg);
            continue;
        }
        if (op.kind == op_end_layer) {
            acc = blendLayer(stack[--depth], acc * op.opacity, op.arg);
            continue;
        }
        uint i = op.arg;
        ShapeOut o = p.outs.s[i];
        // Uniform per workgroup: the shape's bbox against the tile.
        if (o.bbox.z < tile0.x || o.bbox.w < tile0.y || o.bbox.x > tile1.x || o.bbox.y > tile1.y) continue;
        Shape s = p.shapes.s[i];
        vec2 q = apply(o.inv0, o.inv1, o.inv2, c);

        if (s.fill_paint != none) {
            if (t < 16u) backdrop[t] = 0;
            float w = 0.0;
            for (uint base = 0; base < o.seg_count; base += chunk) {
                if (t == 0u) n_local = 0u;
                barrier();
                uint k = base + t;
                if (k < o.seg_count) {
                    vec4 sg = p.segs.s[s.seg_start + k];
                    float ylo = min(sg.y, sg.w), yhi = max(sg.y, sg.w);
                    float xhi = max(sg.x, sg.z), xlo = min(sg.x, sg.z);
                    if (yhi > tile0.y && ylo < tile1.y && yhi > ylo && xlo < tile1.x) {
                        if (xhi <= tile0.x) {
                            // Wholly left: full coverage for every pixel of the rows it spans.
                            float dir = sg.w > sg.y ? 1.0 : -1.0;
                            for (uint r = 0; r < 16u; r++) {
                                float r0 = tile0.y + float(r);
                                float ov = min(yhi, r0 + 1.0) - max(ylo, r0);
                                if (ov > 0.0) atomicAdd(backdrop[r], int(round(dir * ov * fixed_one)));
                            }
                        } else {
                            uint slot = atomicAdd(n_local, 1u);
                            local_seg[slot] = sg;
                        }
                    }
                }
                barrier();
                uint n = n_local;
                for (uint j = 0; j < n; j++) w += area(local_seg[j].xy, local_seg[j].zw, px);
                barrier();
            }
            barrier();
            w += float(backdrop[row]) / fixed_one;
            float cov = s.fill_rule == 1u ? 1.0 - abs(1.0 - mod(abs(w), 2.0)) : min(abs(w), 1.0);
            if (inside && cov > 0.0) acc = over(acc, paint(s.fill_paint, q), cov * s.opacity);
            barrier(); // backdrop reused by the next shape
        }

        if (s.stroke_paint != none && o.stroke_half > 0.0) {
            float hw = o.stroke_half;
            float px_per_unit = hw / max(0.5 * s.stroke_width, 1e-6);
            float reach = hw * max(s.miter_limit, 1.5) + 1.0;
            float d = 1e30;
            for (uint base = 0; base < o.stroke_segs; base += chunk) {
                if (t == 0u) n_local = 0u;
                barrier();
                uint k = base + t;
                if (k < o.stroke_segs) {
                    vec4 sg = p.segs.s[s.seg_start + k];
                    vec2 lo = min(sg.xy, sg.zw) - reach, hi = max(sg.xy, sg.zw) + reach;
                    if (hi.x > tile0.x && lo.x < tile1.x && hi.y > tile0.y && lo.y < tile1.y) {
                        uint slot = atomicAdd(n_local, 1u);
                        local_seg[slot] = sg;
                        local_meta[slot] = p.meta.m[s.seg_start + k];
                    }
                }
                barrier();
                uint n = n_local;
                // Only distances below ½ px change coverage, and every piece of a
                // segment's stroke lies within `reach` of it: a cheap distance to
                // the segment skips the exact evaluation for most of the tile's list.
                for (uint j = 0; j < n; j++) {
                    vec4 sg = local_seg[j];
                    if (distSeg(c, sg.xy, sg.zw) - (reach - 1.0) >= min(d, 0.5)) continue;
                    d = min(d, strokeDistance(c, sg, local_meta[j], hw, px_per_unit, s));
                }
                barrier();
            }
            float cov = clamp(0.5 - d, 0.0, 1.0);
            if (inside && cov > 0.0) acc = over(acc, paint(s.stroke_paint, q), cov * s.opacity);
        }
      }
    }
    if (!inside) return;
    vec3 lin = acc.a > 0.0 ? to_linear(acc.rgb / acc.a, TF_GAMMA22, 0.0, 1.0) * acc.a : vec3(0);
    imageStore(images[p.target], ivec2(id), vec4(lin, acc.a));
}
