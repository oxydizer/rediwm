// Noninstalled measurement fixture: decomposes the recorder's per-frame SHM
// cost into its three parts and prints reproducible per-stage statistics; see
// docs/plans/recording-gpu-resident-capture.md. Standalone (no compositor,
// no Wayland): deterministic pixel content, fixed iteration count, warmup
// excluded. Stages, in pipeline order:
//
//   copy       the SHM frame transfer a capture performs today: one CPU
//              memcpy of the frame between mapped buffers (the compositor's
//              write into the recorder's wl_shm buffer, and any CPU read of
//              it, are the same class of cost)
//   conversion the RGB-to-NV12 swscale pass exactly as src/recorder/
//              encoder.zig configures it (SWS_BILINEAR, BT.709 limited)
//   upload     av_hwframe_transfer_data onto a VAAPI surface pool opened the
//              way src/recorder/vaapi.zig opens it (first render node whose
//              device and NV12 pool initialize)
//
// usage: recorder_frame_costs WIDTH HEIGHT FORMAT [ITERATIONS]
//   FORMAT: bgra (SDR xrgb8888), x2rgb10 (HDR packed 10-bit), rgb24
//   (NVIDIA GLES bgr888)
#define _GNU_SOURCE
#include <fcntl.h>
#include <inttypes.h>
#include <unistd.h>
#include <libavcodec/avcodec.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libswscale/swscale.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>

static const int first_render_minor = 128, render_minor_count = 64;

static int64_t nanos(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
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
    printf("stage %s count %d mean %.1f median %" PRId64 " p95 %" PRId64 " p99 %" PRId64 " max %" PRId64 " (us)\n",
           stage, count, (double)sum / count, samples[count / 2], samples[p95], samples[p99], samples[count - 1]);
}

// The recorder's mapped-buffer pair: one read-only source like the capture
// mapping, one writable destination like the encoder's input frame.
static uint8_t *mapped(int64_t length, int writable) {
    const int fd = memfd_create("frame-costs", 0);
    if (fd < 0 || ftruncate(fd, length) != 0) exit(1);
    const int protection = writable ? PROT_READ | PROT_WRITE : PROT_READ;
    uint8_t *mapping = mmap(NULL, length, protection, MAP_SHARED, fd, 0);
    if (mapping == MAP_FAILED) exit(1);
    close(fd);
    return mapping;
}

static void fill(uint8_t *pixels, int64_t length, int stride, int pixel_bytes) {
    for (int64_t offset = 0; offset < length; offset++) pixels[offset] = (uint8_t)(offset * 31 / pixel_bytes + offset / stride);
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: %s WIDTH HEIGHT FORMAT [ITERATIONS]\n", argv[0]);
        return 2;
    }
    const int width = atoi(argv[1]) & ~1, height = atoi(argv[2]) & ~1;
    enum AVPixelFormat source_format;
    int pixel_bytes;
    if (!strcmp(argv[3], "bgra")) { source_format = AV_PIX_FMT_BGRA; pixel_bytes = 4; }
    else if (!strcmp(argv[3], "x2rgb10")) { source_format = AV_PIX_FMT_X2RGB10LE; pixel_bytes = 4; }
    else if (!strcmp(argv[3], "rgb24")) { source_format = AV_PIX_FMT_RGB24; pixel_bytes = 3; }
    else { fprintf(stderr, "unknown format %s\n", argv[3]); return 2; }
    const int iterations = argc > 4 ? atoi(argv[4]) : 300;
    if (width < 2 || height < 2 || iterations < 20) return 2;

    const int stride = width * pixel_bytes;
    const int64_t length = (int64_t)stride * height;
    const int warmup = 10;
    int64_t *const samples[3] = {
        malloc(sizeof(int64_t) * iterations),
        malloc(sizeof(int64_t) * iterations),
        malloc(sizeof(int64_t) * iterations),
    };
    if (!samples[0] || !samples[1] || !samples[2]) return 1;

    uint8_t *const source = mapped(length, 1), *const destination = mapped(length, 1);
    fill(source, length, stride, pixel_bytes);
    // The capture mapping the recorder reads is read-only; make the cost
    // model's source match it after filling.
    if (mprotect(source, length, PROT_READ) != 0) return 1;

    // The VAAPI upload target, opened exactly as the recorder opens it.
    char node[32] = {0};
    AVBufferRef *device_ref = NULL, *frames_ref = NULL;
    for (int minor = first_render_minor; minor < first_render_minor + render_minor_count; minor++) {
        char candidate[32];
        snprintf(candidate, sizeof candidate, "/dev/dri/renderD%d", minor);
        struct stat stats;
        if (stat(candidate, &stats) != 0) continue;
        if (av_hwdevice_ctx_create(&device_ref, AV_HWDEVICE_TYPE_VAAPI, candidate, NULL, 0) < 0) continue;
        frames_ref = av_hwframe_ctx_alloc(device_ref);
        if (!frames_ref) { av_buffer_unref(&device_ref); continue; }
        AVHWFramesContext *const pool = (AVHWFramesContext *)frames_ref->data;
        pool->format = AV_PIX_FMT_VAAPI;
        pool->sw_format = AV_PIX_FMT_NV12;
        pool->width = width;
        pool->height = height;
        pool->initial_pool_size = 8;
        if (av_hwframe_ctx_init(frames_ref) < 0) {
            av_buffer_unref(&frames_ref);
            av_buffer_unref(&device_ref);
            continue;
        }
        snprintf(node, sizeof node, "%s", candidate);
        break;
    }
    printf("frame-costs %dx%d %s iterations %d vaapi %s\n",
           width, height, argv[3], iterations, node[0] ? node : "unavailable");

    AVFrame *nv12 = av_frame_alloc(), *surface = av_frame_alloc();
    if (!nv12 || !surface) return 1;
    nv12->format = AV_PIX_FMT_NV12;
    nv12->width = width;
    nv12->height = height;
    if (av_frame_get_buffer(nv12, 0) < 0) return 1;

    struct SwsContext *scaler = NULL;
    for (int frame_index = 0; frame_index < warmup + iterations; frame_index++) {
        const int sample = frame_index >= warmup ? frame_index - warmup : -1;

        int64_t start = nanos();
        memcpy(destination, source, length);
        if (sample >= 0) samples[0][sample] = (nanos() - start) / 1000;

        scaler = sws_getCachedContext(scaler, width, height, source_format, width, height, AV_PIX_FMT_NV12,
                                      SWS_BILINEAR, NULL, NULL, NULL);
        if (!scaler) return 1;
        const int *const coefficients = sws_getCoefficients(SWS_CS_ITU709);
        if (sws_setColorspaceDetails(scaler, coefficients, 1, coefficients, 0, 0, 1 << 16, 1 << 16) < 0) return 1;
        if (av_frame_make_writable(nv12) < 0) return 1;
        const uint8_t *const source_data[4] = {destination, NULL, NULL, NULL};
        const int source_strides[4] = {stride, 0, 0, 0};
        start = nanos();
        if (sws_scale(scaler, source_data, source_strides, 0, height, nv12->data, nv12->linesize) != height) return 1;
        if (sample >= 0) samples[1][sample] = (nanos() - start) / 1000;

        if (device_ref) {
            if (av_hwframe_get_buffer(frames_ref, surface, 0) < 0) return 1;
            start = nanos();
            if (av_hwframe_transfer_data(surface, nv12, 0) < 0) return 1;
            if (sample >= 0) samples[2][sample] = (nanos() - start) / 1000;
            av_frame_unref(surface);
        }
    }

    report("copy", samples[0], iterations);
    report("conversion", samples[1], iterations);
    if (device_ref) report("upload", samples[2], iterations);

    sws_freeContext(scaler);
    av_frame_free(&nv12);
    av_frame_free(&surface);
    av_buffer_unref(&frames_ref);
    av_buffer_unref(&device_ref);
    for (int stage = 0; stage < 3; stage++) free(samples[stage]);
    return 0;
}
