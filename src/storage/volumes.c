/* UDisks2 volume monitor; see volumes.h. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "volumes.h"
#ifdef __linux__
#include "automount_sysfs.h"
#include "automount_uevent.h"
#endif

#include <gio/gio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <unistd.h>

#define UD_NAME "org.freedesktop.UDisks2"
#define UD_ROOT "/org/freedesktop/UDisks2"
#define UD_BLOCK UD_NAME ".Block"
#define UD_FILESYSTEM UD_NAME ".Filesystem"
#define UD_DRIVE UD_NAME ".Drive"

/* A burst of D-Bus signals (a stick appearing makes dozens) becomes one rebuild. */
#define REBUILD_DELAY_MS 40
/* Polkit may be waiting on a person, and mounting a large disk is slow. */
#define CALL_TIMEOUT_MS 300000

struct vol_monitor {
    GMainContext *context;
    GMainLoop *loop;
    GDBusObjectManager *manager; /* monitor thread only; NULL when UDisks2 is unreachable */
    uint64_t provider_generation;
    uint64_t next_incarnation;
    gboolean rebuild_pending;    /* monitor thread only */
    int wake_fd;

    GMutex lock;
    uint64_t ready_generation;
    uint64_t automatic_epoch;
    gboolean automatic_enabled;
    vol_record *records; /* the newest list */
    size_t count;
    int dirty; /* `records` has not been taken yet */
    GQueue results;
    size_t outstanding; /* protected by lock */
    gboolean retiring; /* monitor thread only */
};

typedef struct {
    vol_monitor *m;
    int unmount;
    gboolean automatic;
    uint64_t generation, incarnation, disk_sequence, epoch;
    char object[sizeof(((vol_record *)0)->object)];
    vol_result result;
    GList link;
} command;

static void wake(vol_monitor *m)
{
    uint64_t one = 1;
    ssize_t written = write(m->wake_fd, &one, sizeof one);
    (void)written; /* A full counter means a wake is already pending. */
}

/* Strings from the daemon should be UTF-8; anything else is dropped rather
 * than drawn as garbage. Cuts on a character boundary. */
static void copy_text(char *dst, size_t cap, const char *src)
{
    dst[0] = '\0';
    if (!src || !g_utf8_validate(src, -1, NULL))
        return;
    size_t n = strlen(src);
    if (n >= cap) {
        n = cap - 1;
        while (n > 0 && ((unsigned char)src[n] & 0xC0) == 0x80)
            n--;
    }
    memcpy(dst, src, n);
    dst[n] = '\0';
}

/* Paths are bytes, and a truncated one would name another place. */
static void copy_path(char *dst, size_t cap, const char *src)
{
    dst[0] = '\0';
    if (src && strlen(src) < cap)
        memcpy(dst, src, strlen(src) + 1);
}

static GDBusProxy *interface_of(GDBusObject *object, const char *name)
{
    GDBusInterface *found = g_dbus_object_get_interface(object, name);
    return found ? G_DBUS_PROXY(found) : NULL;
}

static GVariant *property(GDBusProxy *proxy, const char *name)
{
    return proxy ? g_dbus_proxy_get_cached_property(proxy, name) : NULL;
}

/* Reads a string, object path or byte-string property. */
static void text_property(GDBusProxy *proxy, const char *name, char *dst, size_t cap, int path)
{
    GVariant *value = property(proxy, name);
    if (!value)
        return;
    const char *text = NULL;
    if (g_variant_is_of_type(value, G_VARIANT_TYPE_STRING) || g_variant_is_of_type(value, G_VARIANT_TYPE_OBJECT_PATH))
        text = g_variant_get_string(value, NULL);
    else if (g_variant_is_of_type(value, G_VARIANT_TYPE_BYTESTRING))
        text = g_variant_get_bytestring(value);
    if (path)
        copy_path(dst, cap, text);
    else
        copy_text(dst, cap, text);
    g_variant_unref(value);
}

static uint8_t flag_property(GDBusProxy *proxy, const char *name)
{
    GVariant *value = property(proxy, name);
    if (!value)
        return 0;
    uint8_t flag = g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN) && g_variant_get_boolean(value);
    g_variant_unref(value);
    return flag;
}

static gboolean known_flag(GDBusProxy *proxy, const char *name)
{
    GVariant *value = property(proxy, name);
    gboolean known = value && g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN);
    if (value)
        g_variant_unref(value);
    return known;
}

static void fill_drive(vol_monitor *m, const char *drive_path, vol_record *r)
{
    if (!drive_path[0] || strcmp(drive_path, "/") == 0) {
        r->policy_flags_known = 0;
        return;
    }
    GDBusObject *drive = g_dbus_object_manager_get_object(m->manager, drive_path);
    if (!drive) {
        r->policy_flags_known = 0;
        return;
    }
    GDBusProxy *proxy = interface_of(drive, UD_DRIVE);
    text_property(proxy, "ConnectionBus", r->bus, sizeof r->bus, 0);
    text_property(proxy, "Media", r->media, sizeof r->media, 0);
    text_property(proxy, "WWN", r->hardware, sizeof r->hardware, 1);
    if (!r->hardware[0])
        text_property(proxy, "Serial", r->hardware, sizeof r->hardware, 1);
    r->removable = flag_property(proxy, "Removable");
    r->optical = flag_property(proxy, "Optical");
    r->policy_flags_known = r->policy_flags_known && known_flag(proxy, "Optical");
    if (proxy)
        g_object_unref(proxy);
    g_object_unref(drive);
}

/* Proxy lifetime evidence is local to this monitor. Never infer physical
 * reconnect from this token alone. Zero is reserved for unavailable evidence. */
static uint64_t incarnation(vol_monitor *m, GDBusObject *object)
{
    uint64_t *token = g_object_get_data(G_OBJECT(object), "rediwm-volume-incarnation");
    if (token)
        return *token;
    if (m->next_incarnation == UINT64_MAX)
        return 0;
    token = g_new(uint64_t, 1);
    *token = ++m->next_incarnation;
    g_object_set_data_full(G_OBJECT(object), "rediwm-volume-incarnation", token, g_free);
    return *token;
}

static gboolean fill_record(vol_monitor *m, GDBusObject *object, vol_record *r)
{
    GDBusProxy *filesystem = interface_of(object, UD_FILESYSTEM);
    GDBusProxy *block = interface_of(object, UD_BLOCK);
    gboolean usable = filesystem && block;
    const char *path = g_dbus_object_get_object_path(object);
    if (usable && strlen(path) >= sizeof r->object)
        usable = FALSE; /* Cannot be addressed later. */
    if (usable) {
        r->provider_generation = m->provider_generation;
        r->object_incarnation = incarnation(m, object);
        copy_path(r->object, sizeof r->object, path);
        text_property(block, "Device", r->device, sizeof r->device, 1);
        text_property(block, "PreferredDevice", r->preferred_device, sizeof r->preferred_device, 1);
        text_property(block, "IdUUID", r->uuid, sizeof r->uuid, 1);
        text_property(block, "IdLabel", r->label, sizeof r->label, 0);
        text_property(block, "HintName", r->hint_name, sizeof r->hint_name, 0);
        text_property(block, "IdType", r->fstype, sizeof r->fstype, 0);
        r->hint_ignore = flag_property(block, "HintIgnore");
        r->hint_system = flag_property(block, "HintSystem");
        r->policy_flags_known = known_flag(block, "HintIgnore") && known_flag(block, "HintSystem");
#ifdef __linux__
        GVariant *number = property(block, "DeviceNumber");
        if (number) {
            if (g_variant_is_of_type(number, G_VARIANT_TYPE_UINT64)) {
                uint64_t raw = g_variant_get_uint64(number);
                dev_t dev = (dev_t)raw;
                if (raw && (uint64_t)dev == raw)
                    r->disk_sequence = automount_disk_sequence(dev);
            }
            g_variant_unref(number);
        }
#endif
        GVariant *size = property(block, "Size");
        if (size) {
            if (g_variant_is_of_type(size, G_VARIANT_TYPE_UINT64))
                r->size = g_variant_get_uint64(size);
            g_variant_unref(size);
        }
        char drive[160] = "";
        text_property(block, "Drive", drive, sizeof drive, 1);
        fill_drive(m, drive, r);
        GVariant *mounts = property(filesystem, "MountPoints");
        if (mounts && g_variant_is_of_type(mounts, G_VARIANT_TYPE("aay"))) {
            gsize n = 0;
            const gchar **list = g_variant_get_bytestring_array(mounts, &n);
            r->mount_state = n == 0 ? 1 : 2;
            if (n > 0)
                copy_path(r->mount, sizeof r->mount, list[0]);
            g_free(list);
        }
        if (mounts)
            g_variant_unref(mounts);
    }
    if (filesystem)
        g_object_unref(filesystem);
    if (block)
        g_object_unref(block);
    return usable;
}

static int by_object(const void *a, const void *b)
{
    return strcmp(((const vol_record *)a)->object, ((const vol_record *)b)->object);
}

static void rebuild(vol_monitor *m)
{
    if (!m->manager)
        return;
    char *owner = g_dbus_object_manager_client_get_name_owner(G_DBUS_OBJECT_MANAGER_CLIENT(m->manager));
    if (!owner)
        return;
    g_free(owner);
    GList *objects = g_dbus_object_manager_get_objects(m->manager);
    size_t capacity = g_list_length(objects), n = 0;
    vol_record *records = capacity ? calloc(capacity, sizeof *records) : NULL;
    if (records) {
        for (GList *l = objects; l; l = l->next)
            if (fill_record(m, G_DBUS_OBJECT(l->data), &records[n]))
                n++;
        qsort(records, n, sizeof *records, by_object);
    }
    g_list_free_full(objects, g_object_unref);

    g_mutex_lock(&m->lock);
    if (m->ready_generation != m->provider_generation) {
        m->ready_generation = m->provider_generation;
        wake(m);
    }
    /* The records are zero-filled before each copy, so equal lists compare equal. */
    if (n != m->count || (n > 0 && memcmp(records, m->records, n * sizeof *records) != 0)) {
        free(m->records);
        m->records = n > 0 ? records : NULL;
        m->count = n;
        m->dirty = 1;
        records = n > 0 ? NULL : records;
        wake(m);
    }
    g_mutex_unlock(&m->lock);
    free(records);
}

static gboolean rebuild_later(gpointer data)
{
    vol_monitor *m = data;
    m->rebuild_pending = FALSE;
    rebuild(m);
    return G_SOURCE_REMOVE;
}

static void schedule(vol_monitor *m)
{
    if (m->rebuild_pending)
        return;
    m->rebuild_pending = TRUE;
    GSource *source = g_timeout_source_new(REBUILD_DELAY_MS);
    g_source_set_callback(source, rebuild_later, m, NULL);
    g_source_attach(source, m->context);
    g_source_unref(source);
}

static void on_owner(GObject *manager, GParamSpec *property_spec, gpointer data)
{
    (void)property_spec;
    vol_monitor *m = data;
    char *owner = g_dbus_object_manager_client_get_name_owner(G_DBUS_OBJECT_MANAGER_CLIENT(manager));
    if (m->provider_generation != UINT64_MAX)
        m->provider_generation++;
    /* An absent owner cannot authorize any request. Rebuild even when the
     * next provider exposes identical paths and properties. */
    if (!owner) {
        g_mutex_lock(&m->lock);
        m->ready_generation = 0;
        free(m->records);
        m->records = NULL;
        m->count = 0;
        m->dirty = 1;
        wake(m);
        g_mutex_unlock(&m->lock);
    }
    g_free(owner);
    schedule(m);
}

static void on_object(GDBusObjectManager *manager, GDBusObject *object, gpointer data)
{
    (void)manager;
    (void)object;
    schedule(data);
}

static void on_interface(GDBusObjectManager *manager, GDBusObject *object, GDBusInterface *iface, gpointer data)
{
    (void)manager;
    (void)object;
    (void)iface;
    schedule(data);
}

static void on_properties(GDBusObjectManagerClient *manager, GDBusObjectProxy *object, GDBusProxy *iface, GVariant *changed,
                          const gchar *const *invalidated, gpointer data)
{
    (void)manager;
    (void)object;
    (void)iface;
    (void)changed;
    (void)invalidated;
    schedule(data);
}

static void push_result(command *cmd, const vol_result *result)
{
    vol_monitor *m = cmd->m;
    cmd->result = *result;
    cmd->link.data = cmd;
    g_mutex_lock(&m->lock);
    g_queue_push_tail_link(&m->results, &cmd->link);
    gboolean done = --m->outstanding == 0 && m->retiring;
    wake(m);
    g_mutex_unlock(&m->lock);
    if (done)
        g_main_loop_quit(m->loop);
}

static void finish_command(GObject *source, GAsyncResult *res, gpointer data)
{
    command *cmd = data;
    GError *error = NULL;
    GVariant *reply = g_dbus_proxy_call_finish(G_DBUS_PROXY(source), res, &error);
    vol_result result;
    memset(&result, 0, sizeof result);
    result.unmount = cmd->unmount;
    copy_path(result.object, sizeof result.object, cmd->object);
    if (reply) {
        result.ok = 1;
        if (!cmd->unmount && g_variant_is_of_type(reply, G_VARIANT_TYPE("(s)"))) {
            const char *path = NULL;
            g_variant_get(reply, "(&s)", &path);
            copy_path(result.path, sizeof result.path, path);
        }
        g_variant_unref(reply);
    } else {
        char *name = g_dbus_error_get_remote_error(error);
        copy_text(result.code, sizeof result.code, name);
        g_free(name);
        g_error_free(error);
    }
    push_result(cmd, &result);
}

/* Kept separate from admission: automatic calls never permit a prompt. */
static GDBusCallFlags command_options(const command *cmd, GVariantBuilder *options)
{
    g_variant_builder_init(options, G_VARIANT_TYPE("a{sv}"));
    if (cmd->automatic) {
        g_variant_builder_add(options, "{sv}", "auth.no_user_interaction", g_variant_new_boolean(TRUE));
        return G_DBUS_CALL_FLAGS_NONE;
    }
    return G_DBUS_CALL_FLAGS_ALLOW_INTERACTIVE_AUTHORIZATION;
}

static gboolean automatic_current(vol_monitor *m, command *cmd, GDBusObject *object)
{
    if (m->retiring || !object || !cmd->generation || !cmd->incarnation ||
        cmd->generation != m->provider_generation || m->provider_generation == UINT64_MAX)
        return FALSE;
    char *owner = g_dbus_object_manager_client_get_name_owner(G_DBUS_OBJECT_MANAGER_CLIENT(m->manager));
    if (!owner)
        return FALSE;
    g_free(owner);
    vol_record record = {0};
    if (!fill_record(m, object, &record) || record.object_incarnation != cmd->incarnation ||
        !cmd->disk_sequence || record.disk_sequence != cmd->disk_sequence ||
        record.mount_state != 1 || record.mount[0] || !record.fstype[0] ||
        !record.policy_flags_known || record.hint_ignore || record.hint_system || record.optical)
        return FALSE;
    return !strcmp(record.bus, "usb") || !strcmp(record.bus, "sdio") ||
        !strcmp(record.media, "flash_sd") || !strcmp(record.media, "flash_sdhc") ||
        !strcmp(record.media, "flash_sdxc");
}

static gboolean run_command(gpointer data)
{
    command *cmd = data;
    vol_monitor *m = cmd->m;
    GDBusProxy *filesystem = NULL;
    GDBusObject *object = m->manager ? g_dbus_object_manager_get_object(m->manager, cmd->object) : NULL;
    if (object) {
        if (!cmd->automatic || automatic_current(m, cmd, object))
            filesystem = interface_of(object, UD_FILESYSTEM);
        g_object_unref(object);
    }
    if (!filesystem) {
        vol_result result;
        memset(&result, 0, sizeof result);
        result.unmount = cmd->unmount;
        copy_path(result.object, sizeof result.object, cmd->object);
        copy_text(result.code, sizeof result.code, cmd->automatic ? "rediwm.Error.StaleAutomaticMount" : "rediwm.Error.Gone");
        push_result(cmd, &result);
        return G_SOURCE_REMOVE;
    }
    GVariantBuilder options;
    GDBusCallFlags flags = command_options(cmd, &options);
    g_mutex_lock(&m->lock);
    if (cmd->automatic && (!m->automatic_enabled || cmd->epoch != m->automatic_epoch)) {
        g_mutex_unlock(&m->lock);
        g_object_unref(filesystem);
        g_variant_builder_clear(&options);
        vol_result result = {0};
        result.unmount = cmd->unmount;
        copy_path(result.object, sizeof result.object, cmd->object);
        copy_text(result.code, sizeof result.code, "rediwm.Error.StaleAutomaticMount");
        push_result(cmd, &result);
        return G_SOURCE_REMOVE;
    }
    g_dbus_proxy_call(filesystem, cmd->unmount ? "Unmount" : "Mount", g_variant_new("(a{sv})", &options),
                      flags, CALL_TIMEOUT_MS, NULL, finish_command, cmd);
    g_mutex_unlock(&m->lock);
    g_object_unref(filesystem); /* The call holds its own reference. */
    return G_SOURCE_REMOVE;
}

static gboolean quit_loop(gpointer data)
{
    vol_monitor *m = data;
    g_mutex_lock(&m->lock);
    m->retiring = TRUE;
    gboolean done = m->outstanding == 0;
    g_mutex_unlock(&m->lock);
    if (done)
        g_main_loop_quit(m->loop);
    return G_SOURCE_REMOVE;
}

/* GDBusProxy signal subscriptions release their weak references on their
 * subscription's thread-default context. An idle barrier below the default
 * priority runs after those queued destroy notifications. */
static gboolean subscriptions_drained(gpointer data)
{
    gboolean *done = data;
    *done = TRUE;
    return G_SOURCE_REMOVE;
}

static gpointer monitor_thread(gpointer data)
{
    vol_monitor *m = data;
    g_main_context_push_thread_default(m->context);

    GError *error = NULL;
    char *address = g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SYSTEM, NULL, &error);
    if (address) {
        GDBusConnection *connection = g_dbus_connection_new_for_address_sync(address,
            G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
            NULL, NULL, &error);
        g_free(address);
        if (connection) {
            /* Losing optional storage discovery must never terminate its host. */
            g_dbus_connection_set_exit_on_close(connection, FALSE);
            m->manager = g_dbus_object_manager_client_new_sync(connection, G_DBUS_OBJECT_MANAGER_CLIENT_FLAGS_NONE, UD_NAME,
                                                               UD_ROOT, NULL, NULL, NULL, NULL, &error);
            g_object_unref(connection);
        }
    }
    if (error)
        g_error_free(error);
    if (m->manager) {
        m->provider_generation = 1;
        g_signal_connect(m->manager, "notify::name-owner", G_CALLBACK(on_owner), m);
        g_signal_connect(m->manager, "object-added", G_CALLBACK(on_object), m);
        g_signal_connect(m->manager, "object-removed", G_CALLBACK(on_object), m);
        g_signal_connect(m->manager, "interface-added", G_CALLBACK(on_interface), m);
        g_signal_connect(m->manager, "interface-removed", G_CALLBACK(on_interface), m);
        g_signal_connect(m->manager, "interface-proxy-properties-changed", G_CALLBACK(on_properties), m);
        rebuild(m);
    }
    /* Runs even without UDisks2, so mount requests are answered and a stop
     * request always has a loop to end. */
    g_main_loop_run(m->loop);

    g_clear_object(&m->manager);
    /* Disposing the object manager unsubscribes its GDBusProxy signals.
     * The GDestroyNotify callbacks can still be queued on this context.
     * Do not destroy the context until a lower-priority idle has run.
     * This is GLib's documented signal-unsubscription cleanup barrier. */
    gboolean subscriptions_done = FALSE;
    GSource *barrier = g_idle_source_new();
    g_source_set_priority(barrier, G_PRIORITY_LOW);
    g_source_set_callback(barrier, subscriptions_drained, &subscriptions_done, NULL);
    g_source_attach(barrier, m->context);
    g_source_unref(barrier);
    while (!subscriptions_done)
        g_main_context_iteration(m->context, TRUE);
    g_main_context_pop_thread_default(m->context);
    g_main_loop_unref(m->loop);
    g_main_context_unref(m->context);
    free(m->records);
    for (GList *link; (link = g_queue_pop_head_link(&m->results));)
        free(link->data);
    g_mutex_clear(&m->lock);
    close(m->wake_fd);
    free(m);
    return NULL;
}

vol_monitor *vol_start(void)
{
    vol_monitor *m = calloc(1, sizeof *m);
    if (!m)
        return NULL;
    m->wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (m->wake_fd < 0) {
        free(m);
        return NULL;
    }
    g_mutex_init(&m->lock);
    g_queue_init(&m->results);
    m->context = g_main_context_new();
    m->loop = g_main_loop_new(m->context, FALSE);
    GThread *thread = g_thread_try_new("rediwm-volumes", monitor_thread, m, NULL);
    if (!thread) {
        g_main_loop_unref(m->loop);
        g_main_context_unref(m->context);
        g_mutex_clear(&m->lock);
        close(m->wake_fd);
        free(m);
        return NULL;
    }
    g_thread_unref(thread); /* Never joined. */
    return m;
}

int vol_wake_fd(const vol_monitor *m)
{
    return m->wake_fd;
}

void vol_clear_wake(vol_monitor *m)
{
    uint64_t count;
    ssize_t got = read(m->wake_fd, &count, sizeof count);
    (void)got; /* EAGAIN: nothing was pending. */
}

int vol_take(vol_monitor *m, vol_record **out, size_t *count)
{
    int changed = 0;
    *out = NULL;
    *count = 0;
    g_mutex_lock(&m->lock);
    if (m->dirty) {
        changed = 1;
        m->dirty = 0;
        *count = m->count;
        if (m->count > 0) {
            *out = malloc(m->count * sizeof **out);
            if (*out)
                memcpy(*out, m->records, m->count * sizeof **out);
            else
                *count = 0;
        }
    }
    g_mutex_unlock(&m->lock);
    return changed;
}

static int submit(vol_monitor *m, const char *object, int unmount, uint64_t generation, uint64_t token, uint64_t disk_sequence)
{
    if (!object || strlen(object) >= sizeof(((command *)0)->object) || !g_variant_is_object_path(object))
        return 0;
    command *cmd = calloc(1, sizeof *cmd);
    if (!cmd)
        return 0;
    cmd->m = m;
    cmd->unmount = unmount;
    cmd->automatic = generation != 0;
    cmd->generation = generation;
    cmd->incarnation = token;
    cmd->disk_sequence = disk_sequence;
    copy_path(cmd->object, sizeof cmd->object, object);
    g_mutex_lock(&m->lock);
    if (cmd->automatic && !m->automatic_enabled) {
        g_mutex_unlock(&m->lock);
        free(cmd);
        return 0;
    }
    cmd->epoch = m->automatic_epoch;
    m->outstanding++;
    g_mutex_unlock(&m->lock);
    GSource *source = g_idle_source_new();
    g_source_set_priority(source, G_PRIORITY_DEFAULT);
    g_source_set_callback(source, run_command, cmd, NULL);
    g_source_attach(source, m->context);
    g_source_unref(source);
    return 1;
}

int vol_try_mount(vol_monitor *m, const char *object)
{
    return submit(m, object, 0, 0, 0, 0);
}

int vol_try_unmount(vol_monitor *m, const char *object)
{
    return submit(m, object, 1, 0, 0, 0);
}

int vol_try_auto_mount(vol_monitor *m, const char *object, uint64_t generation, uint64_t token, uint64_t disk_sequence)
{
    if (!generation || !token || !disk_sequence) return 0;
    return submit(m, object, 0, generation, token, disk_sequence);
}

int vol_next_result(vol_monitor *m, vol_result *out)
{
    g_mutex_lock(&m->lock);
    GList *link = g_queue_pop_head_link(&m->results);
    g_mutex_unlock(&m->lock);
    if (!link)
        return 0;
    command *next = link->data;
    *out = next->result;
    free(next);
    return 1;
}

void vol_stop(vol_monitor *m)
{
    /* Invoke could run inline before the new monitor enters its loop. */
    GSource *source = g_idle_source_new();
    g_source_set_priority(source, G_PRIORITY_HIGH);
    g_source_set_callback(source, quit_loop, m, NULL);
    g_source_attach(source, m->context);
    g_source_unref(source);
}

/* Bind before sampling the baseline, so events during setup are queued. */
int vol_attachment_open(uint64_t *baseline)
{
    *baseline = 0;
#ifdef __linux__
    int fd = automount_uevent_open();
    if (fd < 0) return -1;
    int dir = open("/sys/kernel", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir >= 0) {
        *baseline = automount_read_number(dir, "uevent_seqnum");
        close(dir);
    }
    if (!*baseline) { close(fd); return -1; }
    return fd;
#else
    return -1;
#endif
}

int vol_attachment_next(int fd, uint64_t *sequence, uint64_t *disk, int *added)
{
#ifdef __linux__
    automount_event event = {0};
    int status = automount_uevent_next(fd, &event);
    if (status == 1) {
        *sequence = event.sequence;
        *disk = event.disk_sequence;
        *added = event.added;
    }
    return status;
#else
    (void)fd;
    (void)sequence;
    (void)disk;
    (void)added;
    return -1;
#endif
}

uint64_t vol_ready_generation(vol_monitor *m)
{
    g_mutex_lock(&m->lock);
    uint64_t generation = m->ready_generation;
    g_mutex_unlock(&m->lock);
    return generation;
}

void vol_set_automatic(vol_monitor *m, int enabled)
{
    g_mutex_lock(&m->lock);
    m->automatic_epoch++;
    m->automatic_enabled = enabled != 0;
    g_mutex_unlock(&m->lock);
}
