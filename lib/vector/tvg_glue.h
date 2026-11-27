// C ABI over ThorVG's scene model for lib/vector (implemented in tvg_glue.cpp).
// A vector document (SVG or Lottie) is loaded once; `nvv_walk` reports every
// visible shape of the current frame, flattened into world space: its path, fill
// and stroke paints, and accumulated opacity. Rendering is ours (GPU).
#pragma once
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct nvv_doc nvv_doc;

enum { NVV_PAINT_NONE = 0, NVV_PAINT_SOLID = 1, NVV_PAINT_LINEAR = 2, NVV_PAINT_RADIAL = 3 };

typedef struct {
    float offset;
    uint8_t r, g, b, a;
} nvv_stop;

typedef struct {
    uint8_t kind;      // NVV_PAINT_*
    uint8_t spread;    // 0 pad, 1 reflect, 2 repeat
    uint8_t rgba[4];   // solid color
    // Linear: x1 y1 x2 y2; radial: cx cy r fx fy fr — in the shape's local space.
    float geom[6];
    // Gradient space → shape space (affine: a b c d e f as x' = a x + c y + e).
    float m[6];
    const nvv_stop* stops;
    uint32_t n_stops;
} nvv_paint;

typedef struct {
    // Shape space → document space (affine, a b c d e f).
    float m[6];
    float opacity;     // 0..1, every ancestor's included
    uint8_t fill_rule; // 0 nonzero, 1 even-odd
    nvv_paint fill;
    nvv_paint stroke;
    float stroke_width;
    uint8_t cap;       // 0 butt, 1 round, 2 square
    uint8_t join;      // 0 miter, 1 round, 2 bevel
    float miter_limit;
    const float* dash;
    uint32_t n_dash;
    float dash_offset;
    // Trim (Lottie trim paths): the stroked part, as fractions of the length; per
    // subpath when `trim_each`, else over the whole path. 0..1 = untrimmed.
    float trim_begin, trim_end;
    uint8_t trim_each;
    // Path: commands 0 close, 1 move (1 pt), 2 line (1 pt), 3 cubic (3 pts).
    const uint8_t* cmds;
    uint32_t n_cmds;
    const float* pts; // x y pairs
    uint32_t n_pts;
} nvv_shape;

// Load an SVG (mime "svg") or Lottie (mime "lottie") document; NULL on failure.
nvv_doc* nvv_load(const char* data, size_t len, const char* mime);
void nvv_free(nvv_doc* d);
void nvv_size(const nvv_doc* d, float* w, float* h);
// Animation (Lottie): frame count and duration (s); static documents report 0.
float nvv_frames(const nvv_doc* d);
float nvv_duration(const nvv_doc* d);
int nvv_set_frame(nvv_doc* d, float frame);
// Layer operations interleaved with shapes (paint order):
//   BEGIN_LAYER                 start an isolated group (its own accumulator)
//   BEGIN_MASK                  the layer's content so far is kept; mask content follows
//   APPLY_MASK  (method)        combine the content with the mask (ThorVG MaskMethod:
//                               1 alpha, 2 inverse alpha, 3 luma, 4 inverse luma,
//                               5 add, 6 subtract, 7 intersect, 8 difference,
//                               9 lighten, 10 darken)
//   END_LAYER   (blend, opacity) composite the group onto what's below (ThorVG
//                               BlendMethod) at `opacity`
// A shape's opacity covers its ancestors up to the innermost layer only.
enum { NVV_BEGIN_LAYER = 1, NVV_BEGIN_MASK = 2, NVV_APPLY_MASK = 3, NVV_END_LAYER = 4 };
typedef struct {
    void (*shape)(void* ctx, const nvv_shape* s);
    void (*op)(void* ctx, uint32_t op, uint32_t arg, float opacity);
} nvv_sink;

// Walk the current frame: shapes and layer operations, in paint order.
void nvv_walk(nvv_doc* d, const nvv_sink* sink, void* ctx);
// Reference rendering with ThorVG's CPU engine (tests): ARGB8888 premultiplied,
// `w`×`h`, the document scaled to fit. One size per document; render each frame
// from a freshly loaded document (the canvas doesn't redraw changed frames).
// 0 on success.
int nvv_render_reference(nvv_doc* d, uint32_t* pixels, uint32_t w, uint32_t h);

#ifdef __cplusplus
}
#endif
