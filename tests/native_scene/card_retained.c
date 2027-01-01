#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdio.h>
#include <assert.h>
#include "scene_quad.h"
extern void replay(void);
int main(void) {
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    assert(eglInitialize(d, NULL, NULL));
    EGLConfig cfg;
    EGLint n;
    const EGLint attributes[] = { EGL_SURFACE_TYPE,EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE,EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE,8, EGL_GREEN_SIZE,8, EGL_BLUE_SIZE,8, EGL_ALPHA_SIZE,8, EGL_NONE };
    assert(eglChooseConfig(d, attributes, &cfg, 1, &n) && n == 1);
    EGLSurface s = eglCreatePbufferSurface(d, cfg, (EGLint[]){EGL_WIDTH,96,EGL_HEIGHT,96,EGL_NONE});
    EGLContext ctx = eglCreateContext(d, cfg, EGL_NO_CONTEXT, (EGLint[]){EGL_CONTEXT_CLIENT_VERSION,2,EGL_NONE});
    assert(ctx && s && eglMakeCurrent(d, s, s, ctx));
    puts((const char *)glGetString(GL_RENDERER));
    glVertexAttribPointer(0,2,GL_FLOAT,GL_FALSE,0,positions);
    glEnableVertexAttribArray(0);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE,GL_ONE_MINUS_SRC_ALPHA);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_SCISSOR_TEST);
    replay();
    eglMakeCurrent(d,EGL_NO_SURFACE,EGL_NO_SURFACE,EGL_NO_CONTEXT);
    eglDestroyContext(d,ctx);
    eglDestroySurface(d,s);
    eglTerminate(d);
}
