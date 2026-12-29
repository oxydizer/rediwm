// Preloaded into the desktop by cover_flow.py: a file next to the test switches
// on one failure of the real renderer.
#define _GNU_SOURCE
#include <GLES2/gl2.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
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
