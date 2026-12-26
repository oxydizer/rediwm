// Shared shader compiler and program layout for the production and native passes.
#pragma once
#include "scene_pass_uniform.h"
#include <gles_sources.h>

static GLuint scene_shader(GLenum type, const char *prefix, const char *source, void (*report)(const char *)) {
    GLuint id = glCreateShader(type);
    if (!id) return 0;
    const char *strings[] = {prefix, source};
    glShaderSource(id, 2, strings, NULL);
    glCompileShader(id);
    GLint ok;
    glGetShaderiv(id, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetShaderInfoLog(id, sizeof(log), NULL, log);
        report(log);
        glDeleteShader(id);
        return 0;
    }
    return id;
}
static inline bool scene_program_build(struct program *p, unsigned bit, enum shader_family family,
        unsigned flags, bool packed, void (*report)(const char *)) {
    *p = (struct program){0};
    p->bit = bit;
    p->family = family;
    p->flags = flags;
    p->packed = packed;
    if (p->packed) {
        p->id = 1 + 16 * family + flags;
        get_locations(p, family, flags);
        return true;
    }
    const struct shader_sources *source = &shader_sources[family];
    const char *prefix = source->prefix[flags];
    GLuint vs = scene_shader(GL_VERTEX_SHADER, prefix, source->vert, report);
    GLuint fs = scene_shader(GL_FRAGMENT_SHADER, prefix, source->frag, report);
    if (vs && fs) {
        p->id = glCreateProgram();
        glAttachShader(p->id, vs);
        glAttachShader(p->id, fs);
        glBindAttribLocation(p->id, 0, "position");
        glLinkProgram(p->id);
        GLint ok;
        glGetProgramiv(p->id, GL_LINK_STATUS, &ok);
        // The linked executable owns everything needed for draws. Deleting an
        // attached shader only marks it for deletion; detach it as well so the
        // driver can release its source and compiler IR now.
        glDetachShader(p->id, vs);
        glDetachShader(p->id, fs);
        if (!ok) {
            glDeleteProgram(p->id);
            p->id = 0;
        }
    }
    glDeleteShader(vs);
    glDeleteShader(fs);
    if (!p->id) return false;
    get_locations(p, family, flags);
    if (flags & SHADER_EXTERNAL) {
        p->yuv_coefficients = glGetUniformLocation(p->id, "yuv_coefficients");
        p->chroma_sampler = glGetUniformLocation(p->id, "chroma_sampler");
    }
    // Samplers default to unit 0, and two of different types there (the external
    // program's `tex` and `front`) make every draw invalid: `front` is unit 1.
    if (p->loc.front.location >= 0) {
        glUseProgram(p->id);
        glUniform1i(p->loc.front.location, 1);
    }
    return true;
}
