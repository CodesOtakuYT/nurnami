// See tvg_glue.h. Walks ThorVG's paint tree with its C++ API (the C API has no
// parent/child access, which world transforms and opacity need).
#include "tvg_glue.h"
#include <thorvg.h>
// Trims aren't in the public API's getters; read them from the shape's internals.
#include "tvgShape.h"
#include <string.h>

using namespace tvg;

struct nvv_doc {
    Animation* anim;   // owns the picture
    Picture* picture;
    float w, h;
    // Reference rendering (tests): one canvas for the document's life — ThorVG keeps
    // per-renderer data on paints, so a second canvas can't draw the same picture.
    SwCanvas* ref_canvas;
    uint32_t ref_w, ref_h;
};

static int inited = 0;

extern "C" nvv_doc* nvv_load(const char* data, size_t len, const char* mime) {
    if (!inited++) Initializer::init(0);
    auto anim = Animation::gen();
    auto pic = anim->picture();
    if (pic->load(data, (uint32_t)len, mime, nullptr, true) != Result::Success) {
        delete anim;
        return nullptr;
    }
    auto d = new nvv_doc{anim, pic, 0, 0, nullptr, 0, 0};
    pic->size(&d->w, &d->h);
    return d;
}

extern "C" void nvv_free(nvv_doc* d) {
    if (d->ref_canvas) {
        d->ref_canvas->remove(d->picture); // give the picture back to the animation
        delete d->ref_canvas;
    }
    delete d->anim;
    delete d;
}

extern "C" void nvv_size(const nvv_doc* d, float* w, float* h) {
    *w = d->w;
    *h = d->h;
}

extern "C" float nvv_frames(const nvv_doc* d) { return d->anim->totalFrame(); }
extern "C" float nvv_duration(const nvv_doc* d) { return d->anim->duration(); }

extern "C" int nvv_set_frame(nvv_doc* d, float frame) {
    auto r = d->anim->frame(frame);
    return (r == Result::Success || r == Result::InsufficientCondition) ? 0 : -1;
}

// Affine of a ThorVG 3x3 matrix (row-major e11 e12 e13 / e21 e22 e23).
static void affine(const Matrix& m, float out[6]) {
    out[0] = m.e11; out[1] = m.e21; out[2] = m.e12; out[3] = m.e22; out[4] = m.e13; out[5] = m.e23;
}

static Matrix mul(const Matrix& a, const Matrix& b) {
    Matrix r;
    r.e11 = a.e11 * b.e11 + a.e12 * b.e21 + a.e13 * b.e31;
    r.e12 = a.e11 * b.e12 + a.e12 * b.e22 + a.e13 * b.e32;
    r.e13 = a.e11 * b.e13 + a.e12 * b.e23 + a.e13 * b.e33;
    r.e21 = a.e21 * b.e11 + a.e22 * b.e21 + a.e23 * b.e31;
    r.e22 = a.e21 * b.e12 + a.e22 * b.e22 + a.e23 * b.e32;
    r.e23 = a.e21 * b.e13 + a.e22 * b.e23 + a.e23 * b.e33;
    r.e31 = a.e31 * b.e11 + a.e32 * b.e21 + a.e33 * b.e31;
    r.e32 = a.e31 * b.e12 + a.e32 * b.e22 + a.e33 * b.e32;
    r.e33 = a.e31 * b.e13 + a.e32 * b.e23 + a.e33 * b.e33;
    return r;
}

static void paintOf(const Fill* f, uint8_t r, uint8_t g, uint8_t b, uint8_t a, nvv_paint* out) {
    memset(out, 0, sizeof(*out));
    out->m[0] = 1; out->m[3] = 1;
    if (f) {
        const Fill::ColorStop* stops = nullptr;
        out->n_stops = f->colorStops(&stops);
        out->stops = (const nvv_stop*)stops; // same layout: float + 4 bytes
        out->spread = (uint8_t)f->spread();
        affine(f->transform(), out->m);
        if (f->type() == Type::LinearGradient) {
            out->kind = NVV_PAINT_LINEAR;
            static_cast<const LinearGradient*>(f)->linear(&out->geom[0], &out->geom[1], &out->geom[2], &out->geom[3]);
        } else if (f->type() == Type::RadialGradient) {
            out->kind = NVV_PAINT_RADIAL;
            static_cast<const RadialGradient*>(f)->radial(&out->geom[0], &out->geom[1], &out->geom[2], &out->geom[3], &out->geom[4], &out->geom[5]);
        }
        return;
    }
    if (a > 0) {
        out->kind = NVV_PAINT_SOLID;
        out->rgba[0] = r; out->rgba[1] = g; out->rgba[2] = b; out->rgba[3] = a;
    }
}

struct Walk {
    void (*emit)(void*, const nvv_shape*);
    void* ctx;
};

static bool visit(const Paint* p, void* data) {
    if (p->type() != Type::Shape) return true;
    auto w = (Walk*)data;
    // Visible only if it and every ancestor are; world transform and opacity
    // accumulate up the chain.
    Matrix world = const_cast<Paint*>(p)->transform();
    float opacity = p->opacity() / 255.0f;
    if (!p->visible()) return true;
    for (auto a = p->parent(); a; a = a->parent()) {
        if (!a->visible()) return true;
        world = mul(const_cast<Paint*>(a)->transform(), world);
        opacity *= a->opacity() / 255.0f;
    }
    if (opacity <= 0.0f) return true;
    auto s = static_cast<const Shape*>(p);
    nvv_shape out;
    memset(&out, 0, sizeof(out));
    affine(world, out.m);
    out.opacity = opacity;
    out.fill_rule = (uint8_t)s->fillRule();
    uint8_t r = 0, g = 0, b = 0, a = 0;
    s->fill(&r, &g, &b, &a);
    paintOf(s->fill(), r, g, b, a, &out.fill);
    out.stroke_width = s->strokeWidth();
    r = g = b = a = 0;
    s->strokeFill(&r, &g, &b, &a);
    if (out.stroke_width > 0) paintOf(s->strokeFill(), r, g, b, a, &out.stroke);
    out.cap = (uint8_t)s->strokeCap();
    out.join = (uint8_t)s->strokeJoin();
    out.miter_limit = s->strokeMiterlimit();
    out.n_dash = s->strokeDash(&out.dash, &out.dash_offset);
    out.trim_each = to<ShapeImpl>(const_cast<Shape*>(s))->trimpath(&out.trim_begin, &out.trim_end) ? 1 : 0;
    const PathCommand* cmds = nullptr;
    const Point* pts = nullptr;
    s->path(&cmds, &out.n_cmds, &pts, &out.n_pts);
    out.cmds = (const uint8_t*)cmds;
    out.pts = (const float*)pts;
    if (out.n_cmds > 0 && (out.fill.kind != NVV_PAINT_NONE || out.stroke.kind != NVV_PAINT_NONE)) w->emit(w->ctx, &out);
    return true;
}

extern "C" void nvv_walk(nvv_doc* d, void (*emit)(void*, const nvv_shape*), void* ctx) {
    Walk w{emit, ctx};
    auto acc = Accessor::gen();
    acc->set(d->picture, visit, &w);
    delete acc;
}

extern "C" int nvv_render_reference(nvv_doc* d, uint32_t* pixels, uint32_t w, uint32_t h) {
    if (!d->ref_canvas) {
        d->ref_canvas = SwCanvas::gen();
        if (!d->ref_canvas) return -1;
        d->picture->ref(); // shared with the animation; the canvas must not free it
        float k = (d->w > 0 && d->h > 0) ? ((float)w / d->w < (float)h / d->h ? (float)w / d->w : (float)h / d->h) : 1.0f;
        d->picture->scale(k);
        d->ref_canvas->add(d->picture);
        d->ref_w = w;
        d->ref_h = h;
    }
    if (w != d->ref_w || h != d->ref_h) return -1; // one size per document
    d->ref_canvas->target(pixels, w, w, h, ColorSpace::ARGB8888);
    d->ref_canvas->update();
    d->ref_canvas->draw(true);
    d->ref_canvas->sync();
    return 0;
}
