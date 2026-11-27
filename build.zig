//! Layered build. Each `lib/<name>` is an independent module that only imports
//! the layers listed for it below. Higher layers orchestrate lower ones; nothing
//! imports upward. Tools and the headless harness are built from the same modules.
const std = @import("std");

const Lib = struct {
    name: []const u8,
    deps: []const []const u8,
    /// C libraries with a lib/<name>/c.h translated and imported as "c".
    c_libs: []const []const u8 = &.{},
    /// Header-only C dependencies: system include directories the c.h translation
    /// needs. Nothing is linked (pkg-config would add -l flags that leak into every
    /// executable using the lib).
    c_headers: []const []const u8 = &.{},
    /// Use this lib's translated C binding as "c" (shared C types across libraries:
    /// one FFmpeg AVPacket type, not one per library).
    c_from: ?[]const u8 = null,
    /// Libraries built here from pinned sources (see `vendoredLib`); their headers
    /// join the c.h translation and the static library is linked.
    vendored: []const []const u8 = &.{},
    /// Link-only system libraries (no header translation).
    link: []const []const u8 = &.{},
    /// wayland-protocols XMLs (relative to the pinned checkout) to generate client code for.
    /// Headers land in a generated include dir with a `protocols.h` umbrella.
    wayland_protocols: []const []const u8 = &.{},
    /// GLSL files in lib/<name>/shaders/, compiled to SPIR-V and imported as "spirv"
    /// (`spirv.@"fill.comp"` is a 4-byte-aligned SPIR-V slice).
    shaders: []const []const u8 = &.{},
    /// C/C++ glue in lib/<name>/ compiled into the module against its vendored
    /// libraries' headers (with their flags).
    cpp_sources: []const []const u8 = &.{},
    /// Generated or pinned files the lib's code imports (and nothing else gets
    /// them: building a tool never waits for test clips it doesn't use).
    assets: []const Asset = &.{},
};

/// What a module may import beside libraries: the test clips (ffmpeg-made),
/// the pinned test font, the UI face, the Lucide icons, the vector fixtures,
/// the tools' pixel helpers.
const Asset = enum { test_media, test_fonts, fonts, icons, test_vectors, pix };

/// Layer table, bottom to top. Order matters: a lib may only depend on libs above it in this list.
const libs = [_]Lib{
    // L0 — OS
    .{ .name = "sys", .deps = &.{} },
    .{ .name = "formats", .deps = &.{"vulkan"}, .c_headers = &.{"/usr/include/spa-0.2"} },
    // Geometry + interpolation/easing: one Rect/Edges for every library.
    .{ .name = "geom", .deps = &.{} },
    .{ .name = "flex", .deps = &.{"geom"}, .vendored = &.{"yoga"} },
    .{ .name = "dbus", .deps = &.{"sys"}, .c_libs = &.{"libsystemd"} },
    .{ .name = "portal", .deps = &.{ "sys", "dbus" } },
    // What a cgroup's processes use: CPU, memory, files, disk, GPU (NVML).
    .{ .name = "sysmon", .deps = &.{"sys"} },
    // Run logs (nurnami-run): read live, one published status per run.
    .{ .name = "runs", .deps = &.{ "sys", "sysmon" } },
    // Sharing the machine between runs: admission by reservation, systemd
    // scopes (cgroups) to hold each run to it.
    .{ .name = "sched", .deps = &.{ "sys", "dbus", "runs", "sysmon" } },
    .{ .name = "store", .deps = &.{ "sys", "portal" } },
    .{ .name = "container", .deps = &.{"sys"}, .c_libs = &.{ "libavformat", "libavcodec", "libavutil", "libswresample", "libavfilter", "libswscale" }, .assets = &.{.test_media} },
    // L1 — device/platform libraries, independent of each other
    .{ .name = "gpu", .deps = &.{ "sys", "geom", "vulkan" }, .link = &.{"vulkan"}, .shaders = &.{ "test_gradient.comp", "quad.vert", "quad.frag", "yuv_to_rgba.comp", "rgb_to_yuv.comp" } },
    .{
        .name = "wl",
        .deps = &.{"sys"},
        .c_libs = &.{ "wayland-client", "xkbcommon" },
        .wayland_protocols = &.{
            "stable/xdg-shell/xdg-shell.xml",
            "stable/viewporter/viewporter.xml",
            "stable/linux-dmabuf/linux-dmabuf-v1.xml",
            "stable/presentation-time/presentation-time.xml",
            "stable/tablet/tablet-v2.xml",
            "staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml",
            "staging/fifo/fifo-v1.xml",
            "staging/fractional-scale/fractional-scale-v1.xml",
            "staging/cursor-shape/cursor-shape-v1.xml",
            "staging/tearing-control/tearing-control-v1.xml",
            "staging/color-management/color-management-v1.xml",
            "staging/single-pixel-buffer/single-pixel-buffer-v1.xml",
            "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml",
            "unstable/relative-pointer/relative-pointer-unstable-v1.xml",
            "unstable/pointer-constraints/pointer-constraints-unstable-v1.xml",
            "unstable/text-input/text-input-unstable-v3.xml",
        },
    },
    .{ .name = "pipewire", .deps = &.{"sys"}, .c_libs = &.{"libpipewire-0.3"} },
    .{ .name = "audio", .deps = &.{ "sys", "formats", "pipewire" }, .c_from = "pipewire" },
    // L2 — GPU-backed subsystems
    .{ .name = "text", .deps = &.{"gpu"}, .c_libs = &.{ "freetype2", "harfbuzz", "icu-uc", "libunibreak" }, .vendored = &.{"sheenbidi"}, .assets = &.{.test_fonts} },
    // Declarative UI (Compose-style): layout, state, interaction, widgets.
    // Vector graphics: SVG/Lottie documents (ThorVG's model) rendered by our GPU
    // path rasterizer.
    .{ .name = "vector", .deps = &.{ "sys", "gpu", "geom" }, .vendored = &.{"thorvg"}, .cpp_sources = &.{"tvg_glue.cpp"}, .shaders = &.{ "vector_bounds.comp", "vector_bin.comp", "vector_flatten.comp", "vector_measure.comp", "vector_stroke.comp", "vector_raster.comp" }, .assets = &.{.test_vectors} },
    .{ .name = "ui", .deps = &.{ "gpu", "text", "geom", "vector" }, .assets = &.{.test_fonts} },
    .{ .name = "media", .deps = &.{ "sys", "gpu", "formats", "container", "geom" }, .c_from = "container", .shaders = &.{ "mix.comp", "luma.comp", "splat.comp", "resolve.comp", "metric.comp", "thumb.comp", "fit.comp", "composite.comp", "wave_peaks.comp", "wave_draw.comp" }, .assets = &.{.test_media} },
    .{ .name = "capture", .deps = &.{ "sys", "gpu", "pipewire", "formats", "media" }, .c_from = "pipewire", .shaders = &.{"yuy2.comp"} },
    .{ .name = "annotate", .deps = &.{ "sys", "gpu", "media", "vector" }, .c_from = "container", .assets = &.{.test_media} },
    // Editing: a cut timeline (clips, edits, undo) — pure data, no GPU.
    .{ .name = "timeline", .deps = &.{} },
    .{ .name = "fft", .deps = &.{"gpu"}, .shaders = &.{ "fft.comp", "fft_load.comp", "fft_spectrum.comp" } },
    .{ .name = "present", .deps = &.{ "sys", "gpu", "wl", "formats" } },
    // L3 — platform: the outside world (Wayland, or headless) behind one interface
    .{ .name = "platform", .deps = &.{ "sys", "gpu", "wl", "present" } },
    // L3 — scene: surface tree over gpu images, presenter-agnostic (headless or wayland)
    .{ .name = "scene", .deps = &.{ "flex", "gpu", "geom" } },
    // L4 — runtime: orchestrates everything
    .{ .name = "runtime", .deps = &.{ "sys", "gpu", "platform", "audio", "text", "media", "scene", "flex", "vector", "annotate", "fft", "dbus", "portal", "store" }, .assets = &.{.test_media} },
    // L5 — editing on the runtime: sessions (cut + player + export) and the strip widget
    // L6 — an app's window with panels, interface, toasts, drops (apps wire it).
    .{ .name = "shell", .deps = &.{ "runtime", "ui" }, .assets = &.{.test_fonts} },
    // The debug overlay for a Player and the GPU.
    .{ .name = "inspect", .deps = &.{ "runtime", "ui" }, .assets = &.{ .fonts, .icons } },
    .{ .name = "rundash", .deps = &.{ "runtime", "ui", "shell", "runs", "sysmon" }, .assets = &.{ .fonts, .icons } },
    .{ .name = "editor", .deps = &.{ "runtime", "ui", "timeline", "capture", "container", "shell" }, .c_from = "container", .assets = &.{ .test_media, .test_fonts, .fonts, .icons } },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const vk_headers = b.dependency("vulkan_headers", .{});
    const libdrm = b.dependency("libdrm", .{});
    const vulkan = b.dependency("vulkan_zig", .{
        .registry = vk_headers.path("registry/vk.xml"),
        .video = vk_headers.path("registry/video.xml"),
    }).module("vulkan-zig");

    // Pinned fonts for tests and the harness (reproducible goldens).
    const test_fonts = blk: {
        const inter = b.dependency("inter", .{});
        const wf = b.addWriteFiles();
        _ = wf.addCopyFile(inter.path("extras/ttf/Inter-Regular.ttf"), "Inter-Regular.ttf");
        break :blk b.createModule(.{ .root_source_file = wf.add("test_fonts.zig",
            \\pub const inter_regular = @embedFile("Inter-Regular.ttf");
            \\
        ) });
    };

    // UI icons: the Lucide SVGs (pinned), one declaration per icon generated at
    // configure time (`icons.play`, `icons.@"volume-2"`, … — SVG bytes, drawn by
    // lib/vector). Only the icons referenced get embedded.
    const icons = blk: {
        const lucide = b.dependency("lucide", .{});
        const wf = b.addWriteFiles();
        _ = wf.addCopyDirectory(lucide.path("icons"), "icons", .{ .include_extensions = &.{".svg"} });
        const root = lucide.builder.root;
        var dir = root.root_dir.handle.openDir(b.graph.io, b.pathJoin(&.{ root.sub_path, "icons" }), .{ .iterate = true }) catch @panic("lucide icons/");
        defer dir.close(b.graph.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(b.graph.io) catch @panic("lucide icons/")) |e| {
            if (e.kind == .file and std.mem.endsWith(u8, e.name, ".svg")) names.append(b.allocator, b.dupe(e.name[0 .. e.name.len - 4])) catch @panic("oom");
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        var src: std.ArrayList(u8) = .empty;
        src.appendSlice(b.allocator, "//! Lucide icons (ISC): SVG bytes per name.\n") catch @panic("oom");
        for (names.items) |n| src.print(b.allocator, "pub const @\"{s}\": []const u8 = @embedFile(\"icons/{s}.svg\");\n", .{ n, n }) catch @panic("oom");
        break :blk b.createModule(.{ .root_source_file = wf.add("icons.zig", src.items) });
    };

    // Deterministic test clips (30 frames of testsrc2), generated by the ffmpeg CLI at
    // build time; tests get their paths (files are read through io_uring).
    const test_media = blk: {
        const opts = b.addOptions();
        const Clip = struct { name: []const u8, args: []const []const u8 };
        const clips = [_]Clip{
            .{ .name = "h264", .args = &.{ "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-bf", "2" } },
            // Several GOPs (keyframe every 10, closed) with B-frames: smart rendering.
            .{ .name = "h264_gops", .args = &.{ "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-bf", "2", "-g", "10", "-keyint_min", "10", "-sc_threshold", "0" } },
            .{ .name = "hevc", .args = &.{ "-c:v", "libx265", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-x265-params", "log-level=none" } },
            .{ .name = "hevc10", .args = &.{ "-c:v", "libx265", "-preset", "veryfast", "-pix_fmt", "yuv420p10le", "-x265-params", "log-level=none" } },
            .{ .name = "av1", .args = &.{ "-c:v", "libsvtav1", "-preset", "10", "-pix_fmt", "yuv420p", "-svtav1-params", "lp=1" } },
        };
        for (clips) |clip| {
            const cmd = b.addSystemCommand(&.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-frames:v", "30", "-threads", "1", "-color_range", "tv", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709" });
            cmd.addArgs(clip.args);
            cmd.setEnvironmentVariable("SVT_LOG", "1"); // SVT-AV1: errors only on stderr
            const out = cmd.addOutputFileArg(b.fmt("{s}.mkv", .{clip.name}));
            opts.addOptionPath(clip.name, out);

            // Independent reference: FFmpeg *software* decode of frame 15 → RGBA (PAM),
            // BT.709 limited range, accurate rounding, full chroma interpolation.
            const ref = b.addSystemCommand(&.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-hwaccel", "none", "-i" });
            ref.addFileArg(out);
            ref.addArgs(&.{ "-vf", "select=eq(n\\,15),scale=in_color_matrix=bt709:in_range=tv:out_range=pc:flags=accurate_rnd+full_chroma_int+bilinear,format=rgba", "-frames:v", "1", "-f", "image2", "-c:v", "pam" });
            opts.addOptionPath(b.fmt("{s}_frame15", .{clip.name}), ref.addOutputFileArg(b.fmt("{s}_frame15.pam", .{clip.name})));
        }
        // Video + audio (1 kHz tone, AAC 48 kHz stereo), 2 s: A/V sync tests.
        const av = b.addSystemCommand(&.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000", "-t", "2", "-threads", "1", "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-ac", "2", "-ar", "48000" });
        opts.addOptionPath("av", av.addOutputFileArg("av.mkv"));
        // MPEG-TS: timestamps start at ~1.4 s (the muxer's default offset), audio a
        // little before video — times must still read as ns from the file's start.
        const ts = b.addSystemCommand(&.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000", "-t", "2", "-threads", "1", "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac", "-ac", "2", "-ar", "48000" });
        opts.addOptionPath("ts_offset", ts.addOutputFileArg("offset.ts"));
        // 60 fps, a still aperiodic texture (blurred noise, made once and repeated:
        // a periodic pattern lets a wrong vector match a whole period away) in
        // colour, scrolling diagonally (≈ −3.2, −1.8 px/frame: content moves up-left),
        // near-lossless: interpolation from the even frames is checked against the
        // odd ones, and tracking against the known motion.
        const motion = b.addSystemCommand(&.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "color=c=gray:s=640x360:r=60:d=1,noise=c0s=100:c0f=u:c1s=60:c1f=u:c2s=60:c2f=u,gblur=sigma=2.5,eq=contrast=3,loop=loop=-1:size=1:start=0", "-vf", "scroll=h=0.005:v=0.005", "-frames:v", "24", "-threads", "1", "-c:v", "libx264", "-preset", "veryfast", "-crf", "8", "-pix_fmt", "yuv420p", "-bf", "0", "-color_range", "tv", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709" });
        opts.addOptionPath("motion60", motion.addOutputFileArg("motion60.mkv"));
        // Seek fixture: 10 s at 30 fps, keyframe every 2 s, B-frames (frame-exact seeks
        // must decode from the previous keyframe through non-reference frames).
        const seek = b.addSystemCommand(&.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-t", "10", "-threads", "1", "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-bf", "2", "-g", "60", "-keyint_min", "60", "-sc_threshold", "0" });
        opts.addOptionPath("seek", seek.addOutputFileArg("seek.mkv"));
        // Editing scenarios: 6 s at 30 fps with a 1 kHz tone, a keyframe every
        // second (smart export copies whole GOPs), MP4 like a camera's file.
        const edit = b.addSystemCommand(&.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000", "-t", "6", "-threads", "1", "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-c:a", "aac", "-ac", "2", "-ar", "48000" });
        opts.addOptionPath("edit", edit.addOutputFileArg("edit.mp4"));
        // Subtitles + tracks: an external SRT, and a 3 s file with two tagged audio
        // tracks (440 Hz "eng", 880 Hz "fra") and that SRT embedded as a stream.
        opts.addOptionPath("srt", b.path("tests/media/sample.srt"));
        const multi = b.addSystemCommand(&.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000", "-i" });
        multi.addFileArg(b.path("tests/media/sample.srt"));
        multi.addArgs(&.{ "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s", "-t", "3", "-threads", "1", "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-ac", "2", "-c:s", "ass", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=fra", "-metadata:s:a:1", "title=Second", "-metadata:s:s:0", "language=eng" });
        opts.addOptionPath("multi", multi.addOutputFileArg("multi.mkv"));
        break :blk opts.createModule();
    };

    var mods = std.StringHashMap(*std.Build.Module).init(b.allocator);
    mods.put("vulkan", vulkan) catch @panic("oom");

    // Media to try the editor with: varied sizes, rates, aspect ratios, with and
    // without audio, an audio-only file (zig build editor-media → zig-out/editor-media).
    {
        const media_step = b.step("editor-media", "Generate varied clips to try nurnami-edit with (zig-out/editor-media)");
        const enc = [_][]const u8{ "-threads", "4", "-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-pix_fmt", "yuv420p", "-g", "60" };
        const aenc = [_][]const u8{ "-c:a", "aac", "-b:a", "160k", "-ar", "48000", "-ac", "2" };
        const Clip = struct { name: []const u8, args: []const []const u8 };
        const clips = [_]Clip{
            // A busy 1080p30 picture with a tone that changes pitch every 2 s.
            .{ .name = "patterns-1080p30.mkv", .args = &.{ "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:duration=12", "-f", "lavfi", "-i", "aevalsrc='0.3*sin(2*PI*(220+110*floor(t/2))*t)|0.3*sin(2*PI*(220+110*floor(t/2))*t)':s=48000:d=12" } },
            // Moving fractal at 720p60 with a slow two-tone chord.
            .{ .name = "fractal-720p60.mkv", .args = &.{ "-f", "lavfi", "-i", "mandelbrot=size=1280x720:rate=60,trim=duration=10", "-f", "lavfi", "-i", "aevalsrc='0.2*sin(2*PI*330*t)+0.2*sin(2*PI*495*t)|0.2*sin(2*PI*330*t)+0.2*sin(2*PI*415*t)':s=48000:d=10" } },
            // Portrait phone video (1080×1920), no audio.
            .{ .name = "portrait-1080x1920-silent.mkv", .args = &.{ "-f", "lavfi", "-i", "life=size=540x960:rate=30:mold=10:ratio=0.2:death_color=#101828:life_color=#7dd3fc,scale=1080:1920:flags=neighbor,trim=duration=8" } },
            // 4K25 bars with a 1 kHz line-up tone.
            .{ .name = "bars-4k25.mkv", .args = &.{ "-f", "lavfi", "-i", "smptehdbars=size=3840x2160:rate=25:duration=5", "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000:duration=5" } },
            // A colour gradient sweep (good for opacity / blend checks), square 1080×1080.
            .{ .name = "gradient-square-1080.mkv", .args = &.{ "-f", "lavfi", "-i", "gradients=size=1080x1080:rate=30:speed=0.03:duration=10", "-f", "lavfi", "-i", "anoisesrc=color=pink:amplitude=0.15:sample_rate=48000:duration=10" } },
            // Music-like audio only: a pulsing chord progression, 30 s.
            .{ .name = "chords-audio-only.flac", .args = &.{ "-f", "lavfi", "-i", "aevalsrc='(0.15*sin(2*PI*(220*pow(2,mod(floor(t/4),4)/12))*t)+0.12*sin(2*PI*(277*pow(2,mod(floor(t/4),4)/12))*t)+0.1*sin(2*PI*(330*pow(2,mod(floor(t/4),4)/12))*t))*(0.6+0.4*sin(2*PI*2*t))|(0.15*sin(2*PI*(220*pow(2,mod(floor(t/4),4)/12))*t)+0.12*sin(2*PI*(277*pow(2,mod(floor(t/4),4)/12))*t)+0.1*sin(2*PI*(330*pow(2,mod(floor(t/4),4)/12))*t))*(0.6+0.4*sin(2*PI*2*t+1))':s=48000:d=30" } },
        };
        for (clips) |cl| {
            const cmd = b.addSystemCommand(&.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y" });
            cmd.addArgs(cl.args);
            const audio_only = std.mem.endsWith(u8, cl.name, ".flac");
            if (!audio_only) cmd.addArgs(&enc);
            if (audio_only) cmd.addArgs(&.{ "-c:a", "flac" }) else if (!std.mem.endsWith(u8, cl.name, "-silent.mkv")) cmd.addArgs(&aenc);
            const out = cmd.addOutputFileArg(cl.name);
            media_step.dependOn(&b.addInstallFileWithDir(out, .{ .custom = "editor-media" }, cl.name).step);
        }
    }

    const test_step = b.step("test", "Headless tests: every non-GUI layer + the harness (no windows, no audio)");
    const test_gui_step = b.step("test-gui", "Tests that open windows / play audio on the desktop (wl, present, audio)");
    // Compile every test (GUI ones included) without running any: catches breakage in
    // suites that only run on request.
    const check_step = b.step("check", "Compile all tests and executables, run nothing");

    const pix = b.createModule(.{ .root_source_file = b.path("tools/common/pix.zig"), .target = target, .optimize = optimize });
    const assets: Assets = .{ .b = b, .test_media = test_media, .test_fonts = test_fonts, .icons = icons, .pix = pix };
    var c_mods = std.StringHashMap(*std.Build.Module).init(b.allocator);
    inline for (libs) |l| {
        const m = b.addModule(l.name, .{
            .root_source_file = b.path("lib/" ++ l.name ++ "/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        for (l.deps) |d| m.addImport(d, mods.get(d) orelse @panic("layer order: " ++ l.name));
        for (l.link) |c| m.linkSystemLibrary(c, .{});
        if (l.shaders.len > 0) m.addImport("spirv", shaderModule(b, "lib/" ++ l.name ++ "/shaders", l.shaders, optimize));
        if (l.c_libs.len > 0 or l.c_headers.len > 0 or l.vendored.len > 0) {
            // Each C-backed layer owns lib/<name>/c.h; it is translated once and imported as "c".
            const tc = b.addTranslateC(.{
                .root_source_file = b.path("lib/" ++ l.name ++ "/c.h"),
                .target = target,
                .optimize = optimize,
            });
            // C headers that include <vulkan/vulkan.h> (FFmpeg's hwcontext_vulkan.h) see
            // the pinned Vulkan-Headers, not /usr/include.
            tc.addIncludePath(vk_headers.path("include"));
            for (l.c_libs) |c| {
                tc.linkSystemLibrary(c, .{});
                m.linkSystemLibrary(c, .{});
            }
            for (l.c_headers) |dir| tc.addSystemIncludePath(.{ .cwd_relative = dir }); // headers only
            for (l.vendored) |v| {
                const vl = vendoredLib(b, v, target, optimize);
                for (vl.includes) |i| tc.addIncludePath(i);
                m.linkLibrary(vl.lib);
                // This lib's own C/C++ glue, compiled against the vendored headers.
                for (l.cpp_sources) |src| {
                    for (vl.includes) |i| m.addIncludePath(i);
                    m.addCSourceFile(.{ .file = b.path(b.fmt("lib/{s}/{s}", .{ l.name, src })), .flags = vl.flags });
                }
            }
            tc.addIncludePath(libdrm.path("include/drm")); // pinned drm_fourcc.h
            if (l.wayland_protocols.len > 0) {
                const gen = waylandProtocols(b, m, l.wayland_protocols);
                tc.addIncludePath(gen);
            }
            const cm = tc.createModule();
            c_mods.put(l.name, cm) catch @panic("oom");
            m.addImport("c", cm);
        }
        if (l.c_from) |from| m.addImport("c", c_mods.get(from) orelse @panic("c_from: lib must come earlier"));
        mods.put(l.name, m) catch @panic("oom");

        for (l.assets) |a| assets.add(m, a);
        const t = b.addTest(.{ .name = l.name, .root_module = m });
        // Suites that open windows (compositor) or play audio run only on request.
        const gui = comptime for ([_][]const u8{ "wl", "present", "audio" }) |g| {
            if (std.mem.eql(u8, g, l.name)) break true;
        } else false;
        (if (gui) test_gui_step else test_step).dependOn(&b.addRunArtifact(t).step);
        check_step.dependOn(&t.step);
    }

    // Every executable lists the libraries it may use and gets nothing else: a
    // tool that only declares `container` can't reach the GPU or Wayland — the
    // build proves the libraries are decoupled.
    const Exe = struct { name: []const u8, path: []const u8, step: []const u8, desc: []const u8, deps: []const []const u8, assets: []const Asset = &.{} };
    const exes = [_]Exe{
        .{ .name = "nurnami", .path = "app/main.zig", .step = "run", .desc = "Run the runtime", .deps = &.{ "runtime", "ui", "shell" }, .assets = &.{ .test_fonts, .test_media } },
        .{ .name = "nurnami-edit", .path = "app/editor/main.zig", .step = "edit", .desc = "Cut editor: zig build edit -- <file>", .deps = &.{ "runtime", "ui", "vector", "timeline", "editor" } },
        .{ .name = "nurnami-play", .path = "app/player/main.zig", .step = "play", .desc = "Video player: zig build play -- <file>", .deps = &.{ "runtime", "ui", "vector", "timeline", "editor", "shell", "inspect" }, .assets = &.{ .test_fonts, .icons } },
        .{ .name = "nurnami-wall", .path = "app/wall.zig", .step = "wall", .desc = "One stream on many outputs + many streams: zig build wall -- <file>", .deps = &.{ "runtime", "ui", "shell" }, .assets = &.{ .test_fonts, .test_media } },
        .{ .name = "nurnami-harness", .path = "tools/harness/main.zig", .step = "harness", .desc = "Headless test harness (no Wayland)", .deps = &.{ "gpu", "media", "scene", "text", "sys" }, .assets = &.{ .test_fonts, .test_media, .pix } },
        .{ .name = "nurnami-ctl", .path = "tools/ctl/main.zig", .step = "ctl", .desc = "Dev tooling built on the runtime libs", .deps = &.{ "gpu", "media", "wl", "formats", "sys" }, .assets = &.{.pix} },
        .{ .name = "nurnami-probe", .path = "tools/probe/main.zig", .step = "probe", .desc = "What's in a media file (container only): zig build probe -- <file>", .deps = &.{ "container", "sys" } },
        .{ .name = "nurnami-record", .path = "tools/record/main.zig", .step = "record", .desc = "Record the screen + audio on the GPU: zig build record -- <out.mkv>", .deps = &.{ "sys", "dbus", "portal", "pipewire", "capture", "audio", "gpu", "media", "container" } },
        .{ .name = "nurnami-transcode", .path = "tools/transcode/main.zig", .step = "transcode", .desc = "GPU transcode (Vulkan decode→encode): zig build transcode -- <in> <out>", .deps = &.{ "container", "media", "gpu", "sys" } },
        .{ .name = "nurnami-eval", .path = "tools/eval/main.zig", .step = "eval", .desc = "Frame interpolation quality (PSNR vs dropped frames): zig build eval -- <file>", .deps = &.{ "media", "gpu", "sys" } },
        .{ .name = "nurnami-guard", .path = "tools/guard/main.zig", .step = "guard", .desc = "Claude Code hooks: existing tests guarded, the suite green before stopping", .deps = &.{} },
        .{ .name = "nurnami-runs", .path = "app/runs/main.zig", .step = "runs", .desc = "The runs dashboard: everything nurnami-run supervises, live", .deps = &.{ "runtime", "rundash" } },
        .{ .name = "nurnami-run", .path = "tools/run/main.zig", .step = "runner", .desc = "Run a command so it can't hang its caller (log, stall stacks, detach/wait/follow/show/list/kill/reap/retry)", .deps = &.{ "sys", "runs", "sysmon", "sched" } },
        .{ .name = "nurnami-remux", .path = "tools/remux/main.zig", .step = "remux", .desc = "Copy streams into another container (container only): zig build remux -- <in> <out>", .deps = &.{ "container", "sys" } },
    };
    for (exes) |e| {
        const exe = b.addExecutable(.{
            .name = e.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(e.path),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        for (e.deps) |d| exe.root_module.addImport(d, mods.get(d) orelse @panic("unknown lib"));
        for (e.assets) |a| assets.add(exe.root_module, a);
        check_step.dependOn(&exe.step);
        b.installArtifact(exe);
        const run = b.addRunArtifact(exe);
        run.setCwd(b.path("."));
        run.addPassthruArgs();
        b.step(e.step, e.desc).dependOn(&run.step);
        // The harness is part of the test suite, not an optional extra.
        if (std.mem.eql(u8, e.step, "harness"))
            exe.root_module.addImport("spirv", shaderModule(b, "tools/harness/shaders", &.{ "textured.vert", "textured.frag", "diff.comp" }, optimize));
        // Every program's own unit tests (pure logic: keymaps, parsers, stores).
        const ut = b.addTest(.{ .name = b.fmt("{s}-unit", .{e.name}), .root_module = exe.root_module });
        test_step.dependOn(&b.addRunArtifact(ut).step);
        if (std.mem.eql(u8, e.step, "harness")) {
            const t = b.addRunArtifact(exe);
            t.setCwd(b.path("."));
            test_step.dependOn(&t.step);
        }
    }
}

/// The asset modules, added to a module by name (see `Asset`).
const Assets = struct {
    b: *std.Build,
    test_media: *std.Build.Module,
    test_fonts: *std.Build.Module,
    icons: *std.Build.Module,
    pix: *std.Build.Module,

    fn add(a: Assets, m: *std.Build.Module, which: Asset) void {
        switch (which) {
            .test_media => m.addImport("test_media", a.test_media),
            .test_fonts => m.addImport("test_fonts", a.test_fonts),
            // The UI face: the pinned font tests use too.
            .fonts => m.addImport("fonts", a.test_fonts),
            .icons => m.addImport("icons", a.icons),
            .pix => m.addImport("pix", a.pix),
            .test_vectors => {
                const b = a.b;
                m.addAnonymousImport("test_shapes_svg", .{ .root_source_file = b.path("tests/vector/shapes.svg") });
                m.addAnonymousImport("test_strokes_svg", .{ .root_source_file = b.path("tests/vector/strokes.svg") });
                m.addAnonymousImport("test_masks_svg", .{ .root_source_file = b.path("tests/vector/masks.svg") });
                m.addAnonymousImport("test_blends_svg", .{ .root_source_file = b.path("tests/vector/blends.svg") });
                m.addAnonymousImport("test_blends_nonsep_svg", .{ .root_source_file = b.path("tests/vector/blends_nonsep.svg") });
                m.addAnonymousImport("test_icons20_svg", .{ .root_source_file = b.path("tests/vector/icons20.svg") });
                m.addAnonymousImport("test_slide_lottie", .{ .root_source_file = b.path("tests/vector/slide.json") });
                m.addAnonymousImport("test_spinner_lottie", .{ .root_source_file = b.path("app/player/assets/spinner.json") });
            },
        }
    }
};

/// Run wayland-scanner over pinned protocol XMLs: headers + glue C compiled into `m`.
fn waylandProtocols(b: *std.Build, m: *std.Build.Module, xmls: []const []const u8) std.Build.LazyPath {
    const protocols = b.dependency("wayland_protocols", .{});
    const wf = b.addWriteFiles();
    var umbrella: std.ArrayList(u8) = .empty;
    for (xmls) |xml| {
        const stem = std.fs.path.stem(xml);
        const header = b.fmt("{s}-client-protocol.h", .{stem});
        const hdr = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        hdr.addFileArg(protocols.path(xml));
        _ = wf.addCopyFile(hdr.addOutputFileArg(header), header);
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(protocols.path(xml));
        m.addCSourceFile(.{ .file = code.addOutputFileArg(b.fmt("{s}-protocol.c", .{stem})) });
        umbrella.print(b.allocator, "#include \"{s}\"\n", .{header}) catch @panic("oom");
    }
    _ = wf.add("protocols.h", umbrella.items);
    return wf.getDirectory();
}

/// Every .glsl include in `dir` (relative to the build root).
fn glslIncludes(b: *std.Build, dir: []const u8) []const []const u8 {
    const io = b.graph.io;
    const full = b.root.join(b.allocator, dir) catch @panic("oom");
    var d = full.root_dir.handle.openDir(io, full.sub_path, .{ .iterate = true }) catch |e| std.debug.panic("shaders: open {s}: {t}", .{ dir, e });
    defer d.close(io);
    var it = d.iterate();
    var list: std.ArrayList([]const u8) = .empty;
    while (it.next(io) catch |e| std.debug.panic("shaders: {s}: {t}", .{ dir, e })) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".glsl")) list.append(b.allocator, b.pathJoin(&.{ dir, entry.name })) catch @panic("oom");
    }
    return list.items;
}

/// glslc each shader, then generate a module embedding the SPIR-V with 4-byte alignment.
pub fn shaderModule(b: *std.Build, dir: []const u8, files: []const []const u8, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const wf = b.addWriteFiles();
    var src: std.ArrayList(u8) = .empty;
    for (files) |f| {
        const cmd = b.addSystemCommand(&.{ "glslc", "--target-env=vulkan1.4", "-Werror" });
        // Shared GLSL for every shader (lib/gpu/shaders), plus the includes next to
        // the shader. Every .glsl in both is a tracked input: a header change must
        // recompile every shader that may include it (a stale struct layout in one
        // pass reads garbage — that hung the GPU once).
        cmd.addPrefixedDirectoryArg("-I", b.path("lib/gpu/shaders"));
        for (glslIncludes(b, "lib/gpu/shaders")) |inc| cmd.addFileInput(b.path(inc));
        if (!std.mem.eql(u8, dir, "lib/gpu/shaders")) for (glslIncludes(b, dir)) |inc| cmd.addFileInput(b.path(inc));
        cmd.addArg(if (optimize == .debug) "-g" else "-O");
        cmd.addArg("-o");
        const spv_name = b.fmt("{s}.spv", .{f});
        const out = cmd.addOutputFileArg(spv_name);
        cmd.addFileArg(b.path(b.fmt("{s}/{s}", .{ dir, f })));
        _ = wf.addCopyFile(out, spv_name);
        const ext = std.fs.path.extension(f);
        const stage = if (std.mem.eql(u8, ext, ".comp")) "compute" else if (std.mem.eql(u8, ext, ".vert")) "vertex" else if (std.mem.eql(u8, ext, ".frag")) "fragment" else @panic(f);
        // One type per shader: its name, stage and code (gpu.Shader takes these).
        src.print(b.allocator,
            \\const @"{0s}_bytes" align(4) = @embedFile("{0s}.spv").*;
            \\pub const @"{0s}" = struct {{
            \\    pub const name = "{0s}";
            \\    pub const stage = .{1s};
            \\    pub const code: []align(4) const u8 = &@"{0s}_bytes";
            \\}};
            \\
        , .{ f, stage }) catch @panic("oom");
    }
    src.appendSlice(b.allocator, "pub const all = .{") catch @panic("oom");
    for (files) |f| src.print(b.allocator, " @\"{s}\",", .{f}) catch @panic("oom");
    src.appendSlice(b.allocator, " };\n") catch @panic("oom");
    const root = wf.add("spirv.zig", src.items);
    return b.createModule(.{ .root_source_file = root });
}

/// C/C++ libraries built here from pinned build.zig.zon dependencies, described as
/// data. Sources are discovered by walking `src_dir` in the fetched package at
/// configure time (deterministic: the package is pinned by content hash) — no
/// hand-written file lists; adding a library is one entry.
const Vendored = struct {
    name: []const u8,
    /// Directories (in the package) whose sources are compiled, recursively.
    src_dirs: []const []const u8,
    /// Paths (in the package) left out: subtrees or files.
    exclude: []const []const u8 = &.{},
    /// Source extensions to compile (headers are never listed).
    exts: []const []const u8,
    flags: []const []const u8 = &.{},
    cpp: bool = false,
    /// Include roots (in the package) for the library and its users.
    includes: []const []const u8 = &.{""},
    /// Contents of a generated `config.h` on the include path (build options).
    config_h: ?[]const u8 = null,
};

const vendored = [_]Vendored{
    // SheenBidi: Unicode Bidirectional Algorithm (UAX #9) for lib/text.
    .{ .name = "sheenbidi", .src_dirs = &.{"Source"}, .exclude = &.{"Source/SheenBidi.c"}, .exts = &.{".c"}, .flags = &.{"-std=c11"}, .includes = &.{ "Headers", "Source" } },
    .{ .name = "yoga", .src_dirs = &.{"yoga"}, .exts = &.{".cpp"}, .flags = &.{ "-std=c++20", "-fno-exceptions", "-fno-rtti" }, .cpp = true },
    // ThorVG: SVG + Lottie scene model (lib/vector walks it; our GPU renders it).
    // The CPU engine is built as the tests' independent reference rasterizer.
    .{
        .name = "thorvg",
        .src_dirs = &.{ "src/common", "src/renderer", "src/modules/svg", "src/modules/lottie", "src/modules/raw" },
        .exclude = &.{ "src/renderer/gpu_engine", "src/modules/lottie/jerryscript", "src/modules/lottie/tvgLottieExpressions.cpp" },
        .exts = &.{".cpp"},
        .flags = &.{ "-std=c++14", "-fno-exceptions", "-fno-rtti", "-fno-math-errno", "-DTVG_STATIC", "-Wno-unknown-pragmas" },
        .cpp = true,
        .includes = &.{ "inc", "src/common", "src/renderer", "src/renderer/cpu_engine", "src/modules/svg", "src/modules/lottie", "src/modules/lottie/rapidjson", "src/modules/raw" },
        .config_h =
        \\#define THORVG_VERSION_STRING "1.1.4"
        \\#define THORVG_CPU_ENGINE_SUPPORT 1
        \\#define THORVG_SVG_LOADER_SUPPORT 1
        \\#define THORVG_LOTTIE_LOADER_SUPPORT 1
        \\#define THORVG_FILE_IO_SUPPORT 1
        \\
        ,
    },
};

const VendoredBuild = struct { lib: *std.Build.Step.Compile, includes: []const std.Build.LazyPath, flags: []const []const u8 };

fn vendoredLib(b: *std.Build, name: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) VendoredBuild {
    const v = for (vendored) |v| {
        if (std.mem.eql(u8, v.name, name)) break v;
    } else std.debug.panic("unknown vendored library {s}", .{name});
    const dep = b.dependency(v.name, .{});
    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libcpp = v.cpp, .link_libc = !v.cpp });
    var incs: std.ArrayList(std.Build.LazyPath) = .empty;
    for (v.includes) |i| incs.append(b.allocator, dep.path(i)) catch @panic("oom");
    if (v.config_h) |text| {
        const wf = b.addWriteFiles();
        _ = wf.add("config.h", text);
        incs.append(b.allocator, wf.getDirectory()) catch @panic("oom");
    }
    for (incs.items) |i| mod.addIncludePath(i);
    mod.addCSourceFiles(.{ .root = dep.path(""), .files = sources(b, dep, v), .flags = v.flags });
    const lib = b.addLibrary(.{ .name = v.name, .linkage = .static, .root_module = mod });
    return .{ .lib = lib, .includes = incs.items, .flags = v.flags };
}

/// Every source under `v.src_dir` in the fetched package, sorted (stable order).
fn sources(b: *std.Build, dep: *std.Build.Dependency, v: Vendored) []const []const u8 {
    const io = b.graph.io;
    var list: std.ArrayList([]const u8) = .empty;
    for (v.src_dirs) |src_dir| {
        const root = dep.builder.root.join(b.allocator, src_dir) catch @panic("oom");
        var dir = root.root_dir.handle.openDir(io, root.sub_path, .{ .iterate = true }) catch |e|
            std.debug.panic("vendored {s}: open {s}: {t}", .{ v.name, src_dir, e });
        defer dir.close(io);
        var walker = dir.walk(b.allocator) catch @panic("oom");
        defer walker.deinit(io);
        walk: while (walker.next(io) catch |e| std.debug.panic("vendored {s}: walk: {t}", .{ v.name, e })) |entry| {
            if (entry.kind != .file) continue;
            const rel = b.pathJoin(&.{ src_dir, entry.path });
            for (v.exclude) |x| if (std.mem.startsWith(u8, rel, x)) continue :walk;
            for (v.exts) |ext| if (std.mem.endsWith(u8, entry.basename, ext)) {
                list.append(b.allocator, rel) catch @panic("oom");
            };
        }
    }
    if (list.items.len == 0) std.debug.panic("vendored {s}: no sources", .{v.name});
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return list.items;
}
