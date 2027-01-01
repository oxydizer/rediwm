// Offscreen benchmark in the disposable helper. Never touch the compositor's
// EGL context. The default EGL device can differ from the scanout device.
#include <stddef.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>

const char *rediwm_info_gpu_start(int side) {
    EGLDisplay display = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
    if (display == EGL_NO_DISPLAY || !eglInitialize(display, NULL, NULL)) return NULL;
    const EGLint attributes[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_NONE,
    };
    EGLConfig config;
    EGLint count = 0;
    if (!eglChooseConfig(display, attributes, &config, 1, &count) || count != 1) return NULL;
    const EGLint size[] = { EGL_WIDTH, side, EGL_HEIGHT, side, EGL_NONE };
    EGLSurface surface = eglCreatePbufferSurface(display, config, size);
    if (surface == EGL_NO_SURFACE) return NULL;
    const EGLint version[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
    EGLContext context = eglCreateContext(display, config, EGL_NO_CONTEXT, version);
    if (context == EGL_NO_CONTEXT || !eglMakeCurrent(display, surface, surface, context)) return NULL;
    return (const char *)glGetString(GL_RENDERER);
}

int rediwm_info_gpu_clear(float intensity) {
    glClearColor(intensity, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glFinish();
    return glGetError() == GL_NO_ERROR;
}
