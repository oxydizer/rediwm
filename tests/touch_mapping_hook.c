// Noninstalled fake libinput backend for touchscreens. Exercises the
// production touch lifecycle in an isolated headless compositor: emits
// wlr_touch devices with stable identity facts, injects touch events and
// records the compositor's cursor mapping decisions. No host input devices.
#define _GNU_SOURCE
#define WLR_USE_UNSTABLE
#include <assert.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <libinput.h>
#include <libudev.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wayland-server-core.h>
#include <wlr/backend/headless.h>
#include <wlr/backend/libinput.h>
#include <wlr/interfaces/wlr_touch.h>
#include <wlr/types/wlr_cursor.h>
#include <wlr/types/wlr_output.h>

struct fake_device {
    struct wlr_touch touch;
    bool live;
    char backend_output[24]; // the libinput WL_OUTPUT association, "" for none
    char mapped_output[24]; // what the compositor last assigned, "" for none
    unsigned generation;
};
enum { DEVICE_COUNT = 3 };
static struct fake_device devices[DEVICE_COUNT];
static struct wlr_backend *backend;
static const struct wlr_touch_impl impl = {.name = "touch-mapping-fixture"};
static const char *names[] = {"Fixture Touchscreen A", "Fixture Touchscreen B", "Fixture Touchscreen A"};
static const char *serials[] = {"fixture-touch-a", "fixture-touch-b", "fixture-touch-a"};
static const char *paths[] = {"pci-fixture-touch-usb-0:1", "pci-fixture-touch-usb-0:2", "pci-fixture-touch-usb-0:1"};
static char sysnames[DEVICE_COUNT][32];
static uint32_t now_ms = 1000;

struct packet {
    uint32_t cmd, index, param; // param: touch id, or backend variant on connect
    double x, y;
};

static int index_of(const void *device) {
    for (unsigned i = 0; i < DEVICE_COUNT; i++) if (device == &devices[i]) return (int)i;
    return -1;
}
static int live_index(const void *device) {
    int i = index_of(device);
    assert(i >= 0 && devices[i].live); // Any stale selected-device access aborts.
    return i;
}
#define REAL(name) __typeof__(&name) real = (__typeof__(&name))dlsym(RTLD_NEXT, #name); assert(real)

static void snapshot(void) {
    const char *path = getenv("REDIWM_TEST_TOUCH_STATE");
    assert(path);
    char temporary[4096];
    assert(snprintf(temporary, sizeof(temporary), "%s.tmp", path) < (int)sizeof(temporary));
    FILE *file = fopen(temporary, "w");
    assert(file);
    fputs("[", file);
    for (unsigned i = 0; i < DEVICE_COUNT; i++) {
        struct fake_device *d = &devices[i];
        fprintf(file, "%s{\"live\":%s,\"backend\":\"%s\",\"mapped\":\"%s\",\"generation\":%u}",
            i ? "," : "", d->live ? "true" : "false", d->backend_output, d->mapped_output, d->generation);
    }
    fputs("]\n", file);
    assert(fclose(file) == 0);
    assert(rename(temporary, path) == 0);
}

static void emit(struct fake_device *d, uint32_t cmd, uint32_t id, double x, double y) {
    now_ms += 10;
    switch (cmd) {
    case 3: {
        struct wlr_touch_down_event ev = {.touch = &d->touch, .time_msec = now_ms, .touch_id = (int32_t)id, .x = x, .y = y};
        wl_signal_emit_mutable(&d->touch.events.down, &ev);
        break;
    }
    case 4: {
        struct wlr_touch_motion_event ev = {.touch = &d->touch, .time_msec = now_ms, .touch_id = (int32_t)id, .x = x, .y = y};
        wl_signal_emit_mutable(&d->touch.events.motion, &ev);
        break;
    }
    case 5: {
        struct wlr_touch_up_event ev = {.touch = &d->touch, .time_msec = now_ms, .touch_id = (int32_t)id};
        wl_signal_emit_mutable(&d->touch.events.up, &ev);
        break;
    }
    default: assert(false);
    }
}

static int input_ready(int fd, uint32_t mask, void *data) {
    (void)mask; (void)data;
    struct packet p;
    ssize_t n;
    while ((n = read(fd, &p, sizeof(p))) == sizeof(p)) {
        assert(p.index < DEVICE_COUNT);
        struct fake_device *d = &devices[p.index];
        switch (p.cmd) {
        case 1:
            assert(!d->live);
            d->live = true;
            d->generation++;
            snprintf(sysnames[p.index], sizeof(sysnames[p.index]), "event%u", p.index + d->generation * 10);
            // param selects the backend-reported output association; like
            // wlroots' libinput backend, the cursor owns the copy.
            assert(p.param <= 2);
            snprintf(d->backend_output, sizeof(d->backend_output), "%s",
                p.param == 0 ? "" : p.param == 1 ? "HEADLESS-1" : "HEADLESS-2");
            wlr_touch_init(&d->touch, &impl, names[p.index]);
            d->touch.output_name = p.param ? strdup(d->backend_output) : NULL;
            wl_signal_emit_mutable(&backend->events.new_input, &d->touch.base);
            break;
        case 2:
            assert(d->live);
            wlr_touch_finish(&d->touch);
            d->live = false;
            d->mapped_output[0] = '\0';
            break;
        case 6:
            assert(d->live);
            wl_signal_emit_mutable(&d->touch.events.frame, NULL);
            break;
        case 3:
        case 4:
        case 5:
            assert(d->live);
            emit(d, p.cmd, p.param, p.x, p.y);
            break;
        default:
            assert(false);
        }
        snapshot();
    }
    assert(n <= 0);
    return 0;
}

struct wlr_backend *wlr_headless_backend_create(struct wl_event_loop *loop) {
    REAL(wlr_headless_backend_create);
    backend = real(loop);
    const char *path = getenv("REDIWM_TEST_TOUCH_COMMANDS");
    assert(path && backend);
    int fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    assert(fd >= 0);
    assert(wl_event_loop_add_fd(loop, fd, WL_EVENT_READABLE, input_ready, NULL));
    snapshot();
    return backend;
}

void wlr_backend_destroy(struct wlr_backend *target) {
    REAL(wlr_backend_destroy);
    if (target == backend) {
        for (unsigned i = 0; i < DEVICE_COUNT; i++) if (devices[i].live) {
            wlr_touch_finish(&devices[i].touch);
            devices[i].live = false;
        }
    }
    real(target);
}

// The mapping ground truth: record the compositor's decision, then let the
// real cursor apply it, so injected touches resolve through it.
void wlr_cursor_map_input_to_output(struct wlr_cursor *cursor, struct wlr_input_device *device, struct wlr_output *output) {
    REAL(wlr_cursor_map_input_to_output);
    const int i = index_of(device);
    if (i >= 0) {
        assert(devices[i].live);
        snprintf(devices[i].mapped_output, sizeof(devices[i].mapped_output), "%s", output ? output->name : "");
        snapshot();
    }
    real(cursor, device, output);
}

bool wlr_input_device_is_libinput(struct wlr_input_device *device) {
    for (unsigned i = 0; i < DEVICE_COUNT; i++) if (device == &devices[i].touch.base) return true;
    REAL(wlr_input_device_is_libinput);
    return real(device);
}

struct libinput_device *wlr_libinput_get_device_handle(struct wlr_input_device *device) {
    for (unsigned i = 0; i < DEVICE_COUNT; i++) if (device == &devices[i].touch.base) {
        assert(devices[i].live);
        return (struct libinput_device *)&devices[i];
    }
    REAL(wlr_libinput_get_device_handle);
    return real(device);
}

const char *libinput_device_get_name(struct libinput_device *device) { return names[live_index(device)]; }
const char *libinput_device_get_sysname(struct libinput_device *device) { return sysnames[live_index(device)]; }
unsigned int libinput_device_get_id_bustype(struct libinput_device *device) { live_index(device); return 3; }
unsigned int libinput_device_get_id_vendor(struct libinput_device *device) { live_index(device); return 0x1234; }
unsigned int libinput_device_get_id_product(struct libinput_device *device) { live_index(device); return 0x5678; }
struct udev_device *libinput_device_get_udev_device(struct libinput_device *device) { live_index(device); return (struct udev_device *)device; }
struct udev_device *udev_device_unref(struct udev_device *device) {
    if (index_of(device) >= 0) return NULL;
    REAL(udev_device_unref);
    return real(device);
}
struct udev_device *udev_device_get_parent(struct udev_device *device) {
    if (index_of(device) >= 0) return NULL;
    REAL(udev_device_get_parent);
    return real(device);
}
const char *udev_device_get_sysattr_value(struct udev_device *device, const char *key) {
    if (index_of(device) >= 0) {
        if (strcmp(key, "bInterfaceNumber") == 0) return "00";
        return NULL;
    }
    REAL(udev_device_get_sysattr_value);
    return real(device, key);
}
const char *udev_device_get_property_value(struct udev_device *device, const char *key) {
    const int i = index_of(device);
    if (i >= 0) {
        if (strcmp(key, "ID_PATH") == 0) return paths[i];
        if (strcmp(key, "ID_SERIAL_SHORT") == 0) return serials[i];
        return NULL;
    }
    REAL(udev_device_get_property_value);
    return real(device, key);
}
