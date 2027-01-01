// Preloaded into the desktop by cover_flow.py: a file next to the test switches
// on one failure of the real renderer. It also stands in for what llvmpipe has
// not got: a device node to offer DMA-BUFs for, and fences as files.
#define _GNU_SOURCE
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <unistd.h>

static int on(const char *name) {
    const char *dir = getenv("REDIWM_TEST_FAULTS");
    char path[4096];
    if (!dir) return 0;
    snprintf(path, sizeof path, "%s/%s", dir, name);
    return access(path, F_OK) == 0;
}

// "row": the private target of a row cannot be drawn to. Frames go on.
GLenum glCheckFramebufferStatus(GLenum target) {
    static GLenum (*real)(GLenum);
    if (!real) real = (GLenum (*)(GLenum))dlsym(RTLD_NEXT, "glCheckFramebufferStatus");
    return on("row") ? GL_FRAMEBUFFER_UNSUPPORTED : real(target);
}

// "frame": the picture of the whole desktop cannot be read back. Only that
// step fails, after a complete row was drawn.
static int broken;
void glReadPixels(GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, void *pixels) {
    static void (*real)(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *);
    if (!real) real = (void (*)(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *))dlsym(RTLD_NEXT, "glReadPixels");
    if (on("frame")) broken = 1;
    else real(x, y, w, h, format, type, pixels);
}

GLenum glGetError(void) {
    static GLenum (*real)(void);
    if (!real) real = (GLenum (*)(void))dlsym(RTLD_NEXT, "glGetError");
    if (!broken) return real();
    broken = 0;
    return GL_OUT_OF_MEMORY;
}

// REDIWM_TEST_DMA: "node" offers linux-dmabuf, "fence" also has fences. The
// import itself stays Mesa's own. A fence is over when no file "hold" exists.
static int dma(const char *what) {
    const char *value = getenv("REDIWM_TEST_DMA");
    return value && (!strcmp(value, what) || !strcmp(value, "fence"));
}

static const char *EGLAPIENTRY device_string(EGLDeviceEXT device, EGLint name) {
    (void)device;
    return name == EGL_DRM_RENDER_NODE_FILE_EXT ? "/dev/null" : NULL;
}

static void *signal_later(void *data) {
    int fd = (int)(intptr_t)data;
    while (on("hold")) usleep(5000);
    if (eventfd_write(fd, 1)) abort();
    close(fd);
    return NULL;
}

static EGLint EGLAPIENTRY dup_fence(EGLDisplay display, EGLSync sync) {
    (void)display; (void)sync;
    if (on("nofence")) return -1;
    // The commands are done; only the news of it is late.
    glFinish();
    int fd = eventfd(0, EFD_CLOEXEC);
    pthread_t thread;
    if (fd < 0 || pthread_create(&thread, NULL, signal_later, (void *)(intptr_t)dup(fd))) abort();
    pthread_detach(thread);
    fprintf(stderr, "test fence\n");
    return fd;
}

__eglMustCastToProperFunctionPointerType eglGetProcAddress(const char *name) {
    static __typeof__(eglGetProcAddress) *real;
    if (!real) real = (__typeof__(real))dlsym(RTLD_NEXT, "eglGetProcAddress");
    if (dma("node") && !strcmp(name, "eglQueryDeviceStringEXT")) return (__eglMustCastToProperFunctionPointerType)device_string;
    if (dma("fence") && !strcmp(name, "eglDupNativeFenceFDANDROID")) return (__eglMustCastToProperFunctionPointerType)dup_fence;
    return real(name);
}

const char *eglQueryString(EGLDisplay display, EGLint name) {
    static __typeof__(eglQueryString) *real;
    static char all[8192];
    if (!real) real = (__typeof__(real))dlsym(RTLD_NEXT, "eglQueryString");
    const char *value = real(display, name);
    if (!value || !dma("fence") || name != EGL_EXTENSIONS || display == EGL_NO_DISPLAY) return value;
    snprintf(all, sizeof all, "%s EGL_ANDROID_native_fence_sync", value);
    return all;
}

EGLSync eglCreateSync(EGLDisplay display, EGLenum type, const EGLAttrib *attributes) {
    static __typeof__(eglCreateSync) *real;
    if (!real) real = (__typeof__(real))dlsym(RTLD_NEXT, "eglCreateSync");
    if (dma("fence") && type == EGL_SYNC_NATIVE_FENCE_ANDROID) type = EGL_SYNC_FENCE;
    return real(display, type, attributes);
}
