// Each program keeps its latest std140 parameters. GLES loose uniforms keep
// their values across binds, so only changes reach the driver.
#pragma once
#include <assert.h>
#include <stdbool.h>
#include <string.h>
#include <GLES2/gl2.h>
#include <draw_uniforms.h>

struct program {
    GLuint id;
    unsigned bit; // which bit of pass.targets_set tracks this program's target size
    enum shader_family family;
    unsigned flags;
    bool packed;
    union shader_params params;
    struct shader_locations loc;
    float dim_brightness, dim_saturation;
};

// The unit quad every draw is made of.
static const GLfloat positions[] = {0, 0, 1, 0, 0, 1, 1, 1};

static inline bool uniform_changed(struct program *g, struct uniform_slot slot,
        const void *value, size_t bytes) {
    if (slot.location < 0) return false;
    unsigned char *data = (unsigned char *)&g->params + slot.offset;
    if (memcmp(data, value, bytes) == 0) return false;
    memcpy(data, value, bytes);
    return !g->packed;
}
static inline void uniform_1i(struct program *g, struct uniform_slot slot, int value) {
    if (uniform_changed(g, slot, &value, sizeof(value))) glUniform1i(slot.location, value);
}
static inline void uniform_1f(struct program *g, struct uniform_slot slot, float x) {
    if (uniform_changed(g, slot, &x, sizeof(x))) glUniform1f(slot.location, x);
}
static inline void uniform_2f(struct program *g, struct uniform_slot slot, float x, float y) {
    const float value[] = {x, y};
    if (uniform_changed(g, slot, value, sizeof(value))) glUniform2f(slot.location, x, y);
}
static inline void uniform_3f(struct program *g, struct uniform_slot slot, float x, float y, float z) {
    const float value[] = {x, y, z};
    if (uniform_changed(g, slot, value, sizeof(value))) glUniform3f(slot.location, x, y, z);
}
static inline void uniform_4f(struct program *g, struct uniform_slot slot, float x, float y, float z, float w) {
    const float value[] = {x, y, z, w};
    if (uniform_changed(g, slot, value, sizeof(value))) glUniform4f(slot.location, x, y, z, w);
}
static inline void uniform_4fv(struct program *g, struct uniform_slot slot, int count, const float *value) {
    if (uniform_changed(g, slot, value, sizeof(float) * 4 * count)) glUniform4fv(slot.location, count, value);
}
static inline void uniform_3fv(struct program *g, struct uniform_slot slot, int count, const float *value) {
    assert(count == 1);
    uniform_3f(g, slot, value[0], value[1], value[2]);
}
static inline void uniform_2fv(struct program *g, struct uniform_slot slot, int count, const float *value) {
    if (slot.location < 0) return;
    bool upload = false;
    for (int i = 0; i < count; i++) {
        // std140 array elements have at least a vec4 stride.
        struct uniform_slot element = {slot.location, slot.offset + i * 16};
        upload |= uniform_changed(g, element, value + 2 * i, sizeof(float) * 2);
    }
    if (upload) glUniform2fv(slot.location, count, value);
}
static inline void uniform_mat3(struct program *g, struct uniform_slot slot, const float *value) {
    bool upload = false;
    for (int col = 0; col < 3; col++) {
        struct uniform_slot element = {slot.location, slot.offset + col * 16};
        upload |= uniform_changed(g, element, value + 3 * col, sizeof(float) * 3);
    }
    if (upload) glUniformMatrix3fv(slot.location, 1, GL_FALSE, value);
}
