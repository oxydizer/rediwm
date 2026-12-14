// Noninstalled fixture loaded into the compositor alone. Times wlroots'
// screen-capture copy so the compositor-side capture transfer cost has
// in-situ numbers beside the recorder's; see
// docs/plans/recording-gpu-resident-capture.md. Lines on stderr (the
// compositor log) and, when REDIWM_TIMING_LOG names a writable path,
// appended to that file as well (a measurement run may drive a suite whose
// temporary logs do not survive):
//   compositor-timing capture-copy <micros> <width>x<height>
//     wlr_ext_image_copy_capture_frame_v1_copy_buffer: the whole copy into
//     the capture client's buffer (SHM readback today, GPU blit for a
//     DMA-BUF destination). The timed call is wlroots' exported
//     copy_buffer(frame, source, renderer).
//   compositor-timing readback <micros> <width>x<height>
//     wlr_texture_read_pixels: the GL readback inside the SHM copy path
//     ( GLES2 runs glFinish() first, so the stall is included). Empty
//     during DMA-BUF captures.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <xf86drm.h>
#define WLR_USE_UNSTABLE
#include <wlr/render/pass.h>
#include <wlr/render/wlr_texture.h>
#include <wlr/types/wlr_buffer.h>
#include <wlr/types/wlr_ext_image_copy_capture_v1.h>

static int64_t micros(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

static int side_log = -2; // -2: unopened, -1: none requested, else a descriptor.

static void emit(const char *line) {
    dprintf(2, "%s", line);
    if (side_log == -2) {
        const char *path = getenv("REDIWM_TIMING_LOG");
        side_log = path && path[0] ? open(path, O_WRONLY | O_CREAT | O_APPEND, 0600) : -1;
    }
    if (side_log >= 0) dprintf(side_log, "%s", line);
}

enum detail_mode { DETAIL_OFF, DETAIL_INLINE, DETAIL_BUFFERED };
enum phase { COPY, IMPORT, BEGIN, DRAW, SUBMIT, EGL_CURRENT, GL_FLUSH, GL_FINISH, DRM_IOCTL, EMIT, PHASES };

static const char *const phase_names[PHASES] = {
    "copy", "texture-import", "begin", "draw", "submit", "egl-current", "gl-flush", "gl-finish", "drm-ioctl", "log",
};

struct interval {
    int64_t wall_ns, cpu_ns;
    unsigned count;
};

struct sample {
    struct interval phases[PHASES];
    long voluntary, involuntary;
    int width, height;
};

// One headless compositor output, with a fixed upper limit for diagnostic runs.
static struct sample samples[4096];
static unsigned sample_count, dropped;
static _Thread_local struct sample *active;

static int64_t nanos(clockid_t clock) {
    struct timespec value;
    clock_gettime(clock, &value);
    return (int64_t)value.tv_sec * 1000000000 + value.tv_nsec;
}

static struct interval start_phase(void) {
    if (!active) return (struct interval){0};
    const int64_t cpu = nanos(CLOCK_THREAD_CPUTIME_ID);
    return (struct interval){.wall_ns = nanos(CLOCK_MONOTONIC), .cpu_ns = cpu};
}

static void end_phase(enum phase phase, struct interval start) {
    if (!start.wall_ns) return;
    const int64_t elapsed = nanos(CLOCK_MONOTONIC) - start.wall_ns;
    struct interval *result = &active->phases[phase];
    result->wall_ns += elapsed;
    result->cpu_ns += nanos(CLOCK_THREAD_CPUTIME_ID) - start.cpu_ns;
    result->count++;
}

static enum detail_mode timing_detail(void) {
    static int mode = -1;
    if (mode < 0) {
        const char *value = getenv("REDIWM_TIMING_DETAIL");
        mode = value && strcmp(value, "buffered") == 0 ? DETAIL_BUFFERED :
            value && strcmp(value, "inline") == 0 ? DETAIL_INLINE : DETAIL_OFF;
    }
    return mode;
}

static void emit_copy(int64_t elapsed, int width, int height) {
    char line[96];
    snprintf(line, sizeof line, "compositor-timing capture-copy %" PRId64 " %dx%d\n", elapsed, width, height);
    emit(line);
}

__attribute__((destructor)) static void dump_profile(void) {
    for (unsigned frame = 0; frame < sample_count; frame++) {
        const struct sample *sample = &samples[frame];
        if (timing_detail() == DETAIL_BUFFERED)
            emit_copy(sample->phases[COPY].wall_ns / 1000, sample->width, sample->height);
        fprintf(stderr, "compositor-switches %u %ld %ld\n", frame, sample->voluntary, sample->involuntary);
        for (unsigned phase = 0; phase < PHASES; phase++) {
            const struct interval *elapsed = &sample->phases[phase];
            fprintf(stderr, "compositor-profile %u %s %" PRId64 " %" PRId64 " %u\n",
                frame, phase_names[phase], elapsed->wall_ns, elapsed->cpu_ns, elapsed->count);
        }
    }
    if (dropped) fprintf(stderr, "compositor-profile-dropped %u\n", dropped);
}

bool wlr_texture_read_pixels(struct wlr_texture *texture,
        const struct wlr_texture_read_pixels_options *options) {
    static bool (*real)(struct wlr_texture *, const struct wlr_texture_read_pixels_options *);
    if (!real) real = dlsym(RTLD_NEXT, "wlr_texture_read_pixels");
    const int64_t start = micros();
    const bool ok = real(texture, options);
    const struct wlr_box box = options->src_box;
    const int width = box.width ? box.width : (int)texture->width;
    const int height = box.height ? box.height : (int)texture->height;
    char line[96];
    snprintf(line, sizeof line, "compositor-timing readback %" PRId64 " %dx%d\n", micros() - start, width, height);
    emit(line);
    return ok;
}

bool wlr_ext_image_copy_capture_frame_v1_copy_buffer(
        struct wlr_ext_image_copy_capture_frame_v1 *frame, struct wlr_buffer *source,
        struct wlr_renderer *renderer) {
    static bool (*real)(struct wlr_ext_image_copy_capture_frame_v1 *, struct wlr_buffer *,
            struct wlr_renderer *);
    if (!real) real = dlsym(RTLD_NEXT, "wlr_ext_image_copy_capture_frame_v1_copy_buffer");
    const enum detail_mode mode = timing_detail();
    if (mode != DETAIL_OFF && !active && sample_count < sizeof(samples) / sizeof(samples[0])) {
        struct rusage before, after;
        getrusage(RUSAGE_THREAD, &before);
        active = &samples[sample_count++];
        active->width = source->width;
        active->height = source->height;
        const struct interval started = start_phase();
        const bool ok = real(frame, source, renderer);
        end_phase(COPY, started);
        getrusage(RUSAGE_THREAD, &after);
        active->voluntary = after.ru_nvcsw - before.ru_nvcsw;
        active->involuntary = after.ru_nivcsw - before.ru_nivcsw;
        if (mode == DETAIL_INLINE) {
            const struct interval logging = start_phase();
            emit_copy(active->phases[COPY].wall_ns / 1000, source->width, source->height);
            end_phase(EMIT, logging);
        }
        active = NULL;
        return ok;
    }
    if (mode != DETAIL_OFF && !active) dropped++;
    const int64_t start = micros();
    const bool ok = real(frame, source, renderer);
    emit_copy(micros() - start, source->width, source->height);
    return ok;
}

// EGL and GL costs are inclusive in the enclosing render-pass phases.
#define PROFILE(phase, expression) do {                   \
    const struct interval started = start_phase();       \
    __auto_type result = (expression);                    \
    end_phase(phase, started);                            \
    return result;                                        \
} while (0)

struct wlr_texture *wlr_texture_from_buffer(struct wlr_renderer *renderer, struct wlr_buffer *buffer) {
    static struct wlr_texture *(*real)(struct wlr_renderer *, struct wlr_buffer *);
    if (!real) real = dlsym(RTLD_NEXT, "wlr_texture_from_buffer");
    PROFILE(IMPORT, real(renderer, buffer));
}

struct wlr_render_pass *wlr_renderer_begin_buffer_pass(struct wlr_renderer *renderer,
        struct wlr_buffer *buffer, const struct wlr_buffer_pass_options *options) {
    static struct wlr_render_pass *(*real)(struct wlr_renderer *, struct wlr_buffer *, const struct wlr_buffer_pass_options *);
    if (!real) real = dlsym(RTLD_NEXT, "wlr_renderer_begin_buffer_pass");
    PROFILE(BEGIN, real(renderer, buffer, options));
}

void wlr_render_pass_add_texture(struct wlr_render_pass *pass, const struct wlr_render_texture_options *options) {
    static void (*real)(struct wlr_render_pass *, const struct wlr_render_texture_options *);
    if (!real) real = dlsym(RTLD_NEXT, "wlr_render_pass_add_texture");
    const struct interval started = start_phase();
    real(pass, options);
    end_phase(DRAW, started);
}

bool wlr_render_pass_submit(struct wlr_render_pass *pass) {
    static bool (*real)(struct wlr_render_pass *);
    if (!real) real = dlsym(RTLD_NEXT, "wlr_render_pass_submit");
    PROFILE(SUBMIT, real(pass));
}

EGLBoolean eglMakeCurrent(EGLDisplay display, EGLSurface draw, EGLSurface read, EGLContext context) {
    static EGLBoolean (*real)(EGLDisplay, EGLSurface, EGLSurface, EGLContext);
    if (!real) real = dlsym(RTLD_NEXT, "eglMakeCurrent");
    PROFILE(EGL_CURRENT, real(display, draw, read, context));
}

void glFlush(void) {
    static void (*real)(void);
    if (!real) real = dlsym(RTLD_NEXT, "glFlush");
    const struct interval started = start_phase();
    real();
    end_phase(GL_FLUSH, started);
}

void glFinish(void) {
    static void (*real)(void);
    if (!real) real = dlsym(RTLD_NEXT, "glFinish");
    const struct interval started = start_phase();
    real();
    end_phase(GL_FINISH, started);
}

int drmIoctl(int fd, unsigned long request, void *argument) {
    static _Thread_local int (*real)(int, unsigned long, void *);
    if (!real) real = dlsym(RTLD_NEXT, "drmIoctl");
    PROFILE(DRM_IOCTL, real(fd, request, argument));
}
