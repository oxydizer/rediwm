//! Headless video thumbnail extraction for RediWM Files.
//! Decodes locally with FFmpeg and writes one PNG image to stdout.
const std = @import("std");
const c = @import("c_av");
const sys = @import("c");
const Media = @import("media.zig").Media;
const ns_base = @import("media.zig").ns_base;

const box: i32 = 128;

pub fn run(path: [:0]const u8) !void {
    c.av_log_set_level(c.AV_LOG_ERROR);

    var media = try Media.open(path);
    defer media.deinit();

    if (media.video.params.width <= 0 or
        media.video.params.height <= 0 or
        media.video.params.width > 16384 or
        media.video.params.height > 16384)
    {
        return error.InvalidVideoSize;
    }

    // A frame around ten percent into the video is less likely to be a
    // title card or a black opening than the first decoded frame.
    const target = if (media.duration > 0) @divTrunc(media.duration, 10) else 0;
    if (target > 0) media.seek(target, null) catch {};

    var decoder: ?*c.AVCodecContext = try media.video.open(null);
    defer c.avcodec_free_context(&decoder);

    var selected_raw: ?*c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    defer c.av_frame_free(&selected_raw);
    const selected = selected_raw.?;

    var packet_raw: ?*c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
    defer c.av_packet_free(&packet_raw);
    const packet = packet_raw.?;

    var found = false;
    while (true) {
        const result = c.av_read_frame(media.format, packet);
        if (result == c.AVERROR_EOF) break;
        if (result < 0) return error.DemuxFailed;
        defer c.av_packet_unref(packet);

        if (packet.stream_index != media.video.index) continue;
        const sent = c.avcodec_send_packet(decoder, packet);
        if (sent < 0) continue;
        found = try capture(decoder.?, selected, target, media);
        if (found) break;
    }

    // Flush delayed frames at EOF. Keep the last frame before the target as
    // a fallback if the duration metadata was longer than the actual stream.
    if (!found) {
        _ = c.avcodec_send_packet(decoder, null);
        _ = try capture(decoder.?, selected, target, media);
    }
    if (selected.width <= 0 or selected.height <= 0) return error.NoVideoFrame;

    try encodePng(selected);
}

/// Drain all currently available pictures, retaining the latest picture at
/// or before the requested position. Stop as soon as the target is reached.
fn capture(
    decoder: *c.AVCodecContext,
    selected: *c.AVFrame,
    target: i64,
    media: Media,
) !bool {
    var raw: ?*c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    defer c.av_frame_free(&raw);
    const frame = raw.?;

    while (true) {
        const result = c.avcodec_receive_frame(decoder, frame);
        if (result == c.AVERROR(c.EAGAIN) or result == c.AVERROR_EOF) return false;
        if (result < 0) return error.DecodeFailed;

        const pts = if (frame.best_effort_timestamp == c.AV_NOPTS_VALUE)
            target
        else
            c.av_rescale_q(frame.best_effort_timestamp, media.video.base, ns_base) -| media.origin;

        c.av_frame_unref(selected);
        if (c.av_frame_ref(selected, frame) < 0) return error.FrameCopyFailed;
        if (pts >= target) return true;
    }
}

fn dimensions(width: i32, height: i32) struct { w: i32, h: i32 } {
    if (width >= height) {
        const w = @min(width, box);
        return .{ .w = w, .h = @max(1, @divTrunc(height * w, width)) };
    }
    const h = @min(height, box);
    return .{ .w = @max(1, @divTrunc(width * h, height)), .h = h };
}

fn encodePng(source: *c.AVFrame) !void {
    const size = dimensions(source.width, source.height);
    const codec = c.avcodec_find_encoder(c.AV_CODEC_ID_PNG) orelse return error.PngEncoderUnavailable;

    var encoder: ?*c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse return error.OutOfMemory;
    defer c.avcodec_free_context(&encoder);
    encoder.?.width = size.w;
    encoder.?.height = size.h;
    encoder.?.pix_fmt = c.AV_PIX_FMT_RGBA;
    encoder.?.time_base = .{ .num = 1, .den = 1 };
    if (c.avcodec_open2(encoder, codec, null) < 0) return error.PngEncoderFailed;

    var output_raw: ?*c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    defer c.av_frame_free(&output_raw);
    const output = output_raw.?;
    output.format = c.AV_PIX_FMT_RGBA;
    output.width = size.w;
    output.height = size.h;
    output.pts = 0;
    if (c.av_frame_get_buffer(output, 32) < 0) return error.OutOfMemory;

    const sws = c.sws_getContext(
        source.width,
        source.height,
        source.format,
        size.w,
        size.h,
        c.AV_PIX_FMT_RGBA,
        c.SWS_BICUBIC,
        null,
        null,
        null,
    ) orelse return error.ConversionFailed;
    defer c.sws_freeContext(sws);

    if (c.sws_scale(sws, &source.data, &source.linesize, 0, source.height, &output.data, &output.linesize) != size.h) {
        return error.ConversionFailed;
    }

    if (c.avcodec_send_frame(encoder, output) < 0) return error.PngEncoderFailed;
    var packet_raw: ?*c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
    defer c.av_packet_free(&packet_raw);
    const packet = packet_raw.?;
    if (c.avcodec_receive_packet(encoder, packet) < 0) return error.PngEncoderFailed;

    var offset: usize = 0;
    const length: usize = @intCast(packet.size);
    while (offset < length) {
        const written = sys.write(1, packet.data + offset, length - offset);
        if (written <= 0) return error.OutputFailed;
        offset += @intCast(written);
    }
}
