// Noninstalled fixture: deterministic recorder initialization failure
// points. Loaded into the recorder alone, it fails the first call of the
// symbol named in REDIWM_TEST_FAILPOINT and passes the rest through, so a
// test can drive any backend-selection or cleanup path on any machine.
// Real hardware is still required to qualify a backend's success path.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/hwcontext.h>

static int should_fail(const char *name) {
    const char *wanted = getenv("REDIWM_TEST_FAILPOINT");
    if (!wanted || strcmp(wanted, name) != 0) return 0;
    static char failed[64];
    if (failed[0]) return 0; // only the first call of the named symbol
    if (strlen(name) >= sizeof(failed)) return 0;
    strcpy(failed, name);
    return 1;
}

int av_hwdevice_ctx_create(AVBufferRef **device_ctx, enum AVHWDeviceType type,
        const char *device, AVDictionary *opts, int flags) {
    static int (*real)(AVBufferRef **, enum AVHWDeviceType, const char *, AVDictionary *, int);
    if (should_fail("av_hwdevice_ctx_create")) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "av_hwdevice_ctx_create");
    return real(device_ctx, type, device, opts, flags);
}

int av_hwframe_ctx_init(AVBufferRef *ref) {
    static int (*real)(AVBufferRef *);
    if (should_fail("av_hwframe_ctx_init")) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "av_hwframe_ctx_init");
    return real(ref);
}

int avcodec_open2(AVCodecContext *avctx, const AVCodec *codec, AVDictionary **options) {
    static int (*real)(AVCodecContext *, const AVCodec *, AVDictionary **);
    if (should_fail("avcodec_open2")) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "avcodec_open2");
    return real(avctx, codec, options);
}

int avformat_write_header(AVFormatContext *s, AVDictionary **options) {
    static int (*real)(AVFormatContext *, AVDictionary **);
    if (should_fail("avformat_write_header")) return -1;
    if (!real) real = dlsym(RTLD_NEXT, "avformat_write_header");
    return real(s, options);
}
