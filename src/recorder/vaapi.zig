//! VAAPI H.264 encoding: enumerate DRM render nodes and open the first
//! one that can encode NV12 at the recording size; see
//! docs/plans/recording-vaapi-encoding.md and, for the GPU-resident
//! capture path, docs/plans/recording-gpu-resident-capture.md. The full
//! encoder open is the capability probe — a node without a usable driver,
//! profile or surface format simply fails and the next node is tried — so
//! nothing here needs VA-API constants for the probe, and no particular
//! node number is assumed. The GPU-resident transport constrains the open
//! to the compositor's named node: its buffers only import there, so that
//! node must also convert and, if it can, encode.
const std = @import("std");
const libc = @import("c");
const av = @import("c_av");
const gbm_c = @import("c_gbm");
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
    /// The VA display FFmpeg's device context owns; valid until `deinit`
    /// unrefs the device. The GPU-resident capture path converts and
    /// imports on it directly.
    display: av.VADisplay,
    frames: *av.AVBufferRef,
    /// The VPP processor that turns imported capture buffers into the
    /// pool's NV12 surfaces on the same display.
    processor: ?Processor,
    /// The h264_vaapi encoder, when the node can encode; a conversion-only
    /// device (import and VPP work, the encode entrypoint does not) leaves
    /// this null and the caller falls to NVENC or software while keeping
    /// the pool for conversion and download.
    codec: ?*av.AVCodecContext,

    pub const Processor = struct {
        config: av.VAConfigID,
        context: av.VAContextID,
        rotation_flags: u32,
        mirror_flags: u32,
    };

    pub fn nodeName(self: *const Hardware) []const u8 {
        return std.mem.sliceTo(&self.node, 0);
    }

    pub fn deinit(self: *Hardware) void {
        // The processor's buffers are gone with its surfaces; the context
        // and config outlive frames but must close before the display.
        if (self.processor) |processor| {
            _ = av.vaDestroyContext(self.display, processor.context);
            _ = av.vaDestroyConfig(self.display, processor.config);
        }
        if (self.codec) |codec| {
            var opened: ?*av.AVCodecContext = codec;
            av.avcodec_free_context(&opened);
        }
        var frames: ?*av.AVBufferRef = self.frames;
        av.av_buffer_unref(&frames);
        var device: ?*av.AVBufferRef = self.device;
        av.av_buffer_unref(&device);
    }

    pub fn convert(self: *const Hardware, source: av.VASurfaceID, conversion: Conversion) !*av.AVFrame {
        const processor = self.processor orelse return error.VideoProcessorUnavailable;
        if ((conversion.rotation != av.VA_ROTATION_NONE and
            processor.rotation_flags & (@as(u32, 1) << @intCast(conversion.rotation)) == 0) or
            (conversion.mirror != av.VA_MIRROR_NONE and processor.mirror_flags & conversion.mirror == 0))
            return error.UnsupportedVideoTransform;

        var allocated: ?*av.AVFrame = av.av_frame_alloc() orelse return error.OutOfMemory;
        errdefer av.av_frame_free(&allocated);
        const frame = allocated.?;
        if (av.av_hwframe_get_buffer(self.frames, frame, 0) < 0) return error.VideoSurfaceUnavailable;
        const destination = hw.surfaceOf(frame);
        var parameters: av.VAProcPipelineParameterBuffer = std.mem.zeroes(av.VAProcPipelineParameterBuffer);
        parameters.surface = source;
        parameters.surface_region = &conversion.region;
        parameters.surface_color_standard = av.VAProcColorStandardSRGB;
        parameters.output_color_standard = av.VAProcColorStandardBT709;
        parameters.input_color_properties.color_range = av.VA_SOURCE_RANGE_FULL;
        parameters.output_color_properties.color_range = av.VA_SOURCE_RANGE_REDUCED;
        parameters.rotation_state = conversion.rotation;
        parameters.mirror_state = conversion.mirror;

        var pipeline: av.VABufferID = undefined;
        if (av.vaCreateBuffer(self.display, processor.context, av.VAProcPipelineParameterBufferType, @sizeOf(@TypeOf(parameters)), 1, &parameters, &pipeline) != av.VA_STATUS_SUCCESS)
            return error.CannotCreateVideoPipeline;
        defer _ = av.vaDestroyBuffer(self.display, pipeline);
        if (av.vaBeginPicture(self.display, processor.context, destination) != av.VA_STATUS_SUCCESS)
            return error.CannotBeginVideoConversion;
        const rendered = av.vaRenderPicture(self.display, processor.context, &pipeline, 1);
        const submitted = av.vaEndPicture(self.display, processor.context);
        if (rendered != av.VA_STATUS_SUCCESS or submitted != av.VA_STATUS_SUCCESS)
            return error.CannotSubmitVideoConversion;
        // The driver waits for the compositor's writes through the imported
        // DMA-BUF. VPP completion retires the source read before pool reuse.
        if (av.vaSyncSurface(self.display, destination) != av.VA_STATUS_SUCCESS) return error.CannotSyncVideoConversion;
        return frame;
    }
};

pub const CaptureDevice = struct { node: [:0]const u8, fourcc: u32 };

/// SHM uses the first usable VAAPI encoder. DMA-BUF capture uses VPP on its
/// named node and can keep converting there even without h264_vaapi.
pub fn open(width: i32, height: i32, reason: *[]const u8, capture: ?CaptureDevice) ?Hardware {
    const encoder = av.avcodec_find_encoder_by_name("h264_vaapi");
    if (capture) |target| {
        if (!supportsFormat(target.fourcc)) {
            reason.* = "unsupported PRIME-2 capture format";
            return null;
        }
        return openOnNode(encoder, target.node, width, height, reason, surfaceRuntime(target.fourcc));
    }
    if (encoder == null) {
        reason.* = "FFmpeg has no h264_vaapi encoder";
        return null;
    }
    var path: [node_path_max]u8 = undefined;
    var probed: usize = 0;
    for (first_render_minor..first_render_minor + render_minor_count) |number| {
        const written = std.fmt.bufPrint(&path, "{s}{d}", .{ node_base, number }) catch break;
        path[written.len] = 0;
        const node_path = path[0..written.len :0];
        var stats: libc.struct_stat = undefined;
        if (libc.stat(node_path.ptr, &stats) != 0) continue;
        probed += 1;
        if (openOnNode(encoder, node_path, width, height, reason, null)) |hardware| return hardware;
        // A later render node may fail at a different step or succeed.
        std.log.info("VAAPI: {s} on {s}", .{ reason.*, node_path });
    }
    if (probed == 0) reason.* = "no DRM render nodes under /dev/dri";
    return null;
}

/// The device open reuses the video player's helper (hw.zig `Device`):
/// a VAAPI device on a render-node path, through FFmpeg only. The video
/// processor (VAEntrypointVideoProc) converts imported capture buffers on
/// the same display; `codec` is null when the node imports and converts
/// but cannot encode h264_vaapi.
fn openOnNode(encoder: ?*const av.AVCodec, node: [:0]const u8, width: i32, height: i32, reason: *[]const u8, input_format: ?u32) ?Hardware {
    var device = hw.Device.open(node) orelse {
        reason.* = "the VAAPI device did not open";
        return null;
    };
    const display = device.display;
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
        const processor = if (input_format) |format| openProcessor(display, width, height, format) orelse {
            reason.* = "the video processor did not open";
            var unref: ?*av.AVBufferRef = frames;
            av.av_buffer_unref(&unref);
            device.deinit();
            return null;
        } else null;
        const codec: ?*av.AVCodecContext = if (encoder) |found|
            openEncoder(found, frames, width, height, reason)
        else blk: {
            reason.* = "the node imports and converts but FFmpeg has no h264_vaapi";
            break :blk null;
        };
        if (codec == null and processor == null) {
            var unref: ?*av.AVBufferRef = frames;
            av.av_buffer_unref(&unref);
            device.deinit();
            return null;
        }
        var hardware = Hardware{
            .node = undefined,
            .device = device.ref,
            .display = display,
            .frames = frames,
            .processor = processor,
            .codec = codec,
        };
        @memcpy(hardware.node[0..node.len], node);
        hardware.node[node.len] = 0;
        return hardware;
    }
    reason.* = "the NV12 frame pool did not initialise";
    var unref: ?*av.AVBufferRef = frames;
    av.av_buffer_unref(&unref);
    device.deinit();
    return null;
}

/// The VAEntrypointVideoProc context that converts the negotiated capture
/// formats to the pool's NV12 surfaces, on the display FFmpeg owns.
fn openProcessor(display: av.VADisplay, width: i32, height: i32, input_format: u32) ?Hardware.Processor {
    var config: av.VAConfigID = av.VA_INVALID_ID;
    var attributes = [_]av.VAConfigAttrib{.{
        .type = av.VAConfigAttribRTFormat,
        .value = @as(u32, av.VA_RT_FORMAT_YUV420) | input_format,
    }};
    if (av.vaCreateConfig(display, av.VAProfileNone, av.VAEntrypointVideoProc, &attributes[0], 1, &config) != av.VA_STATUS_SUCCESS) return null;
    var context: av.VAContextID = av.VA_INVALID_ID;
    if (av.vaCreateContext(display, config, width, height, av.VA_PROGRESSIVE, null, 0, &context) != av.VA_STATUS_SUCCESS) {
        _ = av.vaDestroyConfig(display, config);
        return null;
    }
    var caps: av.VAProcPipelineCaps = std.mem.zeroes(av.VAProcPipelineCaps);
    if (av.vaQueryVideoProcPipelineCaps(display, context, null, 0, &caps) != av.VA_STATUS_SUCCESS) {
        _ = av.vaDestroyContext(display, context);
        _ = av.vaDestroyConfig(display, config);
        return null;
    }
    return .{ .config = config, .context = context, .rotation_flags = caps.rotation_flags, .mirror_flags = caps.mirror_flags };
}

/// Imports one capture-pool buffer as a VA surface through the
/// modifier-aware DRM PRIME 2 descriptor: zero CPU copies. The surface is
/// destroyed with `vaDestroySurfaces` before the pool closes, ahead of the
/// display teardown in `Hardware.deinit`.
pub fn importBuffer(display: av.VADisplay, bo: *gbm_c.struct_gbm_bo, width: i32, height: i32) ?u32 {
    if (width <= 0 or height <= 0 or gbm_c.gbm_bo_get_plane_count(bo) != 1) return null;
    const fourcc = gbm_c.gbm_bo_get_format(bo);
    const va_fourcc = surfaceFourcc(fourcc) orelse return null;
    const fd = gbm_c.gbm_bo_get_fd_for_plane(bo, 0);
    if (fd < 0) return null;
    defer _ = libc.close(fd);
    var descriptor: av.VADRMPRIMESurfaceDescriptor = std.mem.zeroes(av.VADRMPRIMESurfaceDescriptor);
    const object_size = libc.lseek(fd, 0, libc.SEEK_END);
    if (object_size <= 0) return null;
    descriptor.fourcc = va_fourcc;
    descriptor.width = @intCast(width);
    descriptor.height = @intCast(height);
    descriptor.num_objects = 1;
    descriptor.objects[0].fd = fd;
    descriptor.objects[0].size = std.math.cast(u32, object_size) orelse return null;
    descriptor.objects[0].drm_format_modifier = gbm_c.gbm_bo_get_modifier(bo);
    descriptor.num_layers = 1;
    descriptor.layers[0].drm_format = fourcc;
    descriptor.layers[0].num_planes = 1;
    descriptor.layers[0].object_index[0] = 0;
    descriptor.layers[0].offset[0] = @intCast(gbm_c.gbm_bo_get_offset(bo, 0));
    descriptor.layers[0].pitch[0] = @intCast(gbm_c.gbm_bo_get_stride(bo));
    var attribs = [_]av.VASurfaceAttrib{
        .{
            .type = av.VASurfaceAttribMemoryType,
            .flags = av.VA_SURFACE_ATTRIB_SETTABLE,
            .value = .{ .type = av.VAGenericValueTypeInteger, .value = .{ .i = av.VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2 } },
        },
        .{
            .type = av.VASurfaceAttribExternalBufferDescriptor,
            .flags = av.VA_SURFACE_ATTRIB_SETTABLE,
            .value = .{ .type = av.VAGenericValueTypePointer, .value = .{ .p = &descriptor } },
        },
    };
    var surface: u32 = @intCast(av.VA_INVALID_ID);
    if (av.vaCreateSurfaces(display, surfaceRuntime(fourcc), @intCast(width), @intCast(height), &surface, 1, &attribs[0], 2) != av.VA_STATUS_SUCCESS) return null;
    return surface;
}

pub fn supportsFormat(fourcc: u32) bool {
    return surfaceFourcc(fourcc) != null;
}

/// The VA fourcc for a DRM format the capture pool can negotiate.
fn surfaceFourcc(fourcc: u32) ?u32 {
    return switch (fourcc) {
        gbm_c.DRM_FORMAT_XRGB8888 => av.VA_FOURCC_BGRX,
        gbm_c.DRM_FORMAT_ARGB8888 => av.VA_FOURCC_BGRA,
        gbm_c.DRM_FORMAT_XBGR8888 => av.VA_FOURCC_RGBX,
        gbm_c.DRM_FORMAT_ABGR8888 => av.VA_FOURCC_RGBA,
        gbm_c.DRM_FORMAT_XRGB2101010 => av.VA_FOURCC_X2R10G10B10,
        gbm_c.DRM_FORMAT_ARGB2101010 => av.VA_FOURCC_A2R10G10B10,
        gbm_c.DRM_FORMAT_XBGR2101010 => av.VA_FOURCC_X2B10G10R10,
        gbm_c.DRM_FORMAT_ABGR2101010 => av.VA_FOURCC_A2B10G10R10,
        else => null,
    };
}

fn surfaceRuntime(fourcc: u32) u32 {
    return switch (fourcc) {
        gbm_c.DRM_FORMAT_XRGB2101010, gbm_c.DRM_FORMAT_ARGB2101010, gbm_c.DRM_FORMAT_XBGR2101010, gbm_c.DRM_FORMAT_ABGR2101010 => av.VA_RT_FORMAT_RGB32_10,
        else => av.VA_RT_FORMAT_RGB32,
    };
}

/// The GPU-side conversion of one captured buffer: which source rectangle
/// of the oriented capture corresponds to the recording's frame, the
/// upright output size, and the VPP rotation and mirror for the output
/// transform.
pub const Conversion = struct {
    region: av.VARectangle,
    width: i32,
    height: i32,
    rotation: u32,
    mirror: u32,
};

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
