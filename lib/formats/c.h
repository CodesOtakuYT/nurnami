// Format constants only (no library is linked): every value in the formats table
// comes from the defining header.
#include <drm_fourcc.h>             // pinned libdrm: DRM / Wayland dmabuf + shm fourccs
#include <spa/param/video/raw.h>    // PipeWire video formats
#include <spa/param/audio/raw.h>    // PipeWire audio formats
#include <libavutil/pixfmt.h>       // FFmpeg pixel formats
#include <libavutil/samplefmt.h>    // FFmpeg sample formats
