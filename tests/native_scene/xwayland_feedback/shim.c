// Preloaded into the real Xwayland: one PCI GPU whose primary and render
// nodes are /dev/zero and /dev/null, and Mesa's software EGL behind it.
#define _GNU_SOURCE
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GL/gl.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <xf86drm.h>
static drmPciBusInfo bus = {0, 5, 0, 0};
static drmPciDeviceInfo info = {0x1002, 0x1636, 0, 0, 0};
static char *nodes[DRM_NODE_MAX] = {[DRM_NODE_PRIMARY] = "/dev/zero", [DRM_NODE_RENDER] = "/dev/null"};
static drmDevice device = {.nodes = nodes, .available_nodes = 1 << DRM_NODE_PRIMARY | 1 << DRM_NODE_RENDER, .bustype = DRM_BUS_PCI, .businfo.pci = &bus, .deviceinfo.pci = &info};
int drmGetDeviceFromDevId(dev_t id, uint32_t flags, drmDevicePtr *out) {
    (void)flags;
    if (major(id) != 1 || (minor(id) != 3 && minor(id) != 5)) return -19;
    *out = &device; return 0;
}
int drmGetDevice2(int fd, uint32_t flags, drmDevicePtr *out) { (void)fd; (void)flags; *out = &device; return 0; }
void drmFreeDevice(drmDevicePtr *d) { *d = NULL; }
int drmGetNodeTypeFromFd(int fd) { (void)fd; return DRM_NODE_RENDER; }
int drmGetCap(int fd, uint64_t c, uint64_t *v) { (void)fd; (void)c; *v = 0; return -1; }
static int gbm;
void *gbm_create_device(int fd) { (void)fd; return &gbm; }
void gbm_device_destroy(void *g) { (void)g; }
const char *gbm_device_get_backend_name(void *g) { (void)g; return "drm"; }
void *gbm_bo_create(void *g, uint32_t w, uint32_t h, uint32_t f, uint32_t u) { (void)g; (void)w; (void)h; (void)f; (void)u; return NULL; }
void *gbm_bo_create_with_modifiers2(void *g, uint32_t w, uint32_t h, uint32_t f, const uint64_t *m, unsigned n, uint32_t u) { (void)g; (void)w; (void)h; (void)f; (void)m; (void)n; (void)u; return NULL; }
void *gbm_bo_create_with_modifiers(void *g, uint32_t w, uint32_t h, uint32_t f, const uint64_t *m, unsigned n) { (void)g; (void)w; (void)h; (void)f; (void)m; (void)n; return NULL; }
static void *mesa(const char *name) {
    static __typeof__(eglGetProcAddress) *get;
    if (!get) get = dlsym(dlopen("libEGL.so.1", RTLD_LAZY), "eglGetProcAddress");
    return (void *)get(name);
}
static EGLDisplay display(EGLenum platform, void *native, const EGLint *a) {
    (void)platform; (void)native; (void)a;
    PFNEGLGETPLATFORMDISPLAYEXTPROC get = (void *)mesa("eglGetPlatformDisplayEXT");
    return get(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
}
static __eglMustCastToProperFunctionPointerType proc(const char *name) {
    return strcmp(name, "eglGetPlatformDisplayEXT") ? mesa(name) : (void *)display;
}
static const GLubyte *string(GLenum name) {
    const GLubyte *(*next)(GLenum) = (void *)mesa("glGetString");
    return name == GL_RENDERER ? (const GLubyte *)"fixture" : next(name);
}
__attribute__((constructor)) static void start(void) {
    void **p = dlsym(RTLD_DEFAULT, "epoxy_eglGetProcAddress"), **s = dlsym(RTLD_DEFAULT, "epoxy_glGetString");
    if (!p || !s) return;
    *p = proc; *s = string;
}
