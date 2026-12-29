#pragma once
#include "gles_card.h"
#include <stdint.h>

// One renderer-owned scratch target, reused serially. No window owns the
// texture and no successful composition is valid for a subsequent draw.
struct card_target { GLuint texture, fbo; int width, height; };
static inline void card_retire(struct card_target *t) {
    if (t->fbo) glDeleteFramebuffers(1, &t->fbo);
    if (t->texture) glDeleteTextures(1, &t->texture);
    *t = (struct card_target){0};
}

struct card_layers {
    void *data;
    uint64_t id;
    unsigned count;
    bool (*valid)(void *, uint64_t);
    bool (*paint)(void *, unsigned, int, int);
    float backing[4]; // premultiplied
};

// Enter from the SDR scene pass with the unit quad, texture unit zero,
// premultiplied blending and damage scissor enabled. The host supplies its
// target and damage explicitly. No state queries, readback or device waits.
static inline bool card_composite(struct card_target *t, struct program *pane,
        const struct card_geometry *card, const struct card_layers *layers,
        double scale, double ox, double oy, GLuint output, int width, int height,
        int dx, int dy, int dw, int dh) {
    struct card_projection p;
    if (!layers->id || !layers->count || layers->count > 32 || !layers->valid || !layers->paint ||
            !layers->valid(layers->data, layers->id) || !(scale > 0) ||
            card->width <= 0 || card->height <= 0 || !(card->opacity > 0) ||
            !(card->width * scale <= 4096 && card->height * scale <= 4096) ||
            !project_card(card, scale, &p) || (t->fbo && output == t->fbo)) {
        card_retire(t);
        return false;
    }
    if (!t->texture || t->width < p.width || t->height < p.height) {
        card_retire(t);
        glGenTextures(1, &t->texture);
        glGenFramebuffers(1, &t->fbo);
        if (!t->texture || !t->fbo) { card_retire(t); return false; }
        t->width = p.width;
        t->height = p.height;
        glBindTexture(GL_TEXTURE_2D, t->texture);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA,t->width,t->height,0,GL_RGBA,GL_UNSIGNED_BYTE,NULL);
        glBindFramebuffer(GL_FRAMEBUFFER,t->fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,t->texture,0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
            glBindFramebuffer(GL_FRAMEBUFFER,output);
            card_retire(t);
            return false;
        }
    } else glBindFramebuffer(GL_FRAMEBUFFER,t->fbo);
    glBindTexture(GL_TEXTURE_2D,0);
    glViewport(0,0,p.width,p.height);
    glScissor(0,0,p.width,p.height);
    glClearColor(layers->backing[0],layers->backing[1],layers->backing[2],layers->backing[3]);
    glClear(GL_COLOR_BUFFER_BIT);
    bool ok = true;
    for (unsigned i=0; i<layers->count && ok; ++i)
        ok = layers->valid(layers->data,layers->id) && layers->paint(layers->data,i,p.width,p.height);
    glBindFramebuffer(GL_FRAMEBUFFER,output);
    glViewport(0,0,width,height);
    glScissor(dx,dy,dw,dh);
    glClearColor(0,0,0,1);
    if (!ok || !layers->valid(layers->data,layers->id) || glGetError()!=GL_NO_ERROR) {
        card_retire(t);
        return false;
    }
    glBindTexture(GL_TEXTURE_2D,t->texture);
    return gles_draw_card(pane,card,scale,ox,oy,width,height,t->width,t->height);
}
