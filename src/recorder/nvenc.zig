//! NVENC H.264 encoding for NVIDIA machines. The encoder open itself is
//! the capability probe — without a driver it fails cleanly and the next
//! backend is tried. FFmpeg's nvenc takes system-memory YUV frames and
//! uploads them through its own CUDA context, so unlike the VAAPI backend
//! there is no device or frame pool for the recorder to own.
const std = @import("std");
const av = @import("c_av");

/// P-frame QP with `rc` constqp, approximating the other backends' quality default.
const constant_qp = 23;

/// The opened h264_nvenc encoder at the recording size, or null when no
/// NVIDIA driver took it. The caller owns the returned context; `reason`
/// names the failure for the fallback log.
pub fn open(width: i32, height: i32, reason: *[]const u8) ?*av.AVCodecContext {
    const encoder = av.avcodec_find_encoder_by_name("h264_nvenc") orelse {
        reason.* = "FFmpeg has no h264_nvenc encoder";
        return null;
    };
    const codec: *av.AVCodecContext = av.avcodec_alloc_context3(encoder) orelse {
        reason.* = "the h264_nvenc encoder context was not allocated";
        return null;
    };
    var opened: ?*av.AVCodecContext = codec;
    codec.width = width;
    codec.height = height;
    codec.pix_fmt = av.AV_PIX_FMT_YUV420P;
    codec.time_base = .{ .num = 1, .den = std.time.ms_per_s };
    codec.framerate = .{ .num = 30, .den = 1 };
    codec.gop_size = 60;
    codec.max_b_frames = 0;
    // The same BT.709 limited-range tags as every other backend.
    codec.colorspace = av.AVCOL_SPC_BT709;
    codec.color_primaries = av.AVCOL_PRI_BT709;
    codec.color_trc = av.AVCOL_TRC_BT709;
    codec.color_range = av.AVCOL_RANGE_MPEG;
    codec.flags |= av.AV_CODEC_FLAG_GLOBAL_HEADER;
    _ = av.av_opt_set(codec.priv_data, "rc", "constqp", 0);
    _ = av.av_opt_set_int(codec.priv_data, "qp", constant_qp, 0);
    // Return each frame as it is encoded, like the other backends' drains.
    _ = av.av_opt_set_int(codec.priv_data, "delay", 0, 0);
    _ = av.av_opt_set(codec.priv_data, "forced-idr", "1", 0);
    if (av.avcodec_open2(codec, encoder, null) < 0) {
        av.avcodec_free_context(&opened);
        reason.* = "the h264_nvenc encoder did not open";
        return null;
    }
    return codec;
}
