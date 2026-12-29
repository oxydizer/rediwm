// A disposable, composed SDR texture. No desktop, client or capture access.
#include <EGL/egl.h>
#include <stdio.h>
#include "gles_card.h"

static void report(const char *s) { fprintf(stderr, "%s\n", s); }

static void pixel(int x, int y, int r, int b, int a) {
    unsigned char p[4];
    glReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, p);
    printf("%d,%d = %u %u %u %u\n", x, y, p[0], p[1], p[2], p[3]);
    assert(fabs(p[0]-r) <= 3 && p[1] == 0 && fabs(p[2]-b) <= 3 && fabs(p[3]-a) <= 3);
}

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
    struct program pane;
    assert(scene_program_build(&pane, 0, SHADER_PANE, 0, false, report));
    GLuint texture;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    unsigned char texels[64][64][4] = {0};
    for (int y=0; y<64; ++y) for (int x=0; x<64; ++x) {
        // Bright green poison surrounds the 48x48 used portion.
        texels[y][x][y>=48 || x>=48 ? 1 : x<24 ? 0 : 2] = 255;
        texels[y][x][3] = 255;
    }
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 64,64,0,GL_RGBA,GL_UNSIGNED_BYTE,texels);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, positions);
    glEnableVertexAttribArray(0);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
    glEnable(GL_SCISSOR_TEST);
    glScissor(20,0,76,96);
    // Negative logical origin, scale 1.5. Device edges x=12,84 with
    // heights 24,48 and common eye y=36. Texture midpoint projects to x=36.
    struct card_geometry c = {.left=-56,.right=-8,.left_top=16,.left_bottom=32,
        .right_top=8,.right_bottom=40,.width=32,.height=32,.vanish=.5f,.opacity=.8f,
        .reflection=.3f,.reflection_gap=.012f,.reflection_depth=.5f,.radius=4};
    assert(!gles_draw_card(&pane,&c,1.5,-64,0,96,96,47,64));
    assert(gles_draw_card(&pane,&c,1.5,-64,0,96,96,64,64));
    pixel(17,36,0,0,0);
    pixel(26,36,204,0,204);
    pixel(42,36,0,204,204);
    pixel(83,36,0,204,204);
    pixel(83,12,0,0,0);
    // At x=70.5 the floor is y=57.75, height=43.5.
    for (int y=61; y<=76; y+=5) {
        double f = 1 - ((y+.5-57.75)/43.5-.012)/.5;
        int a = (int)round(204*.3*f*f);
        pixel(70,y,0,a,a);
    }
    pixel(70,83,0,0,0);
    assert(glGetError()==GL_NO_ERROR);
    glDeleteProgram(pane.id);
    glDeleteTextures(1,&texture);
    eglMakeCurrent(d,EGL_NO_SURFACE,EGL_NO_SURFACE,EGL_NO_CONTEXT);
    eglDestroyContext(d,ctx);
    eglDestroySurface(d,s);
    eglTerminate(d);
}
