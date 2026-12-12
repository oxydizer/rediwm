// Noninstalled fixture loaded into the recorder alone. Fail the chosen
// VAAPI step on every render node. "hardware" also disables NVENC.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/hwcontext.h>

static int should_fail(const char *name) {
    const char *wanted = getenv("REDIWM_TEST_FAILPOINT");
    return wanted && strcmp(wanted, name) == 0;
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
    if (codec && strcmp(codec->name, "h264_vaapi") == 0 && should_fail("avcodec_open2")) return -1;
    if (codec && strcmp(codec->name, "h264_nvenc") == 0 && should_fail("hardware")) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "avcodec_open2");
    return real(avctx, codec, options);
}

int avformat_write_header(AVFormatContext *s, AVDictionary **options) {
    static int (*real)(AVFormatContext *, AVDictionary **);
    if (should_fail("avformat_write_header")) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "avformat_write_header");
    return real(s, options);
}
