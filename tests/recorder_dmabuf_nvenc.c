// SPDX-License-Identifier: Apache-2.0 OR MIT
// C2b hardware probe. Not linked into the recorder; never changes its fallback.
#define _POSIX_C_SOURCE 200809L
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <dlfcn.h>
#include <drm_fourcc.h>
#include <errno.h>
#include <fcntl.h>
#include <gbm.h>
#include <inttypes.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <xf86drm.h>

#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>

enum { WIDTH = 1280, HEIGHT = 720, SLOTS = 4, SKIP = 77 };
// The public CUDA EGL frame ABI. Keep the toolkit out of the probe's build.
typedef struct {
    union {
        void *arrays[3];
        void *pitches[3];
    } frame;
    unsigned width, height, depth, pitch, planes, channels;
    int type, color, format;
} CudaEglFrame;

enum { CUDA_ARRAY_FRAME = 0, CUDA_UNSIGNED_INT8 = 1, CUDA_READ_ONLY = 1 };

struct cuda {
    void *library;
    int (*init)(unsigned);
    int (*push)(void *);
    int (*pop)(void **);
    int (*register_image)(void **, EGLImage, unsigned);
    int (*mapped_frame)(CudaEglFrame *, void *, unsigned, unsigned);
    int (*unregister_image)(void *);
};

struct candidate_layout {
    const char *format_name;
    uint32_t fourcc;
    enum AVPixelFormat sw_format;
    enum { EXPLICIT_LINEAR, LINEAR_USAGE, NATIVE } method;
};

static const struct candidate_layout candidates[] = {
    { "ARGB8888", DRM_FORMAT_ARGB8888, AV_PIX_FMT_RGB32, EXPLICIT_LINEAR },
    { "XRGB8888", DRM_FORMAT_XRGB8888, AV_PIX_FMT_0RGB32, EXPLICIT_LINEAR },
    { "ARGB8888", DRM_FORMAT_ARGB8888, AV_PIX_FMT_RGB32, LINEAR_USAGE },
    { "XRGB8888", DRM_FORMAT_XRGB8888, AV_PIX_FMT_0RGB32, LINEAR_USAGE },
    { "ARGB8888", DRM_FORMAT_ARGB8888, AV_PIX_FMT_RGB32, NATIVE },
    { "XRGB8888", DRM_FORMAT_XRGB8888, AV_PIX_FMT_0RGB32, NATIVE },
};

struct slot {
    struct gbm_bo *bo;
    EGLImage image;
    GLuint texture, framebuffer;
    void *registered, *array;
    AVBufferRef *lease;
    unsigned used;
};

struct probe {
    struct cuda cuda;
    struct gbm_device *gbm;
    EGLDisplay display;
    EGLContext gl;
    EGLSurface pbuffer;
    bool initialized, current, cuda_current;
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC target_texture;
    AVBufferRef *device, *frames;
    AVCodecContext *codec;
    AVFrame *frame;
    AVPacket *packet;
    int fd;
    unsigned packets;
    bool emit;
    struct slot ring[SLOTS];
};

static bool has_extension(const char *list, const char *extension)
{
    if (!list) return false;
    const size_t n = strlen(extension);
    for (const char *p = list; (p = strstr(p, extension)); p += n)
        if ((p == list || p[-1] == ' ') && (p[n] == '\0' || p[n] == ' '))
            return true;
    return false;
}

static bool load_cuda(struct cuda *c)
{
    c->library = dlopen("libcuda.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!c->library) return false;
    c->init = dlsym(c->library, "cuInit");
    c->push = dlsym(c->library, "cuCtxPushCurrent_v2");
    c->pop = dlsym(c->library, "cuCtxPopCurrent_v2");
    c->register_image = dlsym(c->library, "cuGraphicsEGLRegisterImage");
    c->mapped_frame = dlsym(c->library, "cuGraphicsResourceGetMappedEglFrame");
    c->unregister_image = dlsym(c->library, "cuGraphicsUnregisterResource");
    return c->init && c->push && c->pop && c->register_image &&
           c->mapped_frame && c->unregister_image;
}

static void drop_lease(void *opaque, uint8_t *data)
{
    // The CUDA resource owns the array. FFmpeg only owns references to it.
    (void)opaque;
    (void)data;
}

static void release_ring(struct probe *p)
{
    for (unsigned i = 0; i < SLOTS; i++) {
        struct slot *s = &p->ring[i];
        av_buffer_unref(&s->lease);
        if (s->registered) p->cuda.unregister_image(s->registered);
        if (p->current) {
            glDeleteFramebuffers(1, &s->framebuffer);
            glDeleteTextures(1, &s->texture);
        }
        if (s->image != EGL_NO_IMAGE) eglDestroyImage(p->display, s->image);
        if (s->bo) gbm_bo_destroy(s->bo);
        *s = (struct slot){0};
    }
}

static void cleanup(struct probe *p)
{
    // NVENC caches registered resources. Destroy the encoder before any
    // CUDA registration, EGLImage or GBM allocation disappears.
    av_frame_free(&p->frame);
    av_packet_free(&p->packet);
    avcodec_free_context(&p->codec);
    release_ring(p);
    if (p->cuda_current) {
        void *previous;
        p->cuda.pop(&previous);
    }
    av_buffer_unref(&p->frames);
    av_buffer_unref(&p->device);
    if (p->current)
        eglMakeCurrent(p->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    if (p->pbuffer != EGL_NO_SURFACE) eglDestroySurface(p->display, p->pbuffer);
    if (p->gl != EGL_NO_CONTEXT) eglDestroyContext(p->display, p->gl);
    if (p->initialized) eglTerminate(p->display);
    if (p->gbm) gbm_device_destroy(p->gbm);
    if (p->fd >= 0) close(p->fd);
    if (p->cuda.library) dlclose(p->cuda.library);
}

static const char *setup_egl(struct probe *p, const char *node, char ordinal[16])
{
    p->fd = open(node, O_RDWR | O_CLOEXEC);
    if (p->fd < 0 || drmGetNodeTypeFromFd(p->fd) != DRM_NODE_RENDER)
        return "not_an_accessible_drm_render_node";
    p->gbm = gbm_create_device(p->fd);
    if (!p->gbm) return "gbm_device";
    p->display = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, p->gbm, NULL);
    if (p->display == EGL_NO_DISPLAY || !eglInitialize(p->display, NULL, NULL))
        return "egl_gbm_display";
    p->initialized = true;

    const char *extensions = eglQueryString(p->display, EGL_EXTENSIONS);
    if (!has_extension(extensions, "EGL_EXT_image_dma_buf_import") ||
        !has_extension(extensions, "EGL_EXT_image_dma_buf_import_modifiers"))
        return "egl_dmabuf_extensions";

    PFNEGLQUERYDISPLAYATTRIBEXTPROC query_display =
        (PFNEGLQUERYDISPLAYATTRIBEXTPROC)eglGetProcAddress("eglQueryDisplayAttribEXT");
    PFNEGLQUERYDEVICEATTRIBEXTPROC query_device =
        (PFNEGLQUERYDEVICEATTRIBEXTPROC)eglGetProcAddress("eglQueryDeviceAttribEXT");
    PFNEGLQUERYDEVICESTRINGEXTPROC query_device_string =
        (PFNEGLQUERYDEVICESTRINGEXTPROC)eglGetProcAddress("eglQueryDeviceStringEXT");
    EGLAttrib device = 0, cuda_device = -1;
    if (!query_display || !query_device || !query_device_string ||
        !query_display(p->display, EGL_DEVICE_EXT, &device) || !device ||
        !has_extension(query_device_string((EGLDeviceEXT)device, EGL_EXTENSIONS),
                       "EGL_NV_device_cuda") ||
        !query_device((EGLDeviceEXT)device, EGL_CUDA_DEVICE_NV, &cuda_device) ||
        cuda_device < 0 || cuda_device > INT_MAX)
        return "egl_device_has_no_matching_cuda_ordinal";
    snprintf(ordinal, 16, "%d", (int)cuda_device);

    // The GLES writer is only a probe fixture, not a proposed capture copy.
    if (!eglBindAPI(EGL_OPENGL_ES_API)) return "egl_gles_api";
    const bool surfaceless = has_extension(extensions, "EGL_KHR_surfaceless_context");
    const EGLint config_attrs[] = {
        EGL_SURFACE_TYPE, surfaceless ? EGL_DONT_CARE : EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_NONE,
    };
    EGLConfig config;
    EGLint count;
    if (!eglChooseConfig(p->display, config_attrs, &config, 1, &count) || count != 1)
        return "egl_gles_config";
    const EGLint context_attrs[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
    const EGLint surface_attrs[] = { EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE };
    p->gl = eglCreateContext(p->display, config, EGL_NO_CONTEXT, context_attrs);
    if (!surfaceless)
        p->pbuffer = eglCreatePbufferSurface(p->display, config, surface_attrs);
    if (p->gl == EGL_NO_CONTEXT || (!surfaceless && p->pbuffer == EGL_NO_SURFACE) ||
        !eglMakeCurrent(p->display, p->pbuffer, p->pbuffer, p->gl))
        return "egl_gles_context";
    p->current = true;
    p->target_texture = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)
        eglGetProcAddress("glEGLImageTargetTexture2DOES");
    if (!p->target_texture || !has_extension((const char *)glGetString(GL_EXTENSIONS),
                                           "GL_OES_EGL_image"))
        return "gles_egl_image_extension";
    return NULL;
}

static const char *setup_slot(struct probe *p, struct slot *s,
                              const struct candidate_layout *candidate, uint64_t modifier)
{
    errno = 0;
    s->bo = candidate->method == LINEAR_USAGE
        ? gbm_bo_create(p->gbm, WIDTH, HEIGHT, candidate->fourcc,
                        GBM_BO_USE_RENDERING | GBM_BO_USE_LINEAR)
        : gbm_bo_create_with_modifiers2(p->gbm, WIDTH, HEIGHT, candidate->fourcc,
                                        &modifier, 1, GBM_BO_USE_RENDERING);
    if (!s->bo) {
        const int error = errno;
        fprintf(stderr, "  GBM allocation: errno=%d (%s)\n", error,
                error ? strerror(error) : "not set");
        return "gbm_allocation";
    }
    const uint64_t actual = gbm_bo_get_modifier(s->bo);
    const int planes = gbm_bo_get_plane_count(s->bo);
    const uint32_t fourcc = gbm_bo_get_format(s->bo);
    fprintf(stderr, "  GBM layout: fourcc=0x%08" PRIx32
            " modifier=0x%016" PRIx64 " planes=%d\n", fourcc, actual, planes);
    if (fourcc != candidate->fourcc || planes != 1 || actual != modifier)
        return "gbm_layout_mismatch";

    errno = 0;
    const int fd = gbm_bo_get_fd_for_plane(s->bo, 0);
    if (fd < 0) {
        const int error = errno;
        fprintf(stderr, "  GBM export: errno=%d (%s)\n", error,
                error ? strerror(error) : "not set");
        return "gbm_export_fd";
    }
    const EGLAttrib attrs[] = {
        EGL_WIDTH, WIDTH, EGL_HEIGHT, HEIGHT,
        EGL_LINUX_DRM_FOURCC_EXT, candidate->fourcc,
        EGL_DMA_BUF_PLANE0_FD_EXT, fd,
        EGL_DMA_BUF_PLANE0_OFFSET_EXT, gbm_bo_get_offset(s->bo, 0),
        EGL_DMA_BUF_PLANE0_PITCH_EXT, gbm_bo_get_stride_for_plane(s->bo, 0),
        EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, (uint32_t)modifier,
        EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT, (uint32_t)(modifier >> 32),
        EGL_NONE,
    };
    s->image = eglCreateImage(p->display, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT,
                              NULL, attrs);
    close(fd);
    if (s->image == EGL_NO_IMAGE) {
        fprintf(stderr, "  EGL import: 0x%x\n", (unsigned)eglGetError());
        return "egl_image_import";
    }
    void *registration = NULL;
    const int register_result = p->cuda.register_image(&registration, s->image, CUDA_READ_ONLY);
    if (register_result) {
        fprintf(stderr, "  CUDA registration: %d\n", register_result);
        return "cuda_egl_image_registration";
    }
    s->registered = registration;
    CudaEglFrame mapped = {0};
    const int mapped_result = p->cuda.mapped_frame(&mapped, s->registered, 0, 0);
    if (mapped_result) {
        fprintf(stderr, "  CUDA map: %d\n", mapped_result);
        return "cuda_mapped_frame";
    }
    if (mapped.type != CUDA_ARRAY_FRAME || mapped.planes != 1 ||
        mapped.channels != 4 || mapped.format != CUDA_UNSIGNED_INT8 ||
        mapped.width != WIDTH || mapped.height != HEIGHT || !mapped.frame.arrays[0])
        return "cuda_image_is_not_packed_8_bit_array";
    s->array = mapped.frame.arrays[0];
    s->lease = av_buffer_create(s->array, 1, drop_lease, NULL, AV_BUFFER_FLAG_READONLY);
    if (!s->lease) return "av_frame_lease";

    glGenTextures(1, &s->texture);
    glBindTexture(GL_TEXTURE_2D, s->texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    p->target_texture(GL_TEXTURE_2D, s->image);
    glGenFramebuffers(1, &s->framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, s->framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
                           s->texture, 0);
    const GLenum framebuffer_status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    const GLenum gl_error = glGetError();
    if (framebuffer_status != GL_FRAMEBUFFER_COMPLETE || gl_error != GL_NO_ERROR) {
        fprintf(stderr, "  GLES framebuffer: status=0x%x error=0x%x\n",
                framebuffer_status, gl_error);
        return "gles_pattern_framebuffer";
    }
    return NULL;
}

static const struct candidate_layout *select_ring(struct probe *p)
{
    fprintf(stderr, "GBM backend: %s\n", gbm_device_get_backend_name(p->gbm));
    for (size_t index = 0; index < sizeof(candidates) / sizeof(candidates[0]); index++) {
        const struct candidate_layout *candidate = &candidates[index];
        const char *method = candidate->method == EXPLICIT_LINEAR ? "explicit LINEAR" :
            candidate->method == LINEAR_USAGE ? "GBM_BO_USE_LINEAR" : "native rendering layout";
        fprintf(stderr, "Trying %s with %s\n", candidate->format_name, method);
        uint64_t modifier = DRM_FORMAT_MOD_LINEAR;
        if (candidate->method == NATIVE) {
            // Discover a renderable modifier, then request it explicitly for
            // every slot as the recorder would after Wayland negotiation.
            struct gbm_bo *sample = gbm_bo_create(p->gbm, WIDTH, HEIGHT, candidate->fourcc,
                                                  GBM_BO_USE_RENDERING);
            if (!sample) {
                fprintf(stderr, "  Native GBM allocation failed: %s\n", strerror(errno));
                continue;
            }
            modifier = gbm_bo_get_modifier(sample);
            gbm_bo_destroy(sample);
            fprintf(stderr, "  Native modifier: 0x%016" PRIx64 "\n", modifier);
            if (modifier == DRM_FORMAT_MOD_INVALID || modifier == DRM_FORMAT_MOD_LINEAR)
                continue;
        }
        unsigned i = 0;
        for (; i < SLOTS; i++) {
            const char *why = setup_slot(p, &p->ring[i], candidate, modifier);
            if (why) {
                fprintf(stderr, "  slot %u/%u rejected: %s\n", i + 1, SLOTS, why);
                break;
            }
        }
        if (i == SLOTS) {
            fprintf(stderr, "%u %s DMA-BUFs registered as CUDA arrays (%s)\n",
                    SLOTS, candidate->format_name, method);
            return candidate;
        }
        release_ring(p);
    }
    return NULL;
}

static bool drain(struct probe *p, bool flushing)
{
    for (;;) {
        const int ret = avcodec_receive_packet(p->codec, p->packet);
        if (ret == AVERROR(EAGAIN)) return !flushing;
        if (ret == AVERROR_EOF) return flushing;
        if (ret < 0 || p->packet->size <= 0 || p->packet->pts != p->packets)
            return false;
        if (p->emit && fwrite(p->packet->data, 1, p->packet->size, stdout) !=
                       (size_t)p->packet->size)
            return false;
        av_packet_unref(p->packet);
        p->packets++;
    }
}

static const char *encode(struct probe *p, unsigned frames)
{
    for (unsigned frame = 0; frame < frames; frame++) {
        struct slot *s = NULL;
        for (unsigned i = 0; i < SLOTS; i++) {
            struct slot *candidate = &p->ring[(frame + i) % SLOTS];
            if (av_buffer_get_ref_count(candidate->lease) == 1) {
                s = candidate;
                break;
            }
        }
        if (!s) return "nvenc_retains_all_four_slots";

        // Rotate distinct colors so a hardware run can spot channel swaps or
        // stale content. glFinish is intentional for this feasibility test.
        glBindFramebuffer(GL_FRAMEBUFFER, s->framebuffer);
        glViewport(0, 0, WIDTH, HEIGHT);
        glClearColor(frame % 3 == 0, frame % 3 == 1, frame % 3 == 2, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        glFinish();
        if (glGetError() != GL_NO_ERROR) return "gles_pattern_write";

        AVFrame *in = p->frame;
        in->format = p->codec->pix_fmt;
        in->width = WIDTH;
        in->height = HEIGHT;
        in->pts = frame;
        in->data[0] = s->array;
        in->linesize[0] = WIDTH * 4;
        in->buf[0] = av_buffer_ref(s->lease);
        in->hw_frames_ctx = av_buffer_ref(p->frames);
        if (!in->buf[0] || !in->hw_frames_ctx) return "av_frame_reference";
        const int ret = avcodec_send_frame(p->codec, in);
        av_frame_unref(in);
        if (ret < 0) return frame == 0 ? "nvenc_first_array_submit" : "nvenc_array_reuse_submit";
        s->used++;
        if (!drain(p, false)) return "nvenc_packet_order_or_write";
        if (frame == 0) fprintf(stderr, "first CUDA array accepted by h264_nvenc\n");
    }
    if (avcodec_send_frame(p->codec, NULL) < 0 || !drain(p, true))
        return "nvenc_flush";
    if (p->packets != frames || (p->emit && fflush(stdout) != 0))
        return "nvenc_packet_count_or_write";
    for (unsigned i = 0; i < SLOTS; i++) {
        if (p->ring[i].used < 2) return "nvenc_slot_not_reused";
        if (av_buffer_get_ref_count(p->ring[i].lease) != 1)
            return "nvenc_retained_frame_after_flush";
    }
    return NULL;
}

static int run(struct probe *p, const char *node, unsigned frames)
{
    const char *why = "cuda_driver_missing_or_incomplete";
    int status = SKIP;
    if (!load_cuda(&p->cuda)) goto done;
    if (p->cuda.init(0)) {
        why = "cuda_init_failed";
        goto done;
    }

    const AVCodec *encoder = avcodec_find_encoder_by_name("h264_nvenc");
    const enum AVPixelFormat cuarray = av_get_pix_fmt("cuarray");
    const void *formats = NULL;
    int format_count = 0;
    if (!encoder || cuarray == AV_PIX_FMT_NONE ||
        avcodec_get_supported_config(NULL, encoder, AV_CODEC_CONFIG_PIX_FORMAT, 0,
                                     &formats, &format_count) < 0 || !formats) {
        why = "ffmpeg_nvenc_cuarray_not_available";
        goto done;
    }
    const enum AVPixelFormat *pix_fmts = formats;
    bool supports_array = false;
    for (int i = 0; i < format_count; i++) supports_array |= pix_fmts[i] == cuarray;
    if (!supports_array) {
        why = "ffmpeg_nvenc_cuarray_not_available";
        goto done;
    }

    status = 1;
    char ordinal[16];
    if ((why = setup_egl(p, node, ordinal))) goto done;
    why = "ffmpeg_cuda_device_on_egl_ordinal";
    if (av_hwdevice_ctx_create(&p->device, AV_HWDEVICE_TYPE_CUDA, ordinal, NULL, 0) < 0)
        goto done;
    AVHWDeviceContext *device = (AVHWDeviceContext *)p->device->data;
    // cuda_ctx is the first public member of AVCUDADeviceContext. Avoid a
    // compile-time dependency on FFmpeg's external ffnvcodec/CUDA headers.
    void *cuda_context = NULL;
    memcpy(&cuda_context, device->hwctx, sizeof(cuda_context));
    why = "cuda_context_push";
    if (!cuda_context || p->cuda.push(cuda_context)) goto done;
    p->cuda_current = true;
    fprintf(stderr, "%s: EGL and CUDA device ordinal %s\n", node, ordinal);
    why = "no_gbm_to_cuda_array_path";
    const struct candidate_layout *candidate = select_ring(p);
    if (!candidate) goto done;

    why = "ffmpeg_cuarray_frames_context";
    p->frames = av_hwframe_ctx_alloc(p->device);
    if (!p->frames) goto done;
    AVHWFramesContext *context = (AVHWFramesContext *)p->frames->data;
    context->format = cuarray;
    context->sw_format = candidate->sw_format;
    context->width = WIDTH;
    context->height = HEIGHT;
    if (av_hwframe_ctx_init(p->frames) < 0) goto done;
    why = "nvenc_cuarray_open";
    p->codec = avcodec_alloc_context3(encoder);
    p->frame = av_frame_alloc();
    p->packet = av_packet_alloc();
    if (!p->codec || !p->frame || !p->packet) goto done;
    p->codec->pix_fmt = cuarray;
    p->codec->hw_frames_ctx = av_buffer_ref(p->frames);
    p->codec->width = WIDTH;
    p->codec->height = HEIGHT;
    p->codec->time_base = (AVRational){1, 60};
    p->codec->framerate = (AVRational){60, 1};
    p->codec->max_b_frames = 0;
    if (!p->codec->hw_frames_ctx ||
        av_opt_set(p->codec->priv_data, "preset", "p1", 0) < 0 ||
        av_opt_set(p->codec->priv_data, "tune", "ull", 0) < 0 ||
        av_opt_set_int(p->codec->priv_data, "zerolatency", 1, 0) < 0 ||
        av_opt_set_int(p->codec->priv_data, "delay", 0, 0) < 0 ||
        avcodec_open2(p->codec, encoder, NULL) < 0)
        goto done;

    if ((why = encode(p, frames))) goto done;
    fprintf(stderr, "PASS: %u packets; slot uses %u/%u/%u/%u; no retained frames\n",
            p->packets, p->ring[0].used, p->ring[1].used, p->ring[2].used, p->ring[3].used);
    return 0;

done:
    fprintf(stderr, "%s: %s (%u completed packets)\n",
            status == SKIP ? "SKIP" : "FAIL", why, p->packets);
    return status;
}

int main(int argc, char **argv)
{
    struct probe p = { .fd = -1, .display = EGL_NO_DISPLAY,
        .gl = EGL_NO_CONTEXT, .pbuffer = EGL_NO_SURFACE };
    unsigned frames = 120;
    if (argc < 2 || argc > 4) goto usage;
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "--emit-h264")) {
            if (p.emit) goto usage;
            p.emit = true;
        } else if (!strncmp(argv[i], "--frames=", 9)) {
            char *end = NULL;
            errno = 0;
            unsigned long n = strtoul(argv[i] + 9, &end, 10);
            if (errno || *end || n < 8 || n > 36000) goto usage;
            frames = (unsigned)n;
        } else goto usage;
    }
    if (argv[1][0] == '-') goto usage;
    const int status = run(&p, argv[1], frames);
    cleanup(&p);
    return status;

usage:
    fprintf(stderr, "usage: %s /dev/dri/renderDNNN [--frames=120] [--emit-h264]\n",
            argv[0]);
    return 2;
}
