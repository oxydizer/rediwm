//! VAAPI H.264 encoding: enumerate DRM render nodes and open the first
//! one that can encode NV12 at the recording size; see
//! docs/plans/recording-vaapi-encoding.md. The full encoder open is the
//! capability probe — a node without a usable driver, profile or surface
//! format simply fails and the next node is tried — so nothing here needs
//! VA-API constants, and no particular node number is assumed.
const std = @import("std");
const libc = @import("c");
const av = @import("c_av");
const hw = @import("../video/hw.zig");

/// Surfaces the encoder keeps in flight (async depth plus slack; NV12 is small).
const pool_surfaces = 8;
/// P-frame QP with `rc_mode` CQP, approximating the software path's x264 CRF default.
const p_frame_qp = 23;
/// "/dev/dri/renderD" plus minor digits and the terminator.
const node_path_max = 32;
/// DRM assigns render-node minors its own range: 128..191 (0..63 are
/// primary card nodes). Scanning that whole range finds hybrid setups'
/// second GPU too; a missing minor simply fails the existence check.
const first_render_minor = 128;
const render_minor_count = 64;
const node_base = "/dev/dri/renderD";

pub const Hardware = struct {
    node: [node_path_max]u8 = undefined,
    device: *av.AVBufferRef,
    frames: *av.AVBufferRef,
    codec: *av.AVCodecContext,

    pub fn nodeName(self: *const Hardware) []const u8 {
        return std.mem.sliceTo(&self.node, 0);
    }

    pub fn deinit(self: *Hardware) void {
        // Closing the codec also releases its hw_frames_ctx reference.
        var codec: ?*av.AVCodecContext = self.codec;
        av.avcodec_free_context(&codec);
        var frames: ?*av.AVBufferRef = self.frames;
        av.av_buffer_unref(&frames);
        var device: ?*av.AVBufferRef = self.device;
        av.av_buffer_unref(&device);
    }
};

/// The first render node whose VAAPI device, NV12 frame pool and
/// h264_vaapi encoder all open at `width` x `height`, or null when the
/// caller should try NVENC. FFmpeg without the VAAPI encoder
/// returns null immediately. `reason` names the last failing step so the
/// fallback in the log is a diagnosis, not a mystery.
pub fn open(width: i32, height: i32, reason: *[]const u8) ?Hardware {
    const encoder = av.avcodec_find_encoder_by_name("h264_vaapi") orelse {
        reason.* = "FFmpeg has no h264_vaapi encoder";
        return null;
    };
    var path: [node_path_max]u8 = undefined;
    var probed: usize = 0;
    for (first_render_minor..first_render_minor + render_minor_count) |number| {
        const written = std.fmt.bufPrint(&path, "{s}{d}", .{ node_base, number }) catch break;
        path[written.len] = 0;
        const node = path[0..written.len :0];
        var stats: libc.struct_stat = undefined;
        if (libc.stat(node.ptr, &stats) != 0) continue;
        probed += 1;
        if (openOnNode(encoder, node, width, height, reason)) |hardware| return hardware;
        // A later render node may fail at a different step or succeed.
        std.log.info("VAAPI: {s} on {s}", .{ reason.*, node });
    }
    if (probed == 0) reason.* = "no DRM render nodes under /dev/dri";
    return null;
}

/// The device open reuses the video player's helper (hw.zig `Device`):
/// a VAAPI device on a render-node path, through FFmpeg only.
fn openOnNode(encoder: *const av.AVCodec, node: [:0]const u8, width: i32, height: i32, reason: *[]const u8) ?Hardware {
    var device = hw.Device.open(node) orelse {
        reason.* = "the VAAPI device did not open";
        return null;
    };
    const frames: *av.AVBufferRef = av.av_hwframe_ctx_alloc(device.ref) orelse {
        device.deinit();
        reason.* = "the NV12 frame pool was not allocated";
        return null;
    };
    const pool: *av.AVHWFramesContext = @ptrCast(@alignCast(frames.data));
    pool.format = av.AV_PIX_FMT_VAAPI;
    pool.sw_format = av.AV_PIX_FMT_NV12;
    pool.width = width;
    pool.height = height;
    pool.initial_pool_size = pool_surfaces;
    if (av.av_hwframe_ctx_init(frames) >= 0) {
        if (openEncoder(encoder, frames, width, height, reason)) |codec| {
            var hardware = Hardware{ .node = undefined, .device = device.ref, .frames = frames, .codec = codec };
            @memcpy(hardware.node[0..node.len], node);
            hardware.node[node.len] = 0;
            return hardware;
        }
    } else reason.* = "the NV12 frame pool did not initialise";
    var unref: ?*av.AVBufferRef = frames;
    av.av_buffer_unref(&unref);
    device.deinit();
    return null;
}

fn openEncoder(encoder: *const av.AVCodec, frames: *av.AVBufferRef, width: i32, height: i32, reason: *[]const u8) ?*av.AVCodecContext {
    const codec: *av.AVCodecContext = av.avcodec_alloc_context3(encoder) orelse {
        reason.* = "the h264_vaapi encoder context was not allocated";
        return null;
    };
    codec.width = width;
    codec.height = height;
    codec.pix_fmt = av.AV_PIX_FMT_VAAPI;
    codec.time_base = .{ .num = 1, .den = std.time.ms_per_s };
    codec.framerate = .{ .num = 30, .den = 1 };
    codec.gop_size = 60;
    codec.max_b_frames = 0;
    // The same BT.709 limited-range tags as the software path.
    codec.colorspace = av.AVCOL_SPC_BT709;
    codec.color_primaries = av.AVCOL_PRI_BT709;
    codec.color_trc = av.AVCOL_TRC_BT709;
    codec.color_range = av.AVCOL_RANGE_MPEG;
    codec.flags |= av.AV_CODEC_FLAG_GLOBAL_HEADER;
    _ = av.av_opt_set(codec.priv_data, "rc_mode", "CQP", 0);
    _ = av.av_opt_set_int(codec.priv_data, "qp", p_frame_qp, 0);
    codec.hw_frames_ctx = av.av_buffer_ref(frames) orelse {
        var open_failed: ?*av.AVCodecContext = codec;
        av.avcodec_free_context(&open_failed);
        reason.* = "the encoder frame pool reference was not allocated";
        return null;
    };
    if (av.avcodec_open2(codec, encoder, null) < 0) {
        var open_failed: ?*av.AVCodecContext = codec;
        av.avcodec_free_context(&open_failed);
        reason.* = "the h264_vaapi encoder did not open";
        return null;
    }
    return codec;
}
