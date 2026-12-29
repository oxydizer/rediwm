// A disposable, composed SDR texture. No desktop, client or capture access.
#include <EGL/egl.h>
#include <stdio.h>
#include "gles_card_target.h"

static void report(const char *s) { fprintf(stderr, "%s\n", s); }

static void pixel(int x, int y, int r, int b, int a) {
    unsigned char p[4];
    glReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, p);
    printf("%d,%d = %u %u %u %u\n", x, y, p[0], p[1], p[2], p[3]);
    assert(fabs(p[0]-r) <= 3 && p[1] == 0 && fabs(p[2]-b) <= 3 && fabs(p[3]-a) <= 3);
}


struct batch {
    struct program shaped;
    GLuint image[2];
    uint64_t id;
    bool locked, close_after_root;
};

static bool valid(void *data, uint64_t id) {
    struct batch *b = data;
    return b->id == id && !b->locked;
}

static bool layer(void *data, unsigned i, int w, int h) {
    struct batch *b = data;
    struct program *g = &b->shaped;
    assert(i < 2);
    glUseProgram(g->id);
    glBindTexture(GL_TEXTURE_2D, b->image[i]);
    uniform_2f(g, g->loc.target, w, h);
    // Child extends beyond the right edge. Crop away its green left half,
    // and invert the Y source to put blue at the bottom of the card.
    const float uv[] = {.5,1, 1,1, .5,0, 1,0};
    uniform_4fv(g,g->loc.coords,2,uv);
    uniform_4f(g,g->loc.dst,i ? w/2 : 0,0,w,h);
    uniform_1f(g,g->loc.alpha,i ? .5f : 1.f);
    glDrawArrays(GL_TRIANGLE_STRIP,0,4);
    if (!i && b->close_after_root) b->id = 0;
    return true;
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

    struct batch b = {.id=71};
    assert(scene_program_build(&b.shaped,0,SHADER_SHAPED,0,false,report));
    glGenTextures(2,b.image);
    const unsigned char images[2][16] = {
        {255,0,0,255, 255,0,0,255, 255,0,0,255, 255,0,0,255},
        {0,255,0,255, 0,0,128,128, 0,255,0,255, 0,0,0,0},
    };
    for (int i=0;i<2;i++) {
        glBindTexture(GL_TEXTURE_2D,b.image[i]);
        glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MAG_FILTER,GL_NEAREST);
        glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA,2,2,0,GL_RGBA,GL_UNSIGNED_BYTE,images[i]);
    }
    glVertexAttribPointer(0,2,GL_FLOAT,GL_FALSE,0,positions);
    glEnableVertexAttribArray(0);
    glEnable(GL_BLEND);
    glBlendFunc(GL_ONE,GL_ONE_MINUS_SRC_ALPHA);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_SCISSOR_TEST);
    struct card_target t = {0};
    struct card_layers layers = {.id=71,.count=2,.valid=valid,.paint=layer,.data=&b};
    struct card_geometry c = {.left=-56,.right=-8,.left_top=16,.left_bottom=32,
        .right_top=8,.right_bottom=40,.width=32,.height=32,.vanish=.5f,.opacity=.8f,
        .reflection=.3f,.reflection_gap=.012f,.reflection_depth=.5f,.radius=4};
#define COMPOSE() card_composite(&t,&pane,&c,&layers,1.5,-64,0,0,96,96,20,0,76,96)
    assert(COMPOSE());
    pixel(17,36,0,0,0);
    pixel(26,42,204,0,204);
    pixel(70,26,204,0,204);
    pixel(70,46,153,51,204);
    pixel(83,46,153,51,204);
    pixel(70,61,33,11,44);
    GLuint texture = t.texture;
    c.width=24;
    c.height=24;
    layers.count=1;
    glClearColor(0,0,0,0);
    glClear(GL_COLOR_BUFFER_BIT);
    assert(COMPOSE() && t.texture==texture);
    pixel(70,46,204,0,204);
    glClearColor(0,0,0,0);
    glClear(GL_COLOR_BUFFER_BIT);
    layers.count=2;
    b.close_after_root=true;
    assert(!COMPOSE() && !glIsTexture(texture) && !t.fbo);
    pixel(70,46,0,0,0);
    b.id=72;
    assert(!COMPOSE());
    layers.id=72;
    b.close_after_root=false;
    c.width=48;
    assert(COMPOSE() && t.width==72);
    b.locked=true;
    texture=t.texture;
    assert(!COMPOSE() && !glIsTexture(texture) && !t.fbo);
    assert(glGetError()==GL_NO_ERROR);
    glDeleteProgram(b.shaped.id);
    glDeleteTextures(2,b.image);
    glDeleteProgram(pane.id);
    eglMakeCurrent(d,EGL_NO_SURFACE,EGL_NO_SURFACE,EGL_NO_CONTEXT);
    eglDestroyContext(d,ctx);
    eglDestroySurface(d,s);
    eglTerminate(d);
}
