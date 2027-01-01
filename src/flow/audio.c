/* Observe sink ports, including wired jack transitions on an existing sink.
 * PulseAudio and PipeWire-Pulse both supply this interface. Only the audio
 * main loop touches the list. It writes bounded records to the owner's pipe. */
#define _GNU_SOURCE
#include <pulse/pulseaudio.h>
#include <pulse/rtclock.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <stdio.h>

extern bool rediflow_allowed(void *guard);

enum { max_sinks = 64 };
struct output {
    char sink[256], port[128], description[128];
};
struct tracked {
    uint32_t index;
    bool present, plugged;
    struct output pending;
    int fd;
    pa_time_event *settle;
};
struct monitor {
    pa_threaded_mainloop *loop;
    pa_context *context;
    struct tracked sinks[max_sinks];
    int fd;
    bool initialized;
};

static bool headset(const char *name) {
    return name && (strcasestr(name, "headphone") || strcasestr(name, "headset") ||
                    strcasestr(name, "earbud") || strcasestr(name, "earphone"));
}

/* Profiles, ports and restored volumes often arrive in one hotplug burst.
 * Wait for the device to settle before applying user actions. A removal
 * cancels the deadline, and no polling happens between changes. */
static void deliver(pa_mainloop_api *api, pa_time_event *event, const struct timeval *time, void *user) {
    (void)time;
    struct tracked *entry = user;
    api->time_free(event);
    entry->settle = NULL;
    ssize_t written = write(entry->fd, &entry->pending, sizeof(entry->pending));
    (void)written;
}

static void cancel(struct monitor *monitor, struct tracked *entry) {
    if (entry->settle) {
        pa_threaded_mainloop_get_api(monitor->loop)->time_free(entry->settle);
        entry->settle = NULL;
    }
}

static void info(pa_context *context, const pa_sink_info *sink, int end, void *user) {
    struct monitor *monitor = user;
    if (end) {
        monitor->initialized = true;
        return;
    }
    if (!sink || !sink->name || strlen(sink->name) >= sizeof(((struct output *)0)->sink)) return;
    struct tracked *entry = NULL;
    for (size_t i = 0; i < max_sinks; ++i) {
        struct tracked *item = &monitor->sinks[i];
        if (!item->present && !entry) entry = item;
        if (item->present && item->index == sink->index) {
            entry = item;
            break;
        }
    }
    if (!entry) return;
    const char *port = NULL;
    bool connected = (headset(sink->name) || headset(sink->description) ||
                      headset(pa_proplist_gets(sink->proplist, PA_PROP_DEVICE_FORM_FACTOR)));
    bool has_headphone_port = false;
    for (uint32_t i = 0; i < sink->n_ports; ++i) {
        const pa_sink_port_info *candidate = sink->ports[i];
        if (!headset(candidate->name) && !headset(candidate->description)) continue;
        has_headphone_port = true;
        if (candidate->available == PA_PORT_AVAILABLE_YES ||
            (candidate->available == PA_PORT_AVAILABLE_UNKNOWN && candidate == sink->active_port)) {
            port = candidate->name;
            break;
        }
    }
    if (has_headphone_port) connected = port != NULL;
    bool pending = !entry->plugged || entry->settle;
    cancel(monitor, entry);
    entry->index = sink->index;
    entry->present = true;
    entry->plugged = connected;
    if (connected && pending && monitor->initialized) {
        struct output *event = &entry->pending;
        *event = (struct output){0};
        snprintf(event->sink, sizeof(event->sink), "%s", sink->name);
        if (port) snprintf(event->port, sizeof(event->port), "%s", port);
        if (sink->description) snprintf(event->description, sizeof(event->description), "%s", sink->description);
        entry->fd = monitor->fd;
        const pa_usec_t settle_us = 300000;
        entry->settle = pa_context_rttime_new(context, pa_rtclock_now() + settle_us, deliver, entry);
    }
}

static void changed(pa_context *context, pa_subscription_event_type_t event, uint32_t index, void *user) {
    struct monitor *monitor = user;
    if ((event & PA_SUBSCRIPTION_EVENT_TYPE_MASK) == PA_SUBSCRIPTION_EVENT_REMOVE) {
        for (size_t i = 0; i < max_sinks; ++i) {
            if (monitor->sinks[i].index != index) continue;
            cancel(monitor, &monitor->sinks[i]);
            monitor->sinks[i] = (struct tracked){0};
        }
        return;
    }
    pa_operation *operation = pa_context_get_sink_info_by_index(context, index, info, monitor);
    if (operation) pa_operation_unref(operation);
}

static void state(pa_context *context, void *user) {
    if (pa_context_get_state(context) == PA_CONTEXT_FAILED) {
        struct monitor *monitor = user;
        const struct output disconnected = {0};
        ssize_t written = write(monitor->fd, &disconnected, sizeof(disconnected));
        (void)written;
        return;
    }
    if (pa_context_get_state(context) != PA_CONTEXT_READY) return;
    pa_context_set_subscribe_callback(context, changed, user);
    pa_operation *operation = pa_context_subscribe(context, PA_SUBSCRIPTION_MASK_SINK, NULL, NULL);
    if (operation) pa_operation_unref(operation);
    operation = pa_context_get_sink_info_list(context, info, user);
    if (operation) pa_operation_unref(operation);
}

void rediflow_audio_stop(struct monitor *monitor) {
    if (!monitor) return;
    if (monitor->loop) {
        pa_threaded_mainloop_stop(monitor->loop);
        for (size_t i = 0; i < max_sinks; ++i) cancel(monitor, &monitor->sinks[i]);
    }
    if (monitor->context) {
        pa_context_set_state_callback(monitor->context, NULL, NULL);
        pa_context_disconnect(monitor->context);
        pa_context_unref(monitor->context);
    }
    if (monitor->loop) pa_threaded_mainloop_free(monitor->loop);
    free(monitor);
}

struct monitor *rediflow_audio_start(int fd) {
    struct monitor *monitor = calloc(1, sizeof(*monitor));
    if (!monitor) return NULL;
    monitor->fd = fd;
    monitor->loop = pa_threaded_mainloop_new();
    if (!monitor->loop) goto fail;
    monitor->context = pa_context_new(pa_threaded_mainloop_get_api(monitor->loop), "RediFlow");
    if (!monitor->context) goto fail;
    pa_context_set_state_callback(monitor->context, state, monitor);
    if (pa_context_connect(monitor->context, NULL, PA_CONTEXT_NOAUTOSPAWN | PA_CONTEXT_NOFAIL, NULL) < 0 ||
        pa_threaded_mainloop_start(monitor->loop) < 0) goto fail;
    return monitor;
fail:
    rediflow_audio_stop(monitor);
    return NULL;
}

struct change {
    void *guard;
    const char *sink, *port;
    int volume;
    bool done, success, configured;
};

static void finish(pa_context *context, int success, void *user) {
    (void)context;
    struct change *change = user;
    change->done = true;
    change->success = success != 0;
}

static void default_read(pa_context *context, const pa_server_info *server, void *user) {
    struct change *change = user;
    if (!server) finish(context, 0, user);
    else if (server->default_sink_name && !strcmp(server->default_sink_name, change->sink))
        finish(context, 1, user);
}

static void default_changed(pa_context *context, pa_subscription_event_type_t type, uint32_t index, void *user) {
    (void)type;
    (void)index;
    struct change *change = user;
    if (!change->configured) return;
    pa_operation *operation = pa_context_get_server_info(context, default_read, user);
    if (operation) pa_operation_unref(operation);
    else finish(context, 0, user);
}

static void configured(pa_context *context, int success, void *user) {
    struct change *change = user;
    if (!success) return finish(context, 0, user);
    change->configured = true;
    default_changed(context, PA_SUBSCRIPTION_EVENT_SERVER, 0, user);
}

static void select_sink(pa_context *context, int success, void *user) {
    struct change *change = user;
    if (success && rediflow_allowed(change->guard)) {
        pa_operation *operation = pa_context_set_default_sink(context, change->sink, configured, user);
        if (operation) {
            pa_operation_unref(operation);
            return;
        }
    }
    finish(context, 0, user);
}

static void set_volume(pa_context *context, const pa_sink_info *sink, int end, void *user) {
    struct change *change = user;
    if (end > 0) return;
    if (sink) {
        pa_cvolume volume = sink->volume;
        pa_volume_t target = PA_VOLUME_NORM * change->volume / 100;
        if (pa_cvolume_max(&volume)) pa_cvolume_scale(&volume, target);
        else pa_cvolume_set(&volume, sink->volume.channels, target);
        if (!rediflow_allowed(change->guard)) return finish(context, 0, user);
        pa_operation *operation = pa_context_set_sink_volume_by_index(context, sink->index, &volume, finish, user);
        if (operation) {
            pa_operation_unref(operation);
            return;
        }
    }
    finish(context, 0, user);
}

static void ready(pa_context *context, void *user) {
    struct change *change = user;
    pa_context_state_t status = pa_context_get_state(context);
    if (!PA_CONTEXT_IS_GOOD(status)) return finish(context, 0, user);
    if (status != PA_CONTEXT_READY) return;
    pa_operation *operation;
    if (change->volume >= 0) {
        operation = pa_context_get_sink_info_by_name(context, change->sink, set_volume, user);
    } else {
        pa_context_set_subscribe_callback(context, default_changed, user);
        operation = pa_context_subscribe(context, PA_SUBSCRIPTION_MASK_SERVER, NULL, NULL);
        if (!operation) return finish(context, 0, user);
        pa_operation_unref(operation);
        if (!change->port || !*change->port) return select_sink(context, 1, user);
        if (!rediflow_allowed(change->guard)) return finish(context, 0, user);
        operation = pa_context_set_sink_port_by_name(context, change->sink, change->port, select_sink, user);
    }
    if (operation) pa_operation_unref(operation);
    else finish(context, 0, user);
}

static void expired(pa_mainloop_api *api, pa_time_event *event, const struct timeval *time, void *user) {
    (void)api;
    (void)event;
    (void)time;
    finish(NULL, 0, user);
}

/* An ordered action runs off the UI thread. Wait for the server's answer
 * before executing the next block, even if a default change is still in flight. */
bool rediflow_audio_change(void *guard, const char *sink, const char *port, int volume) {
    struct change change = {.guard = guard, .sink = sink, .port = port, .volume = volume};
    pa_mainloop *loop = pa_mainloop_new();
    if (!loop) return false;
    pa_context *context = pa_context_new(pa_mainloop_get_api(loop), "RediFlow");
    if (context) {
        pa_context_set_state_callback(context, ready, &change);
        if (pa_context_connect(context, NULL, PA_CONTEXT_NOAUTOSPAWN, NULL) >= 0 &&
            pa_context_rttime_new(context, pa_rtclock_now() + 3000000, expired, &change)) {
            while (!change.done && pa_mainloop_iterate(loop, 1, NULL) >= 0) {}
        }
        pa_context_set_state_callback(context, NULL, NULL);
        pa_context_disconnect(context);
        pa_context_unref(context);
    }
    pa_mainloop_free(loop);
    return change.success;
}
