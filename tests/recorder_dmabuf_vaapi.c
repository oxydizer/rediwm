// Noninstalled Batch C feasibility prototype (C1); see
// docs/plans/recording-gpu-resident-capture.md. Reproduces the whole C2
// AMD pipeline in one process, without the compositor or a Wayland client:
//
//   GBM buffer (what the C2 recorder would allocate for its capture pool,
//   on the device wlroots names in dmabuf_device)
//     -> DMA-BUF import into VAAPI (zero CPU copies)
//     -> VAEntrypointVideoProc RGB->NV12 (the GPU-side pixel conversion)
//     -> h264_vaapi encoding from the imported surface
//
// A linear-modifier buffer carries a verifiable colour; a native-modifier
// (tiled) buffer proves the modifier-aware import path drivers actually
// negotiate. Per-frame VPP submit and sync costs are reported with the
// same statistics the SHM baseline uses, so C2 acceptance thresholds can
// be written against measured numbers.
//
// usage: recorder_dmabuf_vaapi [NODE] [WIDTH] [HEIGHT] [FRAMES] [OUTPUT] [FORMAT]
//   FORMAT: xrgb8888 (default; the SDR negotiation) or x2rgb10 (the HDR
//   output's packed 10-bit format — the same bytes wl_shm xrgb2101010
//   carries, imported through VA_FOURCC_X2R10G10B10)
#define _GNU_SOURCE
#include <drm_fourcc.h>
#include <fcntl.h>
#include <gbm.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <va/va.h>
#include <va/va_drm.h>
#include <va/va_drmcommon.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_vaapi.h>
#include <libavutil/opt.h>

#define CHECK(call, name)                                                    \
    do {                                                                     \
        const VAStatus status_ = (call);                                      \
        if (status_ != VA_STATUS_SUCCESS) {                                  \
            fprintf(stderr, "dmabuf-vaapi: %s failed: %s\n", name, vaErrorStr(status_)); \
            exit(3);                                                          \
        }                                                                    \
    } while (0)

static int64_t micros(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

static int compare(const void *left, const void *right) {
    const int64_t a = *(const int64_t *)left, b = *(const int64_t *)right;
    return a < b ? -1 : a > b ? 1 : 0;
}

static void report(const char *stage, int64_t *samples, int count) {
    qsort(samples, count, sizeof *samples, compare);
    int64_t sum = 0;
    for (int i = 0; i < count; i++) sum += samples[i];
    const int p95 = (count * 95 + 99) / 100 >= count ? count - 1 : (count * 95 + 99) / 100;
    const int p99 = (count * 99 + 99) / 100 >= count ? count - 1 : (count * 99 + 99) / 100;
    printf("dmabuf-vaapi stage %s count %d mean %.1f median %" PRId64 " p95 %" PRId64 " p99 %" PRId64 " (us)\n",
           stage, count, (double)sum / count, samples[count / 2], samples[p95], samples[p99]);
}

/// One negotiated capture format end to end: the GBM/DRM fourcc the
/// recorder allocates, the VAAPI fourcc and runtime format it imports as,
/// and the word that fills the buffer with pure red for the colour check.
struct frame_format {
    const char *name;
    uint32_t gbm, drm, va_fourcc, va_rt;
    uint32_t red_word;
};

static const struct frame_format formats[] = {
    {"xrgb8888", GBM_FORMAT_XRGB8888, DRM_FORMAT_XRGB8888, VA_FOURCC_BGRX, VA_RT_FORMAT_RGB32, 0x00ff0000u},
    {"x2rgb10", GBM_FORMAT_XRGB2101010, DRM_FORMAT_XRGB2101010, VA_FOURCC_X2R10G10B10, VA_RT_FORMAT_RGB32_10, 0x3ff00000u},
};

/// Imports one GBM buffer as a VAAPI surface through the DRM PRIME 2
/// descriptor (modifier-aware, no CPU mapping). Timed: in C2 this happens
/// once per pool buffer, not per frame.
static VASurfaceID import_surface(VADisplay dpy, struct gbm_bo *bo, int width, int height,
        const struct frame_format *format, int64_t *elapsed) {
    int bo_fd = gbm_bo_get_fd(bo);
    if (bo_fd < 0) { fprintf(stderr, "dmabuf-vaapi: gbm_bo_get_fd failed\n"); exit(3); }
    VADRMPRIMESurfaceDescriptor descriptor;
    memset(&descriptor, 0, sizeof descriptor);
    descriptor.fourcc = format->va_fourcc;
    descriptor.width = width;
    descriptor.height = height;
    descriptor.num_objects = 1;
    descriptor.objects[0].fd = bo_fd;
    descriptor.objects[0].size = (uint32_t)gbm_bo_get_stride(bo) * height;
    descriptor.objects[0].drm_format_modifier = gbm_bo_get_modifier(bo);
    descriptor.num_layers = 1;
    descriptor.layers[0].drm_format = format->drm;
    descriptor.layers[0].num_planes = 1;
    descriptor.layers[0].object_index[0] = 0;
    descriptor.layers[0].offset[0] = (uint32_t)gbm_bo_get_offset(bo, 0);
    descriptor.layers[0].pitch[0] = (uint32_t)gbm_bo_get_stride(bo);
    VASurfaceAttrib attribs[2];
    memset(attribs, 0, sizeof attribs);
    attribs[0].type = VASurfaceAttribMemoryType;
    attribs[0].flags = VA_SURFACE_ATTRIB_SETTABLE;
    attribs[0].value.type = VAGenericValueTypeInteger;
    attribs[0].value.value.i = VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2;
    attribs[1].type = VASurfaceAttribExternalBufferDescriptor;
    attribs[1].flags = VA_SURFACE_ATTRIB_SETTABLE;
    attribs[1].value.type = VAGenericValueTypePointer;
    attribs[1].value.value.p = &descriptor;
    VASurfaceID surface = VA_INVALID_ID;
    const int64_t start = micros();
    const VAStatus status = vaCreateSurfaces(dpy, format->va_rt, width, height, &surface, 1, attribs, 2);
    *elapsed = micros() - start;
    close(bo_fd);
    if (status != VA_STATUS_SUCCESS) return VA_INVALID_ID;
    return surface;
}

int main(int argc, char **argv) {
    const char *node = argc > 1 ? argv[1] : "/dev/dri/renderD128";
    const int width = argc > 2 ? atoi(argv[2]) & ~1 : 1280;
    const int height = argc > 3 ? atoi(argv[3]) & ~1 : 720;
    const int frames = argc > 4 ? atoi(argv[4]) : 300;
    const char *output = argc > 5 ? argv[5] : "dmabuf-vaapi.h264";
    const struct frame_format *layout = &formats[0];
    if (argc > 6) {
        if (!strcmp(argv[6], "x2rgb10")) layout = &formats[1];
        else if (strcmp(argv[6], "xrgb8888")) { fprintf(stderr, "unknown format %s\n", argv[6]); return 2; }
    }
    if (width < 2 || height < 2 || frames < 10) return 2;

    const int fd = open(node, O_RDWR | O_CLOEXEC);
    if (fd < 0) { fprintf(stderr, "dmabuf-vaapi: cannot open %s\n", node); return 3; }
    struct gbm_device *gbm = gbm_create_device(fd);
    if (!gbm) { fprintf(stderr, "dmabuf-vaapi: gbm_create_device failed\n"); return 3; }

    // The verifiable buffer: linear modifier, CPU-mappable, filled red.
    struct gbm_bo *linear_bo = gbm_bo_create(gbm, width, height, layout->gbm, GBM_BO_USE_RENDERING | GBM_BO_USE_LINEAR);
    if (!linear_bo) { fprintf(stderr, "dmabuf-vaapi: linear gbm_bo_create failed\n"); return 3; }
    void *map_data = NULL;
    uint32_t mapped_stride = 0;
    const int stride = gbm_bo_get_stride(linear_bo);
    uint32_t *pixels = gbm_bo_map(linear_bo, 0, 0, width, height, GBM_BO_TRANSFER_WRITE, &mapped_stride, &map_data);
    if (!pixels) { fprintf(stderr, "dmabuf-vaapi: the linear buffer cannot be CPU-mapped\n"); return 3; }
    if ((int)mapped_stride != stride) { fprintf(stderr, "dmabuf-vaapi: mapped stride %u differs from %d\n", mapped_stride, stride); return 3; }
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++) pixels[y * (stride / 4) + x] = layout->red_word; // pure red
    gbm_bo_unmap(linear_bo, map_data);

    // The realistic buffer: whatever tiling the driver prefers for rendering.
    struct gbm_bo *native_bo = gbm_bo_create(gbm, width, height, layout->gbm, GBM_BO_USE_RENDERING);
    printf("dmabuf-vaapi %s %dx%d %s frames %d\n", node, width, height, layout->name, frames);
    printf("dmabuf-vaapi linear modifier %#" PRIx64 " stride %d\n",
           (uint64_t)gbm_bo_get_modifier(linear_bo), stride);
    if (native_bo)
        printf("dmabuf-vaapi native modifier %#" PRIx64 "\n", (uint64_t)gbm_bo_get_modifier(native_bo));
    else
        printf("dmabuf-vaapi native modifier unavailable (linear only)\n");

    VADisplay dpy = vaGetDisplayDRM(fd);
    if (!dpy) { fprintf(stderr, "dmabuf-vaapi: vaGetDisplayDRM failed\n"); return 3; }
    int major = 0, minor = 0;
    if (vaInitialize(dpy, &major, &minor) != VA_STATUS_SUCCESS) {
        fprintf(stderr, "dmabuf-vaapi: vaInitialize failed\n");
        return 3;
    }
    const char *vendor = vaQueryVendorString(dpy);
    printf("dmabuf-vaapi driver %s va %d.%d\n", vendor ? vendor : "unknown", major, minor);

    int64_t elapsed = 0;
    const VASurfaceID linear_surface = import_surface(dpy, linear_bo, width, height, layout, &elapsed);
    if (linear_surface == VA_INVALID_ID) { fprintf(stderr, "dmabuf-vaapi: the linear DMA-BUF import failed\n"); return 3; }
    printf("dmabuf-vaapi import linear %" PRId64 " (us, one-time)\n", elapsed);
    VASurfaceID native_surface = VA_INVALID_ID;
    if (native_bo) {
        native_surface = import_surface(dpy, native_bo, width, height, layout, &elapsed);
        if (native_surface == VA_INVALID_ID)
            printf("dmabuf-vaapi import native failed (linear remains the pool format)\n");
        else
            printf("dmabuf-vaapi import native %" PRId64 " (us, one-time)\n", elapsed);
    }

    // The GPU-side RGB->NV12 conversion every C2 frame needs.
    VAConfigID config = VA_INVALID_ID;
    VAConfigAttrib format_attribute = {.type = VAConfigAttribRTFormat, .value = VA_RT_FORMAT_YUV420 | layout->va_rt};
    CHECK(vaCreateConfig(dpy, VAProfileNone, VAEntrypointVideoProc, &format_attribute, 1, &config),
          "vaCreateConfig(VideoProc)");
    VAContextID context = VA_INVALID_ID;
    CHECK(vaCreateContext(dpy, config, width, height, VA_PROGRESSIVE, NULL, 0, &context),
          "vaCreateContext(VideoProc)");

    // The encode tail exactly as the recorder opens it (Batch B): the same
    // VADisplay, an NV12 surface pool, h264_vaapi with CQP 23.
    AVBufferRef *device_ref = av_hwdevice_ctx_alloc(AV_HWDEVICE_TYPE_VAAPI);
    if (!device_ref) { fprintf(stderr, "dmabuf-vaapi: av_hwdevice_ctx_alloc failed\n"); return 3; }
    AVVAAPIDeviceContext *device = ((AVHWDeviceContext *)device_ref->data)->hwctx;
    device->display = dpy;
    if (av_hwdevice_ctx_init(device_ref) < 0) {
        fprintf(stderr, "dmabuf-vaapi: FFmpeg did not accept the existing VADisplay\n");
        return 3;
    }
    AVBufferRef *frames_ref = av_hwframe_ctx_alloc(device_ref);
    if (!frames_ref) { fprintf(stderr, "dmabuf-vaapi: av_hwframe_ctx_alloc failed\n"); return 3; }
    AVHWFramesContext *pool = (AVHWFramesContext *)frames_ref->data;
    pool->format = AV_PIX_FMT_VAAPI;
    pool->sw_format = AV_PIX_FMT_NV12;
    pool->width = width;
    pool->height = height;
    pool->initial_pool_size = 8;
    if (av_hwframe_ctx_init(frames_ref) < 0) { fprintf(stderr, "dmabuf-vaapi: the NV12 pool did not initialise\n"); return 3; }

    const AVCodec *encoder = avcodec_find_encoder_by_name("h264_vaapi");
    if (!encoder) { fprintf(stderr, "dmabuf-vaapi: FFmpeg has no h264_vaapi encoder\n"); return 3; }
    AVCodecContext *codec = avcodec_alloc_context3(encoder);
    if (!codec) return 3;
    codec->width = width;
    codec->height = height;
    codec->pix_fmt = AV_PIX_FMT_VAAPI;
    codec->time_base = (AVRational){.num = 1, .den = 1000};
    codec->framerate = (AVRational){.num = 30, .den = 1};
    codec->gop_size = 60;
    codec->max_b_frames = 0;
    codec->colorspace = AVCOL_SPC_BT709;
    codec->color_primaries = AVCOL_PRI_BT709;
    codec->color_trc = AVCOL_TRC_BT709;
    codec->color_range = AVCOL_RANGE_MPEG;
    av_opt_set(codec->priv_data, "rc_mode", "CQP", 0);
    av_opt_set_int(codec->priv_data, "qp", 23, 0);
    codec->hw_frames_ctx = av_buffer_ref(frames_ref);
    if (avcodec_open2(codec, encoder, NULL) < 0) {
        fprintf(stderr, "dmabuf-vaapi: the h264_vaapi encoder did not open\n");
        return 3;
    }

    AVFormatContext *format = NULL;
    if (avformat_alloc_output_context2(&format, NULL, "h264", output) < 0 || !format) {
        fprintf(stderr, "dmabuf-vaapi: cannot create the output stream\n");
        return 3;
    }
    if (avio_open(&format->pb, output, AVIO_FLAG_WRITE) < 0) {
        fprintf(stderr, "dmabuf-vaapi: cannot open %s\n", output);
        return 3;
    }
    AVStream *stream = avformat_new_stream(format, NULL);
    if (!stream) return 3;
    stream->time_base = codec->time_base;
    if (avcodec_parameters_from_context(stream->codecpar, codec) < 0 ||
            avformat_write_header(format, NULL) < 0) {
        fprintf(stderr, "dmabuf-vaapi: cannot write the stream header\n");
        return 3;
    }

    int64_t *const submit = malloc(sizeof(int64_t) * frames);
    int64_t *const sync = malloc(sizeof(int64_t) * frames);
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    if (!submit || !sync || !packet || !frame) return 1;
    // The destination of the most recent verifiable frame, for the readback.
    VASurfaceID last_destination = VA_INVALID_ID;

    for (int index = 0; index < frames; index++) {
        if (av_hwframe_get_buffer(frames_ref, frame, 0) < 0) {
            fprintf(stderr, "dmabuf-vaapi: the NV12 pool gave no surface\n");
            return 3;
        }
        const VASurfaceID destination = (VASurfaceID)(uintptr_t)frame->data[3];
        // A native-modifier surface is proven with the same machinery; its
        // content is undefined (not CPU-mappable), so only the linear
        // surface's frames are colour-checked below.
        const VASurfaceID source = (index % 7 == 3 && native_surface != VA_INVALID_ID) ? native_surface : linear_surface;
        if (source == linear_surface) last_destination = destination;
        VAProcPipelineParameterBuffer parameters;
        memset(&parameters, 0, sizeof parameters);
        parameters.surface = source;
        parameters.surface_color_standard = VAProcColorStandardSRGB;
        parameters.output_color_standard = VAProcColorStandardBT709;
        VABufferID pipeline = VA_INVALID_ID;
        int64_t start = micros();
        CHECK(vaCreateBuffer(dpy, context, VAProcPipelineParameterBufferType,
                             sizeof parameters, 1, &parameters, &pipeline), "vaCreateBuffer(Pipeline)");
        CHECK(vaBeginPicture(dpy, context, destination), "vaBeginPicture");
        CHECK(vaRenderPicture(dpy, context, &pipeline, 1), "vaRenderPicture");
        CHECK(vaEndPicture(dpy, context), "vaEndPicture");
        submit[index] = micros() - start;
        vaDestroyBuffer(dpy, pipeline);
        // The sync is where the implicit DMA-BUF write wait and the GPU work
        // land in C2; the SHM baseline pays for both on the CPU instead.
        start = micros();
        CHECK(vaSyncSurface(dpy, destination), "vaSyncSurface");
        sync[index] = micros() - start;

        frame->pts = index * 33;
        frame->duration = 33;
        frame->colorspace = AVCOL_SPC_BT709;
        frame->color_primaries = AVCOL_PRI_BT709;
        frame->color_trc = AVCOL_TRC_BT709;
        frame->color_range = AVCOL_RANGE_MPEG;
        if (avcodec_send_frame(codec, frame) < 0) { fprintf(stderr, "dmabuf-vaapi: encode rejected a frame\n"); return 3; }
        av_frame_unref(frame);
        while (true) {
            const int result = avcodec_receive_packet(codec, packet);
            if (result == AVERROR(EAGAIN) || result == AVERROR_EOF) break;
            if (result < 0) { fprintf(stderr, "dmabuf-vaapi: encode failed\n"); return 3; }
            packet->stream_index = stream->index;
            av_packet_rescale_ts(packet, codec->time_base, stream->time_base);
            if (av_interleaved_write_frame(format, packet) < 0) { fprintf(stderr, "dmabuf-vaapi: write failed\n"); return 3; }
        }
    }
    avcodec_send_frame(codec, NULL);
    while (avcodec_receive_packet(codec, packet) >= 0) {
        packet->stream_index = stream->index;
        av_packet_rescale_ts(packet, codec->time_base, stream->time_base);
        av_interleaved_write_frame(format, packet);
    }
    av_write_trailer(format);
    printf("dmabuf-vaapi encoded %s\n", output);

    // Verify the conversion on the linear source: pure red, limited-range
    // BT.709 NV12 must keep luma near 63 and push chroma far apart. The
    // last linear frame's destination surface still holds its content: the
    // pool has been quiet since the encode drained.
    VAImageFormat nv12 = {.fourcc = VA_FOURCC_NV12, .bits_per_pixel = 8};
    VAImage image;
    if (vaCreateImage(dpy, &nv12, width, height, &image) != VA_STATUS_SUCCESS) {
        fprintf(stderr, "dmabuf-vaapi: cannot allocate the NV12 readback image\n");
        return 3;
    }
    CHECK(vaGetImage(dpy, last_destination, 0, 0, width, height, image.image_id), "vaGetImage");
    uint8_t *data = NULL;
    CHECK(vaMapBuffer(dpy, image.buf, (void **)&data), "vaMapBuffer(VAImage)");
    const int cx = width / 2, cy = height / 2;
    const int y = data[image.offsets[0] + cy * image.pitches[0] + cx];
    const int u = data[image.offsets[1] + (cy / 2) * image.pitches[1] + cx];
    const int v = data[image.offsets[1] + (cy / 2) * image.pitches[1] + cx + 1];
    vaUnmapBuffer(dpy, image.buf);
    printf("dmabuf-vaapi centre Y %d U %d V %d (red reference: ~63/102/240)\n", y, u, v);
    vaDestroyImage(dpy, image.image_id);
    if (y < 45 || y > 85 || u < 80 || u > 125 || v < 215) {
        fprintf(stderr, "dmabuf-vaapi: the converted colour is not the source's red\n");
        return 4;
    }

    int64_t *total = malloc(sizeof(*total) * frames);
    if (!total) return 1;
    for (int index = 0; index < frames; index++) total[index] = submit[index] + sync[index];
    report("vpp-total", total, frames);
    free(total);
    report("vpp-submit", submit, frames);
    report("vpp-sync", sync, frames);
    printf("dmabuf-vaapi: linear import, native import %s, VPP and encode all passed\n",
           native_surface != VA_INVALID_ID ? "ok" : "unavailable");
    return 0;
}
