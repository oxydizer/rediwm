// Noninstalled fixture: make every VAAPI hardware-device open fail in the
// recorder, which must then record through its software encoder exactly as
// a machine without a usable VA-API driver would.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <libavutil/hwcontext.h>

int av_hwdevice_ctx_create(AVBufferRef **device_ctx, enum AVHWDeviceType type,
        const char *device, AVDictionary *opts, int flags) {
    static int (*create)(AVBufferRef **, enum AVHWDeviceType, const char *, AVDictionary *, int);
    if (type == AV_HWDEVICE_TYPE_VAAPI) return -1;
    if (!create) create = dlsym(RTLD_NEXT, "av_hwdevice_ctx_create");
    return create(device_ctx, type, device, opts, flags);
}
