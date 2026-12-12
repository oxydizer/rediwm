// Noninstalled fixture loaded into the recorder alone. Fail the chosen
// VAAPI step on every render node, or an individual GPU capture stage.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <gbm.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/hwcontext.h>
#include <va/va.h>
#include <va/va_drmcommon.h>
#include <wayland-client.h>

static int should_fail(const char *name) {
    const char *wanted = getenv("REDIWM_TEST_FAILPOINT");
    return wanted && strcmp(wanted, name) == 0;
}

static _Thread_local struct timespec last_presentation;
static _Thread_local int freeze_clip_clock;

int clock_gettime(clockid_t clock, struct timespec *value) {
    static _Thread_local int (*real)(clockid_t, struct timespec *);
    if (clock == CLOCK_MONOTONIC && freeze_clip_clock) {
        *value = last_presentation;
        return 0;
    }
    if (!real) real = dlsym(RTLD_NEXT, "clock_gettime");
    return real(clock, value);
}

int av_hwdevice_ctx_create(AVBufferRef **device_ctx, enum AVHWDeviceType type,
        const char *device, AVDictionary *opts, int flags) {
    static int (*real)(AVBufferRef **, enum AVHWDeviceType, const char *, AVDictionary *, int);
    if (type == AV_HWDEVICE_TYPE_VAAPI &&
            (should_fail("hardware") || should_fail("av_hwdevice_ctx_create"))) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "av_hwdevice_ctx_create");
    return real(device_ctx, type, device, opts, flags);
}

int av_hwframe_ctx_init(AVBufferRef *ref) {
    static int (*real)(AVBufferRef *);
    const AVHWFramesContext *pool = (const AVHWFramesContext *)ref->data;
    if (pool->format == AV_PIX_FMT_VAAPI && should_fail("av_hwframe_ctx_init")) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "av_hwframe_ctx_init");
    return real(ref);
}

int avcodec_open2(AVCodecContext *avctx, const AVCodec *codec, AVDictionary **options) {
    static int (*real)(AVCodecContext *, const AVCodec *, AVDictionary **);
    const int force_software = should_fail("gpu_software") || should_fail("gpu_all_fallback");
    if (codec && strcmp(codec->name, "h264_vaapi") == 0 &&
            (force_software || should_fail("avcodec_open2"))) return -1;
    if (codec && strcmp(codec->name, "h264_nvenc") == 0 &&
            (force_software || should_fail("hardware"))) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "avcodec_open2");
    return real(avctx, codec, options);
}

int avformat_write_header(AVFormatContext *s, AVDictionary **options) {
    static int (*real)(AVFormatContext *, AVDictionary **);
    if (should_fail("avformat_write_header")) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "avformat_write_header");
    const int result = real(s, options);
    // Both SHM recordings hold the same first frame for the 33 ms
    // minimum. Freeze only after the first frame reaches the MP4 writer.
    if (result >= 0 && getenv("REDIWM_TEST_FIXED_CLIP_TIME") && last_presentation.tv_sec > 0)
        freeze_clip_clock = 1;
    return result;
}

enum { capture_limit = 4, max_planes = 4, reject_import = 3 };
static _Thread_local int exported[capture_limit * max_planes];
static _Thread_local unsigned exported_count, fd_count;
static VASurfaceID imported[capture_limit];
static unsigned import_attempts, import_count, import_peak;
static VADisplay import_display;

int gbm_bo_get_fd_for_plane(struct gbm_bo *bo, int plane) {
    static int (*real)(struct gbm_bo *, int);
    if (!real) real = dlsym(RTLD_NEXT, "gbm_bo_get_fd_for_plane");
    const int fd = real(bo, plane);
    if (fd >= 0 && getenv("REDIWM_TEST_GPU_AUDIT")) {
        if (fd_count == sizeof exported / sizeof *exported) abort();
        exported[fd_count++] = fd;
        exported_count++;
    }
    return fd;
}

int close(int fd) {
    static _Thread_local int (*real)(int);
    if (!real) real = dlsym(RTLD_NEXT, "close");
    for (unsigned index = 0; index < fd_count; index++) {
        if (exported[index] == fd) {
            exported[index] = exported[--fd_count];
            break;
        }
    }
    return real(fd);
}

VAStatus vaCreateSurfaces(VADisplay display, unsigned int format, unsigned int width, unsigned int height,
        VASurfaceID *surfaces, unsigned int count, VASurfaceAttrib *attributes, unsigned int attribute_count) {
    static VAStatus (*real)(VADisplay, unsigned int, unsigned int, unsigned int,
        VASurfaceID *, unsigned int, VASurfaceAttrib *, unsigned int);
    if (!real) real = dlsym(RTLD_NEXT, "vaCreateSurfaces");
    int prime = 0;
    for (unsigned index = 0; index < attribute_count; index++)
        prime |= attributes[index].type == VASurfaceAttribMemoryType &&
            attributes[index].value.value.i == VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2;
    if (prime && ++import_attempts == reject_import &&
            (should_fail("gpu_prime") || should_fail("gpu_all_fallback"))) return VA_STATUS_ERROR_OPERATION_FAILED;
    const VAStatus result = real(display, format, width, height, surfaces, count, attributes, attribute_count);
    if (prime && result == VA_STATUS_SUCCESS && getenv("REDIWM_TEST_GPU_AUDIT")) {
        if (import_count + count > capture_limit) abort();
        import_display = display;
        memcpy(imported + import_count, surfaces, count * sizeof *surfaces);
        import_count += count;
        if (import_count > import_peak) import_peak = import_count;
    }
    return result;
}

VAStatus vaDestroySurfaces(VADisplay display, VASurfaceID *surfaces, int count) {
    static VAStatus (*real)(VADisplay, VASurfaceID *, int);
    if (!real) real = dlsym(RTLD_NEXT, "vaDestroySurfaces");
    const VAStatus result = real(display, surfaces, count);
    if (result == VA_STATUS_SUCCESS && display == import_display) {
        for (int surface = 0; surface < count; surface++) {
            for (unsigned index = 0; index < import_count; index++) {
                if (imported[index] != surfaces[surface]) continue;
                imported[index] = imported[--import_count];
                break;
            }
        }
    }
    return result;
}

VAStatus vaCreateBuffer(VADisplay display, VAContextID context, VABufferType type,
        unsigned int size, unsigned int count, void *data, VABufferID *buffer) {
    static VAStatus (*real)(VADisplay, VAContextID, VABufferType, unsigned int, unsigned int, void *, VABufferID *);
    static unsigned conversions;
    if (!real) real = dlsym(RTLD_NEXT, "vaCreateBuffer");
    // Stall only the recorder's VPP path, while the compositor can keep blitting.
    if (type == VAProcPipelineParameterBufferType && should_fail("gpu_stall")) usleep(65000);
    if (type == VAProcPipelineParameterBufferType && should_fail("gpu_vpp") && ++conversions == 5)
        return VA_STATUS_ERROR_OPERATION_FAILED;
    return real(display, context, type, size, count, data, buffer);
}

static wl_dispatcher_func_t params_dispatch, frame_dispatch;

static int reject_wayland_import(const void *implementation, void *target, uint32_t opcode,
        const struct wl_message *message, union wl_argument *args) {
    static unsigned created;
    if (strcmp(message->name, "created") == 0 && ++created == reject_import) {
        // Simulate the protocol's recoverable response at the recorder.
        // The compositor did import this test buffer, so release it now.
        static const struct wl_message failed = {.name = "failed", .signature = ""};
        wl_buffer_destroy((struct wl_buffer *)args[0].o);
        return params_dispatch(implementation, target, 1, &failed, args);
    }
    return params_dispatch(implementation, target, opcode, message, args);
}

static int observe_presentation(const void *implementation, void *target, uint32_t opcode,
        const struct wl_message *message, union wl_argument *args) {
    if (freeze_clip_clock) return 0;
    if (strcmp(message->name, "presentation_time") == 0) {
        const uint64_t seconds = ((uint64_t)args[0].u << 32) | args[1].u;
        last_presentation = (struct timespec){.tv_sec = (time_t)seconds, .tv_nsec = args[2].u};
        if (should_fail("gpu_stall"))
            dprintf(2, "capture-presentation-ms %" PRIu64 "\n", seconds * 1000 + args[2].u / 1000000);
    }
    return frame_dispatch(implementation, target, opcode, message, args);
}

int wl_proxy_add_dispatcher(struct wl_proxy *proxy, wl_dispatcher_func_t dispatcher,
        const void *implementation, void *data) {
    static int (*real)(struct wl_proxy *, wl_dispatcher_func_t, const void *, void *);
    if (!real) real = dlsym(RTLD_NEXT, "wl_proxy_add_dispatcher");
    const char *class = wl_proxy_get_class(proxy);
    if (should_fail("gpu_wayland") && strcmp(class, "zwp_linux_buffer_params_v1") == 0) {
        params_dispatch = dispatcher;
        dispatcher = reject_wayland_import;
    } else if ((should_fail("gpu_stall") || getenv("REDIWM_TEST_FIXED_CLIP_TIME")) &&
            strcmp(class, "ext_image_copy_capture_frame_v1") == 0) {
        frame_dispatch = dispatcher;
        dispatcher = observe_presentation;
    }
    return real(proxy, dispatcher, implementation, data);
}

__attribute__((destructor)) static void report_gpu_audit(void) {
    if (getenv("REDIWM_TEST_GPU_AUDIT"))
        dprintf(2, "gpu-audit exported=%u open=%u imports=%u peak=%u live=%u\n",
            exported_count, fd_count, import_attempts, import_peak, import_count);
}
