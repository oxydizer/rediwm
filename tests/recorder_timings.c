// Noninstalled fixture loaded into the recorder alone. Times the per-frame
// FFmpeg stages so the recording cost decomposes into named parts; see
// docs/plans/recording-gpu-resident-capture.md. Each wrapped call prints
// "recorder-timing <stage> <micros>" on stderr, which the managed setup and
// the test harness both capture in the recorder's log.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <time.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libswscale/swscale.h>
#include <va/va.h>
#include <wayland-client.h>

static int64_t micros(clockid_t clock) {
    struct timespec now;
    clock_gettime(clock, &now);
    return (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

static _Thread_local int64_t log_cpu;
static _Thread_local int detailed = -1;

static void emit_stage(const char *stage, int64_t elapsed) {
    if (detailed < 0) detailed = getenv("REDIWM_TIMING_DETAIL") != NULL;
    const int64_t start = detailed ? micros(CLOCK_THREAD_CPUTIME_ID) : 0;
    dprintf(2, "recorder-timing %s %" PRId64 "\n", stage, elapsed);
    if (detailed) log_cpu += micros(CLOCK_THREAD_CPUTIME_ID) - start;
}

// The timing line is one dprintf: no buffers to flush before the SIGTERM exit.
#define TIMED(stage, invocation)                                        \
    do {                                                                \
        int64_t start = micros(CLOCK_MONOTONIC);                        \
        int result = (invocation);                                      \
        emit_stage(stage, micros(CLOCK_MONOTONIC) - start);              \
        return result;                                                  \
    } while (0)

// The SHM pixels become encoder input: the RGB-to-NV12 (or YUV420P) pass.
int sws_scale(struct SwsContext *context, const uint8_t *const source[], const int source_stride[],
        int slice_y, int slice_height, uint8_t *const destination[], const int destination_stride[]) {
    static int (*real)(struct SwsContext *, const uint8_t *const [], const int [], int, int,
            uint8_t *const [], const int []);
    if (!real) real = dlsym(RTLD_NEXT, "sws_scale");
    TIMED("conversion", real(context, source, source_stride, slice_y, slice_height, destination, destination_stride));
}

// Taking a surface from the hardware pool, then putting the converted
// pixels on it; both only run on the VAAPI backend.
int av_hwframe_get_buffer(AVBufferRef *frames, AVFrame *frame, int flags) {
    static int (*real)(AVBufferRef *, AVFrame *, int);
    if (!real) real = dlsym(RTLD_NEXT, "av_hwframe_get_buffer");
    TIMED("surface", real(frames, frame, flags));
}

int av_hwframe_transfer_data(AVFrame *destination, const AVFrame *source, int flags) {
    static int (*real)(AVFrame *, const AVFrame *, int);
    if (!real) real = dlsym(RTLD_NEXT, "av_hwframe_transfer_data");
    TIMED(source->hw_frames_ctx ? "download" : "upload", real(destination, source, flags));
}

static _Thread_local int64_t dispatch_cpu_start;
static _Thread_local int frame_submitted;

int wl_display_dispatch_pending(struct wl_display *display) {
    static int (*real)(struct wl_display *);
    if (!real) real = dlsym(RTLD_NEXT, "wl_display_dispatch_pending");
    dispatch_cpu_start = micros(CLOCK_THREAD_CPUTIME_ID);
    log_cpu = 0;
    return real(display);
}

int wl_display_prepare_read(struct wl_display *display) {
    static int (*real)(struct wl_display *);
    if (!real) real = dlsym(RTLD_NEXT, "wl_display_prepare_read");
    if (dispatch_cpu_start && frame_submitted) {
        const int64_t cpu = micros(CLOCK_THREAD_CPUTIME_ID) - dispatch_cpu_start;
        const int64_t instrumentation = log_cpu;
        emit_stage("cpu", cpu);
        if (detailed > 0) {
            emit_stage("timing-log-cpu", instrumentation);
            emit_stage("cpu-net", cpu >= instrumentation ? cpu - instrumentation : 0);
        }
        frame_submitted = 0;
    }
    return real(display);
}

// Handing a frame to the encoder and taking the packet back: the CPU-side
// encode orchestration (the GPU work itself is asynchronous on hardware
// backends).
int avcodec_send_frame(AVCodecContext *codec, const AVFrame *frame) {
    static int (*real)(AVCodecContext *, const AVFrame *);
    if (!real) real = dlsym(RTLD_NEXT, "avcodec_send_frame");
    const int64_t start = micros(CLOCK_MONOTONIC);
    const int result = real(codec, frame);
    if (frame && result == 0) frame_submitted = 1;
    emit_stage("encode-send", micros(CLOCK_MONOTONIC) - start);
    return result;
}

int avcodec_receive_packet(AVCodecContext *codec, AVPacket *packet) {
    static int (*real)(AVCodecContext *, AVPacket *);
    if (!real) real = dlsym(RTLD_NEXT, "avcodec_receive_packet");
    TIMED("encode-recv", real(codec, packet));
}

static _Thread_local VAContextID vpp_context;
static _Thread_local int64_t vpp_start;
static _Thread_local int64_t vpp_cpu_start, vpp_submit_wall, vpp_submit_cpu;
static _Thread_local int vpp_submitted;

VAStatus vaCreateBuffer(VADisplay display, VAContextID context, VABufferType type,
        unsigned int size, unsigned int count, void *data, VABufferID *buffer) {
    static VAStatus (*real)(VADisplay, VAContextID, VABufferType, unsigned int, unsigned int, void *, VABufferID *);
    if (!real) real = dlsym(RTLD_NEXT, "vaCreateBuffer");
    if (type == VAProcPipelineParameterBufferType) {
        vpp_context = context;
        vpp_cpu_start = detailed > 0 ? micros(CLOCK_THREAD_CPUTIME_ID) : 0;
        vpp_start = micros(CLOCK_MONOTONIC);
    }
    return real(display, context, type, size, count, data, buffer);
}

VAStatus vaEndPicture(VADisplay display, VAContextID context) {
    static VAStatus (*real)(VADisplay, VAContextID);
    if (!real) real = dlsym(RTLD_NEXT, "vaEndPicture");
    const VAStatus result = real(display, context);
    if (vpp_start && context == vpp_context && result == VA_STATUS_SUCCESS) {
        vpp_submitted = 1;
        if (detailed > 0) {
            vpp_submit_wall = micros(CLOCK_MONOTONIC) - vpp_start;
            vpp_submit_cpu = micros(CLOCK_THREAD_CPUTIME_ID) - vpp_cpu_start;
        }
    }
    return result;
}

VAStatus vaSyncSurface(VADisplay display, VASurfaceID surface) {
    static VAStatus (*real)(VADisplay, VASurfaceID);
    if (!real) real = dlsym(RTLD_NEXT, "vaSyncSurface");
    const int breakdown = vpp_submitted && detailed > 0;
    const int64_t cpu_start = breakdown ? micros(CLOCK_THREAD_CPUTIME_ID) : 0;
    const int64_t wall_start = breakdown ? micros(CLOCK_MONOTONIC) : 0;
    const VAStatus result = real(display, surface);
    if (vpp_submitted) {
        const int64_t end = micros(CLOCK_MONOTONIC);
        if (breakdown) {
            const int64_t sync_cpu = micros(CLOCK_THREAD_CPUTIME_ID) - cpu_start;
            emit_stage("vpp-submit-wall", vpp_submit_wall);
            emit_stage("vpp-submit-cpu", vpp_submit_cpu);
            emit_stage("vpp-sync-wall", end - wall_start);
            emit_stage("vpp-sync-cpu", sync_cpu);
        }
        emit_stage("vpp", end - vpp_start);
        vpp_submitted = 0;
        vpp_start = 0;
    }
    return result;
}

__attribute__((destructor)) static void report_peak_rss(void) {
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) == 0) dprintf(2, "recorder-maxrss-kib %ld\n", usage.ru_maxrss);
}
