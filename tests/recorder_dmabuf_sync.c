// Noninstalled Batch C synchronization probe (C1); see
// docs/plans/recording-gpu-resident-capture.md. wlroots 0.20.2 attaches no
// fences to captured frames, so a GPU-resident recorder must rely on the
// drivers' implicit dma_resv synchronization — this probe verifies that
// contract on real hardware, in both directions, across processes, the way
// C2 will exercise it:
//
//   writer process    an unrelated, freshly exec'd process (like the
//                    compositor: forking a process with live driver state
//                    deadlocks Mesa, so the writer is exec'd and reaches
//                    the buffers only through inherited DMA-BUF fds). It
//                    clears alternating solid red/blue frames into a
//                    two-buffer ring through EGL — eglCreateImage from the
//                    DMA-BUF, FBO, glClear, no glFinish — the same
//                    mechanism wlroots' copy_dmabuf uses.
//   reader process    imports the same DMA-BUFs into VAAPI (the recorder's
//                    consume step), converts to NV12 with random consumer
//                    lag, and scans every frame for torn content.
//
// A torn frame means a write raced a consumption or a reuse — the two
// hazards the sponsor named. Phase 1 is the control: the writer finishes
// each frame (glFinish) before signaling, so nothing may tear (a tear
// there indicts the probe). Phase 2 drops the writer-side wait: only the
// drivers' implicit fencing may keep the reader's view consistent.
//
// usage: recorder_dmabuf_sync [NODE] [WIDTH] [HEIGHT] [FRAMES]
#define _GNU_SOURCE
#include <fcntl.h>
#include <gbm.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <va/va.h>
#include <va/va_drm.h>
#include <va/va_drmcommon.h>
#include <drm_fourcc.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>

static const char *node_path;
static int frame_width, frame_height;

static void fail(const char *reason) {
    fprintf(stderr, "dmabuf-sync: %s\n", reason);
    exit(3);
}

static int64_t micros(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

// ---------------------------------------------------------------- reader ---

static VASurfaceID import_surface(VADisplay dpy, struct gbm_bo *bo) {
    int bo_fd = gbm_bo_get_fd(bo);
    if (bo_fd < 0) fail("gbm_bo_get_fd failed");
    VADRMPRIMESurfaceDescriptor descriptor;
    memset(&descriptor, 0, sizeof descriptor);
    descriptor.fourcc = VA_FOURCC_BGRX;
    descriptor.width = frame_width;
    descriptor.height = frame_height;
    descriptor.num_objects = 1;
    descriptor.objects[0].fd = bo_fd;
    descriptor.objects[0].size = (uint32_t)gbm_bo_get_stride(bo) * frame_height;
    descriptor.num_layers = 1;
    descriptor.layers[0].drm_format = DRM_FORMAT_XRGB8888;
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
    const VAStatus status = vaCreateSurfaces(dpy, VA_RT_FORMAT_RGB32, frame_width, frame_height, &surface, 1, attribs, 2);
    close(bo_fd);
    if (status != VA_STATUS_SUCCESS) fail("vaCreateSurfaces rejected the DMA-BUF import");
    return surface;
}

static VADisplay display_for_node(void) {
    const int fd = open(node_path, O_RDWR | O_CLOEXEC);
    if (fd < 0) fail("cannot open the render node");
    VADisplay dpy = vaGetDisplayDRM(fd);
    if (!dpy) fail("vaGetDisplayDRM failed");
    int major = 0, minor = 0;
    if (vaInitialize(dpy, &major, &minor) != VA_STATUS_SUCCESS) fail("vaInitialize failed");
    return dpy;
}

static VAContextID video_processor(VADisplay dpy) {
    VAConfigID config = VA_INVALID_ID;
    VAConfigAttrib attribute = {.type = VAConfigAttribRTFormat, .value = VA_RT_FORMAT_YUV420 | VA_RT_FORMAT_RGB32};
    if (vaCreateConfig(dpy, VAProfileNone, VAEntrypointVideoProc, &attribute, 1, &config) != VA_STATUS_SUCCESS)
        fail("vaCreateConfig(VideoProc) failed");
    VAContextID context = VA_INVALID_ID;
    if (vaCreateContext(dpy, config, frame_width, frame_height, VA_PROGRESSIVE, NULL, 0, &context) != VA_STATUS_SUCCESS)
        fail("vaCreateContext(VideoProc) failed");
    return context;
}

/// Scans one converted NV12 image: a torn frame has rows from more than one
/// solid colour, which shows up as a luma spread no uniform frame has.
static int torn_rows(const VAImage *image, const uint8_t *data) {
    int low = 255, high = 0;
    for (uint32_t y = 0; y < image->height; y++) {
        const uint8_t *row = data + image->offsets[0] + y * image->pitches[0];
        for (uint32_t x = 0; x < image->width; x++) {
            if (row[x] < low) low = row[x];
            if (row[x] > high) high = row[x];
        }
    }
    return high - low > 10;
}

/// Reader state, set up once and reused across both phases: its own display
/// and processor, the ring imported as sources, and NV12 destinations the
/// conversions land in.
struct reader_state {
    VADisplay dpy;
    VAContextID context;
    VASurfaceID sources[2], converted[2];
    VAImage image;
    unsigned seed;
};

static void reader_setup(struct reader_state *state, struct gbm_bo **ring) {
    state->dpy = display_for_node();
    state->context = video_processor(state->dpy);
    state->sources[0] = import_surface(state->dpy, ring[0]);
    state->sources[1] = import_surface(state->dpy, ring[1]);
    if (vaCreateSurfaces(state->dpy, VA_RT_FORMAT_YUV420, frame_width, frame_height,
                         state->converted, 2, NULL, 0) != VA_STATUS_SUCCESS)
        fail("vaCreateSurfaces(NV12) failed");
    VAImageFormat nv12 = {.fourcc = VA_FOURCC_NV12, .bits_per_pixel = 8};
    if (vaCreateImage(state->dpy, &nv12, frame_width, frame_height, &state->image) != VA_STATUS_SUCCESS)
        fail("vaCreateImage failed");
    state->seed = 67890;
}

/// Consumes `frames` signalled buffers with random consumer lag and
/// whole-frame consistency checks. Returns the torn-frame count;
/// `colours_seen` reports whether the stream was live (both solid colours
/// reached the reader).
static int reader_loop(struct reader_state *state, int signal_fd, int frames, int *colours_seen) {
    int torn = 0, red_rows = 0, blue_rows = 0;
    for (int frame = 0; frame < frames; frame++) {
        uint8_t mark = 0;
        if (read(signal_fd, &mark, 1) != 1) break;
        const int slot = mark % 2;
        // Consumer lag: sometimes wait before touching the buffer, the way a
        // busy recorder would.
        usleep(rand_r(&state->seed) % 3000);
        VAProcPipelineParameterBuffer parameters;
        memset(&parameters, 0, sizeof parameters);
        parameters.surface = state->sources[slot];
        parameters.surface_color_standard = VAProcColorStandardSRGB;
        parameters.output_color_standard = VAProcColorStandardBT709;
        VABufferID pipeline = VA_INVALID_ID;
        if (vaCreateBuffer(state->dpy, state->context, VAProcPipelineParameterBufferType,
                           sizeof parameters, 1, &parameters, &pipeline) != VA_STATUS_SUCCESS)
            fail("vaCreateBuffer(Pipeline) failed");
        if (vaBeginPicture(state->dpy, state->context, state->converted[slot]) != VA_STATUS_SUCCESS ||
                vaRenderPicture(state->dpy, state->context, &pipeline, 1) != VA_STATUS_SUCCESS ||
                vaEndPicture(state->dpy, state->context) != VA_STATUS_SUCCESS)
            fail("the video processor rejected the conversion");
        vaDestroyBuffer(state->dpy, pipeline);
        if (vaSyncSurface(state->dpy, state->converted[slot]) != VA_STATUS_SUCCESS) fail("vaSyncSurface failed");
        if (vaGetImage(state->dpy, state->converted[slot], 0, 0, frame_width, frame_height,
                       state->image.image_id) != VA_STATUS_SUCCESS)
            fail("vaGetImage failed");
        uint8_t *data = NULL;
        if (vaMapBuffer(state->dpy, state->image.buf, (void **)&data) != VA_STATUS_SUCCESS) fail("vaMapBuffer failed");
        if (torn_rows(&state->image, data)) torn++;
        // Chroma identifies the solid colour (red pushes V, blue pushes U).
        const int cx = frame_width / 2, cy = frame_height / 2;
        const int u = data[state->image.offsets[1] + (cy / 2) * state->image.pitches[1] + cx];
        const int v = data[state->image.offsets[1] + (cy / 2) * state->image.pitches[1] + cx + 1];
        if (v > 200) red_rows++;
        if (u > 200) blue_rows++;
        vaUnmapBuffer(state->dpy, state->image.buf);
    }
    *colours_seen = (red_rows > frames / 10 && blue_rows > frames / 10);
    return torn;
}

// ---------------------------------------------------------------- writer ---

/// The exec'd writer, run as its own pristine process (see the file header):
/// an EGL context like the compositor's renderer, the ring's DMA-BUFs
/// imported as EGL images and cleared to solid colours through an FBO.
/// With `wait_for_writes` the writer glFinish()es before signaling (the
/// control phase); otherwise the signal is submit-ordering only.
static int writer_main(int ring_fds[2], int signal_fd, const char *stride_text, int frames, int wait_for_writes) {
    const int stride = atoi(stride_text);
    const int fd = open(node_path, O_RDWR | O_CLOEXEC);
    if (fd < 0) fail("writer: cannot open the render node");
    struct gbm_device *gbm = gbm_create_device(fd);
    if (!gbm) fail("writer: gbm_create_device failed");
    EGLDisplay display = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, gbm, NULL);
    if (!display) fail("writer: eglGetPlatformDisplay failed");
    if (!eglInitialize(display, NULL, NULL)) fail("writer: eglInitialize failed");
    const char *extensions = eglQueryString(display, EGL_EXTENSIONS);
    if (!extensions || !strstr(extensions, "EGL_EXT_image_dma_buf_import"))
        fail("writer: EGL_EXT_image_dma_buf_import is missing");
    if (!eglBindAPI(EGL_OPENGL_ES_API)) fail("writer: eglBindAPI failed");
    // Surfaceless-context rendering: no EGL surface, just a context and
    // the DMA-BUF framebuffers (the GBM platform's configs offer window
    // surfaces, so that is what is asked for here).
    const EGLint configuration_attributes[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8,
        EGL_NONE,
    };
    EGLConfig configuration;
    EGLint matched = 0;
    if (!eglChooseConfig(display, configuration_attributes, &configuration, 1, &matched) || matched != 1)
        fail("writer: eglChooseConfig found no configuration");
    const EGLint context_attributes[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLContext context = eglCreateContext(display, configuration, EGL_NO_CONTEXT, context_attributes);
    if (!context) fail("writer: eglCreateContext failed");
    if (!eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, context))
        fail("writer: eglMakeCurrent failed (surfaceless context)");
    void (*image_to_texture)(GLenum, void *) = (void (*)(GLenum, void *))eglGetProcAddress("glEGLImageTargetTexture2DOES");
    if (!image_to_texture) fail("writer: glEGLImageTargetTexture2DOES is missing");

    GLuint framebuffers[2], textures[2];
    glGenFramebuffers(2, framebuffers);
    glGenTextures(2, textures);
    for (int slot = 0; slot < 2; slot++) {
        // The parent pins the ring to DRM_FORMAT_MOD_LINEAR; stating it
        // explicitly keeps the import unambiguous (the extension is part
        // of EGL_EXT_image_dma_buf_import_modifiers).
        const EGLAttrib image_attributes[] = {
            EGL_WIDTH, frame_width,
            EGL_HEIGHT, frame_height,
            EGL_LINUX_DRM_FOURCC_EXT, DRM_FORMAT_XRGB8888,
            EGL_DMA_BUF_PLANE0_FD_EXT, ring_fds[slot],
            EGL_DMA_BUF_PLANE0_OFFSET_EXT, 0,
            EGL_DMA_BUF_PLANE0_PITCH_EXT, stride,
            EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, (EGLint)(DRM_FORMAT_MOD_LINEAR & 0xffffffff),
            EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT, (EGLint)(DRM_FORMAT_MOD_LINEAR >> 32),
            EGL_NONE,
        };
        // Mesa takes the fd from the attrib list and requires a NULL
        // buffer for this target.
        EGLImage image = eglCreateImage(display, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, image_attributes);
        if (!image) {
            fprintf(stderr, "dmabuf-sync: writer: eglCreateImage rejected the DMA-BUF import (EGL error 0x%x)\n",
                    eglGetError());
            exit(3);
        }
        glBindTexture(GL_TEXTURE_2D, textures[slot]);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        image_to_texture(GL_TEXTURE_2D, image);
        glBindFramebuffer(GL_FRAMEBUFFER, framebuffers[slot]);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, textures[slot], 0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
            fail("writer: the DMA-BUF framebuffer is incomplete");
    }
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffers[0]);
    glViewport(0, 0, frame_width, frame_height);

    unsigned seed = 12345;
    for (int frame = 0; frame < frames; frame++) {
        const int slot = frame % 2;
        glBindFramebuffer(GL_FRAMEBUFFER, framebuffers[slot]);
        if (frame % 2) glClearColor(0.0f, 0.0f, 1.0f, 1.0f); // blue
        else glClearColor(1.0f, 0.0f, 0.0f, 1.0f);          // red
        glClear(GL_COLOR_BUFFER_BIT);
        if (wait_for_writes) glFinish();
        const uint8_t mark = (uint8_t)frame;
        if (write(signal_fd, &mark, 1) != 1) _exit(0); // reader gone
        // Pace like a compositor at frame rate, with jitter to move the
        // races around.
        usleep(300 + rand_r(&seed) % 700);
    }
    return 0;
}

// ------------------------------------------------------------------ main ---

int main(int argc, char **argv) {
    // The exec'd writer: its arguments name the inherited DMA-BUF and pipe
    // file descriptors and the buffer geometry, never any driver state
    // from this process.
    if (argc == 11 && !strcmp(argv[1], "--writer")) {
        node_path = argv[2];
        frame_width = atoi(argv[3]);
        frame_height = atoi(argv[4]);
        int ring_fds[2] = {atoi(argv[5]), atoi(argv[6])};
        const int signal_fd = atoi(argv[7]);
        const int frames = atoi(argv[9]);
        const int wait = atoi(argv[10]);
        return writer_main(ring_fds, signal_fd, argv[8], frames, wait) == 0 ? 0 : 3;
    }

    node_path = argc > 1 ? argv[1] : "/dev/dri/renderD128";
    frame_width = argc > 2 ? atoi(argv[2]) & ~1 : 1280;
    frame_height = argc > 3 ? atoi(argv[3]) & ~1 : 720;
    const int test_frames = argc > 4 ? atoi(argv[4]) : 400;
    const int control_frames = 100;
    if (frame_width < 2 || frame_height < 2 || test_frames < 50) return 2;
    setvbuf(stdout, NULL, _IONBF, 0);

    const int fd = open(node_path, O_RDWR | O_CLOEXEC);
    if (fd < 0) fail("cannot open the render node");
    struct gbm_device *gbm = gbm_create_device(fd);
    if (!gbm) fail("gbm_create_device failed");

    // The two-buffer ring the C2 recorder will own, allocated here with
    // GBM and shared with the writer only as DMA-BUF file descriptors. The
    // modifier is pinned to LINEAR so the writer's EGL import and the
    // reader's VAAPI import agree on the layout without implicit
    // driver-private tiling.
    struct gbm_bo *ring[2];
    int ring_fds[2];
    const uint64_t linear_modifier = DRM_FORMAT_MOD_LINEAR;
    for (int slot = 0; slot < 2; slot++) {
        ring[slot] = gbm_bo_create_with_modifiers2(gbm, frame_width, frame_height, GBM_FORMAT_XRGB8888,
                                                   &linear_modifier, 1, GBM_BO_USE_RENDERING | GBM_BO_USE_LINEAR);
        if (!ring[slot]) ring[slot] = gbm_bo_create(gbm, frame_width, frame_height, GBM_FORMAT_XRGB8888, GBM_BO_USE_LINEAR);
        if (!ring[slot]) fail("gbm_bo_create failed");
        const uint64_t actual_modifier = gbm_bo_get_modifier(ring[slot]);
        if (actual_modifier != DRM_FORMAT_MOD_LINEAR && actual_modifier != DRM_FORMAT_MOD_INVALID)
            fail("the ring buffer is not linear; EGL and VAAPI imports need an unambiguous layout");
        ring_fds[slot] = gbm_bo_get_fd(ring[slot]);
        if (ring_fds[slot] < 0) fail("gbm_bo_get_fd failed");
        // The exec'd writer inherits these; keep them open across exec.
        const int flags = fcntl(ring_fds[slot], F_GETFD);
        fcntl(ring_fds[slot], F_SETFD, flags & ~FD_CLOEXEC);
    }
    char stride_text[16];
    snprintf(stride_text, sizeof stride_text, "%d", gbm_bo_get_stride(ring[0]));
    printf("dmabuf-sync %s %dx%d control %d test %d\n",
           node_path, frame_width, frame_height, control_frames, test_frames);

    int signal_fds[2];
    if (pipe(signal_fds) != 0) fail("pipe failed");
    fcntl(signal_fds[1], F_SETFD, fcntl(signal_fds[1], F_GETFD) & ~FD_CLOEXEC);
    char arguments[10][24];
    snprintf(arguments[0], sizeof arguments[0], "--writer");
    snprintf(arguments[1], sizeof arguments[1], "%s", node_path);
    snprintf(arguments[2], sizeof arguments[2], "%d", frame_width);
    snprintf(arguments[3], sizeof arguments[3], "%d", frame_height);
    snprintf(arguments[4], sizeof arguments[4], "%d", ring_fds[0]);
    snprintf(arguments[5], sizeof arguments[5], "%d", ring_fds[1]);
    snprintf(arguments[6], sizeof arguments[6], "%d", signal_fds[1]);
    snprintf(arguments[7], sizeof arguments[7], "%s", stride_text);
    snprintf(arguments[8], sizeof arguments[8], "%d", control_frames);
    snprintf(arguments[9], sizeof arguments[9], "%d", 1); // control: wait
    char *const writer_argv[] = {argv[0], arguments[0], arguments[1], arguments[2], arguments[3],
                                 arguments[4], arguments[5], arguments[6], arguments[7], arguments[8],
                                 arguments[9], NULL};
    pid_t writer_pid = fork();
    if (writer_pid == 0) {
        execv("/proc/self/exe", writer_argv);
        _exit(127);
    }
    close(signal_fds[1]);
    for (int slot = 0; slot < 2; slot++) close(ring_fds[slot]);

    struct reader_state state;
    reader_setup(&state, ring);
    int colours = 0;
    const int64_t control_start = micros();
    const int control_torn = reader_loop(&state, signal_fds[0], control_frames, &colours);
    printf("dmabuf-sync control torn %d over %d frames (%" PRId64 " ms, both colours seen: %s)\n",
           control_torn, control_frames, (micros() - control_start) / 1000, colours ? "yes" : "no");
    if (control_torn != 0) fail("the control phase tore a frame; the probe itself is broken");
    if (!colours) fail("the control phase never delivered both colours; the probe is not live");
    int status = 0;
    waitpid(writer_pid, &status, 0);

    // Phase 2 — the real contract: readiness is ordering only, and only the
    // drivers' implicit dma_resv fencing may keep the reader consistent, in
    // both directions (write completion before consumption, consumption
    // completion before the writer reuses the buffer).
    if (pipe(signal_fds) != 0) fail("pipe failed");
    fcntl(signal_fds[1], F_SETFD, fcntl(signal_fds[1], F_GETFD) & ~FD_CLOEXEC);
    // Re-export the ring: the control writer's fds are gone with its process.
    for (int slot = 0; slot < 2; slot++) {
        ring_fds[slot] = gbm_bo_get_fd(ring[slot]);
        if (ring_fds[slot] < 0) fail("gbm_bo_get_fd failed");
        fcntl(ring_fds[slot], F_SETFD, fcntl(ring_fds[slot], F_GETFD) & ~FD_CLOEXEC);
    }
    snprintf(arguments[4], sizeof arguments[4], "%d", ring_fds[0]);
    snprintf(arguments[5], sizeof arguments[5], "%d", ring_fds[1]);
    snprintf(arguments[6], sizeof arguments[6], "%d", signal_fds[1]);
    snprintf(arguments[8], sizeof arguments[8], "%d", test_frames);
    snprintf(arguments[9], sizeof arguments[9], "%d", 0); // no writer-side wait
    writer_pid = fork();
    if (writer_pid == 0) {
        execv("/proc/self/exe", writer_argv);
        _exit(127);
    }
    close(signal_fds[1]);
    for (int slot = 0; slot < 2; slot++) close(ring_fds[slot]);

    const int64_t test_start = micros();
    colours = 0;
    const int test_torn = reader_loop(&state, signal_fds[0], test_frames, &colours);
    waitpid(writer_pid, &status, 0);
    printf("dmabuf-sync implicit torn %d over %d frames (%" PRId64 " ms, both colours seen: %s)\n",
           test_torn, test_frames, (micros() - test_start) / 1000, colours ? "yes" : "no");
    if (test_torn == 0 && colours) {
        printf("dmabuf-sync: implicit dma_resv synchronization held in both directions\n");
        return 0;
    }
    fprintf(stderr, "dmabuf-sync: implicit synchronization did not hold; C2 needs explicit fences\n");
    return 4;
}
