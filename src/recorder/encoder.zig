//! One video stream with variable frame durations and atomic publication.
//! Try VAAPI, NVENC, then software before encoding the first frame.
const std = @import("std");
const c = @import("c");
const av = @import("c_av");
const fs = @import("platform").fs;
const vaapi = @import("vaapi.zig");
const nvenc = @import("nvenc.zig");
const a = std.heap.c_allocator;
const frame_interval_ms = 33;
const time_base = av.AVRational{ .num = 1, .den = std.time.ms_per_s };
// FFmpeg 6 declares its AVIO write buffer as mutable.
const WriteBuffer = if (av.LIBAVFORMAT_VERSION_MAJOR < 61) [*c]u8 else [*c]const u8;

const Encoder = @This();

path: [:0]const u8,
temporary: [:0]u8,
/// Whether the destination is a default capture base (publish through the
/// shared no-replace suffix retry and report the actual path) or an
/// explicitly named file (one no-replace publish; a collision fails).
auto_destination: bool,
fd: c_int,
format: *av.AVFormatContext,
io: *av.AVIOContext,
codec: *av.AVCodecContext,
stream: *av.AVStream,
frame: *av.AVFrame,
packet: *av.AVPacket,
scaler: ?*av.SwsContext = null,
/// The VAAPI backend when one opened; `codec` belongs to it then (unless
/// the node only imports and converts, in which case the pool still serves
/// the conversion and `codec` is NVENC or software taking downloaded
/// frames). SHM capture without VAAPI leaves this null.
hardware: ?vaapi.Hardware = null,
/// The GPU-resident pipeline's converted frame, held until the next frame
/// fixes its duration — the same pipelining `add` does with `frame`.
held: ?*av.AVFrame = null,
start_ms: ?i64 = null,
pending_ms: i64 = 0,

pub fn dimensions(width: i32, height: i32) struct { width: i32, height: i32 } {
    return .{ .width = @max(2, width & ~@as(i32, 1)), .height = @max(2, height & ~@as(i32, 1)) };
}

/// The caller retains prepared hardware until this succeeds.
pub fn init(self: *Encoder, path: [:0]const u8, width: i32, height: i32, auto_destination: bool, prepared: ?*?vaapi.Hardware) !void {
    av.av_log_set_level(av.AV_LOG_WARNING);
    const temporary = try std.fmt.allocPrintSentinel(a, "{s}.part-XXXXXX", .{path}, 0);
    errdefer a.free(temporary);
    const fd = c.mkstemp(temporary.ptr);
    if (fd < 0) return error.CannotCreateRecording;
    errdefer {
        _ = c.close(fd);
        _ = c.unlink(temporary.ptr);
    }

    var context: ?*av.AVFormatContext = null;
    if (av.avformat_alloc_output_context2(&context, null, "mp4", path.ptr) < 0) return error.CannotCreateMp4;
    const format = context orelse return error.OutOfMemory;
    errdefer av.avformat_free_context(format);

    const size = dimensions(width, height);
    const supplied = if (prepared) |candidate| candidate.* else null;
    var why_not_hardware: []const u8 = "the capture node has no usable h264_vaapi encoder";
    var hardware: ?vaapi.Hardware = if (supplied) |opened| opened else vaapi.open(size.width, size.height, &why_not_hardware, null);
    errdefer if (supplied == null) {
        if (hardware) |*opened| opened.deinit();
    };
    const codec: *av.AVCodecContext = blk: {
        if (hardware) |*opened| {
            if (opened.codec) |vaapi_codec| {
                std.log.info("recording with VAAPI H.264 on {s}", .{opened.nodeName()});
                break :blk vaapi_codec;
            }
            std.log.info("VAAPI on {s} imports and converts but does not encode ({s})", .{ opened.nodeName(), why_not_hardware });
        }
        var why_not_nvenc: []const u8 = "";
        if (nvenc.open(size.width, size.height, &why_not_nvenc)) |nvenc_codec| {
            // NVENC takes the converted frames straight from memory through
            // its own CUDA context; the plain frame path below serves it.
            std.log.info("recording with NVENC H.264 (VAAPI: {s})", .{why_not_hardware});
            break :blk nvenc_codec;
        }
        const encoder = av.avcodec_find_encoder_by_name("libx264") orelse av.avcodec_find_encoder(av.AV_CODEC_ID_MPEG4) orelse
            return error.VideoEncoderUnavailable;
        const software: *av.AVCodecContext = av.avcodec_alloc_context3(encoder) orelse return error.OutOfMemory;
        errdefer freeCodec(software);
        software.width = size.width;
        software.height = size.height;
        software.pix_fmt = av.AV_PIX_FMT_YUV420P;
        software.time_base = time_base;
        software.framerate = .{ .num = 30, .den = 1 };
        software.gop_size = 60;
        software.max_b_frames = 0;
        software.colorspace = av.AVCOL_SPC_BT709;
        software.color_primaries = av.AVCOL_PRI_BT709;
        software.color_trc = av.AVCOL_TRC_BT709;
        software.color_range = av.AVCOL_RANGE_MPEG;
        if (encoder.*.id == av.AV_CODEC_ID_H264) {
            _ = av.av_opt_set(software.priv_data, "preset", "ultrafast", 0);
            _ = av.av_opt_set(software.priv_data, "tune", "zerolatency", 0);
        } else {
            software.bit_rate = @max(1_000_000, @as(i64, size.width) * size.height * 4);
        }
        if (format.oformat.*.flags & av.AVFMT_GLOBALHEADER != 0) software.flags |= av.AV_CODEC_FLAG_GLOBAL_HEADER;
        if (av.avcodec_open2(software, encoder, null) < 0) return error.CannotOpenVideoEncoder;
        const name = if (encoder.*.id == av.AV_CODEC_ID_H264) "H.264" else "MPEG-4";
        std.log.info("recording with software {s} (VAAPI: {s}; NVENC: {s})", .{ name, why_not_hardware, why_not_nvenc });
        break :blk software;
    };
    errdefer if (hardware == null or hardware.?.codec == null) freeCodec(codec);
    const stream: *av.AVStream = av.avformat_new_stream(format, null) orelse return error.OutOfMemory;
    stream.time_base = time_base;
    if (av.avcodec_parameters_from_context(stream.codecpar, codec) < 0) return error.CannotConfigureVideoStream;

    const frame: *av.AVFrame = av.av_frame_alloc() orelse return error.OutOfMemory;
    errdefer freeFrame(frame);
    // The conversion target: NV12 to upload when hardware encodes, the
    // codec's own input format otherwise.
    frame.format = if (codec.pix_fmt == av.AV_PIX_FMT_VAAPI) av.AV_PIX_FMT_NV12 else codec.pix_fmt;
    frame.width = codec.width;
    frame.height = codec.height;
    frame.colorspace = codec.colorspace;
    frame.color_primaries = codec.color_primaries;
    frame.color_trc = codec.color_trc;
    frame.color_range = codec.color_range;
    if (av.av_frame_get_buffer(frame, 0) < 0) return error.OutOfMemory;
    const packet: *av.AVPacket = av.av_packet_alloc() orelse return error.OutOfMemory;
    errdefer freePacket(packet);

    self.* = .{ .path = path, .temporary = temporary, .auto_destination = auto_destination, .fd = fd, .format = format, .io = undefined, .codec = codec, .stream = stream, .frame = frame, .packet = packet, .hardware = hardware };
    const io_buffer_size = 64 * 1024;
    const io_buffer = av.av_malloc(io_buffer_size) orelse return error.OutOfMemory;
    self.io = av.avio_alloc_context(@ptrCast(io_buffer), io_buffer_size, 1, &self.fd, null, write, seek) orelse {
        av.av_free(io_buffer);
        return error.OutOfMemory;
    };
    errdefer freeIo(self.io);
    format.pb = self.io;
    format.flags |= av.AVFMT_FLAG_CUSTOM_IO;
    if (av.avformat_write_header(format, null) < 0) return error.CannotWriteMp4;
    if (prepared) |candidate| candidate.* = null;
}

pub fn deinit(self: *Encoder) void {
    if (self.scaler) |scaler| av.sws_freeContext(scaler);
    freePacket(self.packet);
    freeFrame(self.frame);
    if (self.held) |frame| freeFrame(frame);
    if (self.codec.pix_fmt != av.AV_PIX_FMT_VAAPI) freeCodec(self.codec);
    if (self.hardware) |*hardware| hardware.deinit();
    freeIo(self.io);
    av.avformat_free_context(self.format);
    _ = c.close(self.fd);
    _ = c.unlink(self.temporary.ptr);
    a.free(self.temporary);
}

pub fn add(self: *Encoder, pixels: [*]const u8, stride: i32, width: i32, height: i32, pixel_format: av.AVPixelFormat, now_ms: i64) !void {
    try self.advance(now_ms);
    const data = [4][*c]const u8{ pixels, null, null, null };
    const strides = [4]c_int{ stride, 0, 0, 0 };
    try self.scale(&data, &strides, width, height, pixel_format, 1);
}

pub fn addGpu(self: *Encoder, frame: *av.AVFrame, now_ms: i64) !void {
    if (self.codec.pix_fmt == av.AV_PIX_FMT_VAAPI) {
        const held = av.av_frame_clone(frame) orelse return error.OutOfMemory;
        errdefer freeFrame(held);
        try self.advance(now_ms);
        self.held = held;
        return;
    }
    var downloaded: ?*av.AVFrame = av.av_frame_alloc() orelse return error.OutOfMemory;
    defer av.av_frame_free(&downloaded);
    downloaded.?.format = av.AV_PIX_FMT_NV12;
    if (av.av_hwframe_transfer_data(downloaded.?, frame, 0) < 0) return error.CannotDownloadVideo;
    try self.advance(now_ms);
    try self.scale(@ptrCast(&downloaded.?.data), &downloaded.?.linesize, frame.width, frame.height, av.AV_PIX_FMT_NV12, 0);
}

fn advance(self: *Encoder, now_ms: i64) !void {
    if (self.start_ms) |start| {
        const next_ms = @max(self.pending_ms + 1, now_ms - start);
        try self.encode(next_ms - self.pending_ms);
        self.pending_ms = next_ms;
    } else self.start_ms = now_ms;
}

fn scale(self: *Encoder, data: [*c]const [*c]const u8, strides: [*c]const c_int, width: i32, height: i32, pixel_format: av.AVPixelFormat, source_full_range: c_int) !void {
    self.scaler = av.sws_getCachedContext(self.scaler, width, height, pixel_format, self.codec.width, self.codec.height, self.frame.format, av.SWS_BILINEAR, null, null, null);
    const scaler = self.scaler orelse return error.CannotConvertVideo;
    const coefficients = av.sws_getCoefficients(av.SWS_CS_ITU709);
    if (av.sws_setColorspaceDetails(scaler, coefficients, source_full_range, coefficients, 0, 0, 1 << 16, 1 << 16) < 0 or
        av.av_frame_make_writable(self.frame) < 0) return error.CannotConvertVideo;
    if (av.sws_scale(scaler, data, strides, 0, height, &self.frame.data, &self.frame.linesize) != self.codec.height)
        return error.CannotConvertVideo;
}

/// Finalizes the stream and publishes the recording onto its destination,
/// returning the path actually used. An `auto_destination` recording claims
/// the first free candidate of its base with the shared no-replace suffix
/// retry — a name taken by an existing capture, a concurrent one, or an
/// unrelated file that appeared mid-recording is never overwritten — so the
/// returned path may carry a collision suffix. An explicitly named
/// destination publishes once, no-replace: a collision fails the recording
/// instead of overwriting it. Either way the caller learns exactly where the
/// recording lives; the returned path is owned by this allocator.
pub fn finish(self: *Encoder, now_ms: i64) ![]const u8 {
    const start = self.start_ms orelse return error.NoFramesCaptured;
    const duration_ms = @max(frame_interval_ms, now_ms - start - self.pending_ms);
    try self.encode(duration_ms);
    if (av.avcodec_send_frame(self.codec, null) < 0) return error.CannotFinishVideo;
    try self.drain(duration_ms);
    if (av.av_write_trailer(self.format) < 0) return error.CannotFinishVideo;
    av.avio_flush(self.io);
    if (self.io.*.@"error" < 0 or c.fsync(self.fd) != 0) return error.CannotFinishVideo;
    if (self.auto_destination)
        return @import("../capture/destination.zig").publishStaged(a, self.temporary.ptr, self.path);
    try fs.renameNoReplace(self.temporary.ptr, self.path.ptr);
    return try a.dupe(u8, self.path);
}

fn encode(self: *Encoder, duration_ms: i64) !void {
    self.frame.pts = self.pending_ms;
    self.frame.duration = duration_ms;
    if (self.held) |frame| {
        frame.pts = self.pending_ms;
        frame.duration = duration_ms;
        frame.colorspace = self.frame.colorspace;
        frame.color_primaries = self.frame.color_primaries;
        frame.color_trc = self.frame.color_trc;
        frame.color_range = self.frame.color_range;
        if (av.avcodec_send_frame(self.codec, frame) < 0) return error.CannotEncodeVideo;
        freeFrame(frame);
        self.held = null;
    } else if (self.codec.pix_fmt == av.AV_PIX_FMT_VAAPI) {
        try self.uploadAndSend(self.hardware.?);
    } else if (av.avcodec_send_frame(self.codec, self.frame) < 0) return error.CannotEncodeVideo;
    try self.drain(duration_ms);
}

/// Puts one converted frame on a VAAPI surface and hands it to the
/// encoder; the surface returns to the pool when the encoder is done.
fn uploadAndSend(self: *Encoder, hardware: vaapi.Hardware) !void {
    var allocated: ?*av.AVFrame = av.av_frame_alloc() orelse return error.OutOfMemory;
    defer av.av_frame_free(&allocated);
    const surface = allocated.?;
    if (av.av_hwframe_get_buffer(hardware.frames, surface, 0) < 0) return error.CannotEncodeVideo;
    if (av.av_hwframe_transfer_data(surface, self.frame, 0) < 0) return error.CannotEncodeVideo;
    // The transfer moves the pixels; timing and colour travel on the
    // surface frame itself.
    surface.pts = self.frame.pts;
    surface.duration = self.frame.duration;
    surface.colorspace = self.frame.colorspace;
    surface.color_primaries = self.frame.color_primaries;
    surface.color_trc = self.frame.color_trc;
    surface.color_range = self.frame.color_range;
    if (av.avcodec_send_frame(self.codec, surface) < 0) return error.CannotEncodeVideo;
}

fn drain(self: *Encoder, duration_ms: i64) !void {
    while (true) {
        const result = av.avcodec_receive_packet(self.codec, self.packet);
        if (result == -@as(c_int, @backingInt(std.posix.E.AGAIN)) or result == av.AVERROR_EOF) return;
        if (result < 0) return error.CannotEncodeVideo;
        if (self.packet.duration <= 0) self.packet.duration = duration_ms;
        self.packet.stream_index = self.stream.index;
        av.av_packet_rescale_ts(self.packet, time_base, self.stream.time_base);
        if (av.av_interleaved_write_frame(self.format, self.packet) < 0) return error.CannotWriteMp4;
    }
}

fn write(opaque_fd: ?*anyopaque, bytes: WriteBuffer, len: c_int) callconv(.c) c_int {
    const fd: *const c_int = @ptrCast(@alignCast(opaque_fd.?));
    fs.writeAll(fd.*, bytes[0..@intCast(len)]) catch return -@as(c_int, @backingInt(std.posix.E.IO));
    return len;
}

fn seek(opaque_fd: ?*anyopaque, offset: i64, whence: c_int) callconv(.c) i64 {
    const fd: *const c_int = @ptrCast(@alignCast(opaque_fd.?));
    const mode = whence & ~@as(c_int, av.AVSEEK_FORCE);
    if (mode == av.AVSEEK_SIZE) {
        var stats: c.struct_stat = undefined;
        if (c.fstat(fd.*, &stats) == 0) return stats.st_size;
        return -@as(i64, @backingInt(std.posix.E.IO));
    }
    const position = c.lseek(fd.*, offset, mode);
    return if (position < 0) -@as(i64, @backingInt(std.posix.errno(position))) else position;
}

fn freeCodec(codec: *av.AVCodecContext) void {
    var pointer: ?*av.AVCodecContext = codec;
    av.avcodec_free_context(&pointer);
}

fn freeFrame(frame: *av.AVFrame) void {
    var pointer: ?*av.AVFrame = frame;
    av.av_frame_free(&pointer);
}

fn freePacket(packet: *av.AVPacket) void {
    var pointer: ?*av.AVPacket = packet;
    av.av_packet_free(&pointer);
}

fn freeIo(io: *av.AVIOContext) void {
    av.av_freep(@ptrCast(&io.buffer));
    var pointer: ?*av.AVIOContext = io;
    av.avio_context_free(&pointer);
}
