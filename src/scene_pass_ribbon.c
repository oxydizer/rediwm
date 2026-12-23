// Optional ribbon program: never built or visited by ordinary window draws.
#include "scene_pass_internal.h"
#include "ribbon.h"
#include "node.h"

// The linear twin: the same shader under another
// name, whose sRGB, premultiplied result is decoded to linear light. Built inside
// scene_pass_enter, when ribbons and linear passes are both on.
bool scene_pass_ribbon_build_linear(struct rediwm_scene_renderer *r) {
    if (!r->ribbon.id || r->ribbon_lin.id) return true;
    return scene_pass_program_init(r, &r->ribbon_lin, PROGRAM_BIT_RIBBON_LIN, SHADER_RIBBON, SHADER_LINEAR);
}

bool rediwm_scene_renderer_set_ribbons(struct rediwm_scene_renderer *r, bool enabled) {
    assert(!r->active);
    if (enabled == (r->ribbon.id != 0)) return true;
    struct gl_state state;
    if (!scene_pass_enter(r, &state)) return false;
    bool ok = true;
    if (enabled) {
        ok = scene_pass_program_init(r, &r->ribbon, PROGRAM_BIT_RIBBON, SHADER_RIBBON, 0);
        if (ok && !r->vk) {
            glGenBuffers(1, &r->ribbon_vertices);
            ok = r->ribbon_vertices && glGetError() == GL_NO_ERROR;
        }
        // A linear pass draws them only through the twin.
        if (ok && r->has_linear) ok = scene_pass_ribbon_build_linear(r);
    }
    if (!enabled || !ok) {
    if (!r->vk) {
            glDeleteProgram(r->ribbon.id);
            glDeleteProgram(r->ribbon_lin.id);
            glDeleteBuffers(1, &r->ribbon_vertices);
    }
        r->ribbon = (struct program){0};
        r->ribbon_lin = (struct program){0};
        r->ribbon_vertices = 0;
    }
    scene_pass_leave(r, &state);
    return ok;
}

void rediwm_scene_pass_add_ribbon(struct wlr_render_pass *base, struct wlr_box box,
        const struct rediwm_ribbon *mesh, const pixman_region32_t *clip, float opacity,
        struct wlr_texture *texture) {
    struct pass *p = owned_pass(base);
    struct rediwm_scene_renderer *r = p->renderer;
    if (p->failed || mesh->count < 4 || !pixman_region32_not_empty((pixman_region32_t *)clip)) return;
    struct program *g = p->linear ? &r->ribbon_lin : &r->ribbon;
    if (!g->id || mesh->count > REDIWM_RIBBON_VERTICES) { p->failed = true; return; }
    scene_pass_setup(p, g, box, WLR_RENDER_BLEND_MODE_PREMULTIPLIED);
    if (p->failed) return;
    uniform_1i(g, g->loc.mode, mesh->edge);
    uniform_1f(g, g->loc.alpha, opacity);
    struct wlr_drm_syncobj_timeline *timeline = p->source ? p->source->wait_timeline : NULL;
    uint64_t point = p->source ? p->source->wait_point : 0;
    if (mesh->edge == 2 && p->vk) {
        if (!scene_vk.texture(p->vk, 0, texture, p->source, timeline, point, false)) { p->failed = true; return; }
    } else if (mesh->edge == 2) {
        struct wlr_gles2_texture_attribs a;
        if (!gles_texture_get(r->renderer, texture, &a) || a.target != GL_TEXTURE_2D ||
                !scene_pass_wait_texture(p, texture, timeline, point)) { p->failed = true; return; }
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, a.tex);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);

    }
    uniform_2fv(g, g->loc.fade, 1, mesh->fade);
    uniform_4f(g, g->loc.motion, mesh->motion[0], mesh->motion[1], mesh->motion[2], mesh->motion[3]);
    uniform_1f(g, g->loc.collapse, mesh->collapse);
    uniform_4f(g, g->loc.color, mesh->color[0], mesh->color[1], mesh->color[2], mesh->color[3] * opacity);
    uniform_4f(g, g->loc.bcolor, mesh->core_color[0], mesh->core_color[1], mesh->core_color[2], mesh->core_color[3] * opacity);
    float vertices[REDIWM_RIBBON_VERTICES][4];
    const void *data = mesh->vertices;
    if (p->redirected) {
        // Backdrop captures have already scaled dst; their mesh offsets must
        // follow it into the reduced image as well.
        for (uint32_t i = 0; i < mesh->count; i++) {
            for (int j = 0; j < 4; j++) vertices[i][j] = mesh->vertices[i][j];
            vertices[i][0] /= p->factor;
            vertices[i][1] /= p->factor;
        }
        data = vertices;
    }
    if (p->vk) { scene_pass_mesh(p, clip, data, mesh->count); return; }
    glBindBuffer(GL_ARRAY_BUFFER, r->ribbon_vertices);
    glBufferData(GL_ARRAY_BUFFER, mesh->count * sizeof(mesh->vertices[0]), data, GL_STREAM_DRAW);
    glVertexAttribPointer(0, 4, GL_FLOAT, GL_FALSE, 0, NULL);
    glEnableVertexAttribArray(0);
    scene_pass_mesh(p, clip, data, mesh->count);
    // Restore the quad VAO/attribute used by every subsequent owned draw.
    glBindBuffer(GL_ARRAY_BUFFER, r->has_vao ? r->vertices : 0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, r->has_vao ? NULL : positions);
}
