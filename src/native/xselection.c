// UTF-8 clipboard and PRIMARY for the private rootless X server. Ownership
// changes carry no payload. Convert only on a focused recipient's request.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <xcb/xfixes.h>
#include "desktop.h"
#include "seat.h"
#include "xselection.h"

enum { TRANSFER_TIMEOUT_MS = 5000, ATOM_BYTES = 4 };

struct xselection {
  struct xselections *bridge;
  struct clipboard *clipboard;
  struct data_source foreign;
  xcb_atom_t selection;
  xcb_window_t owner, requestor;
  xcb_timestamp_t timestamp;
  xcb_selection_request_event_t request;
  enum { IDLE, TARGETS, FROM_X, INCREMENTAL, WRITING, TO_X } stage;
  struct wl_event_source *watch, *timeout;
  int fd;
  struct wl_array bytes;
  size_t offset;
  bool reflecting;
};

struct xselections {
  struct server *server;
  xcb_connection_t *connection;
  xcb_window_t root, window;
  xcb_atom_t targets, utf8, text, incremental, timestamp;
  uint8_t notify;
  size_t limit;
  struct xselection regular, primary;
};

static char *types[] = {"text/plain;charset=utf-8", "UTF8_STRING", "text/plain"};

static struct xselection *lookup(struct xselections *bridge, xcb_atom_t selection) {
  if (selection == bridge->regular.selection) return &bridge->regular;
  if (selection == bridge->primary.selection) return &bridge->primary;
  return NULL;
}

static bool focused(struct xselection *channel) {
  struct server *server = channel->bridge->server;
  return !server->locker && server->xwayland && channel->clipboard->focus == server->xwayland;
}

static void reply(struct xselections *bridge, const xcb_selection_request_event_t *request, bool success) {
  const xcb_selection_notify_event_t event = {
    .response_type = XCB_SELECTION_NOTIFY, .time = request->time, .requestor = request->requestor,
    .selection = request->selection, .target = request->target, .property = success ? request->property : XCB_NONE};
  // SendEvent consumes a full wire event, including protocol padding.
  xcb_generic_event_t wire = {0};
  memcpy(&wire, &event, sizeof event);
  xcb_send_event(bridge->connection, false, request->requestor, 0, (const char *)&wire);
  xcb_flush(bridge->connection);
}

static void finish(struct xselection *channel, bool success) {
  if (channel->stage == TO_X) reply(channel->bridge, &channel->request, success);
  channel->stage = IDLE;
  if (channel->requestor) {
    xcb_destroy_window(channel->bridge->connection, channel->requestor);
    xcb_flush(channel->bridge->connection);
    channel->requestor = 0;
  }
  if (channel->watch) wl_event_source_remove(channel->watch);
  if (channel->timeout) wl_event_source_remove(channel->timeout);
  channel->watch = channel->timeout = NULL;
  if (channel->fd >= 0) close(channel->fd);
  channel->fd = -1;
  wl_array_release(&channel->bytes);
  wl_array_init(&channel->bytes);
  channel->offset = 0;
}

static int expired(void *data) {
  finish(data, false);
  return 0;
}

static bool begin(struct xselection *channel, int fd) {
  struct wl_event_loop *loop = wl_display_get_event_loop(channel->bridge->server->display);
  channel->fd = fd;
  channel->timeout = wl_event_loop_add_timer(loop, expired, channel);
  if (!channel->timeout || wl_event_source_timer_update(channel->timeout, TRANSFER_TIMEOUT_MS) < 0) return false;
  if (fd < 0) return true;
  int flags = fcntl(fd, F_GETFL);
  return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

static bool append(struct xselection *channel, const void *data, size_t length) {
  if (length > channel->bridge->limit - channel->bytes.size) return false;
  if (!length) return true;
  unsigned char *target = wl_array_add(&channel->bytes, length);
  if (!target) return false;
  memcpy(target, data, length);
  return true;
}

// A Wayland sender writes into a pipe. Drain it without blocking the WM
// and send SelectionNotify only after the complete property is available.
static int read_pipe(int fd, uint32_t mask, void *data) {
  struct xselection *channel = data;
  unsigned char bytes[16384];
  while (focused(channel)) {
    ssize_t count = read(fd, bytes, sizeof bytes);
    if (count < 0 && errno == EINTR) continue;
    if (count < 0 && errno == EAGAIN) return 0;
    if (count < 0 || !append(channel, bytes, count)) break;
    if (count) continue;
    const xcb_selection_request_event_t *request = &channel->request;
    xcb_change_property(channel->bridge->connection, XCB_PROP_MODE_REPLACE, request->requestor,
                        request->property, request->target, 8, channel->bytes.size, channel->bytes.data);
    finish(channel, true);
    return 0;
  }
  finish(channel, false);
  return 0;
}

static const char *text_type(struct data_source *source) {
  if (source) for (unsigned i = 0; i < sizeof types / sizeof types[0]; i++)
    if (source_advertised(source, types[i])) return types[i];
  return NULL;
}

static void request_from_x(struct xselections *bridge, xcb_selection_request_event_t request) {
  struct xselection *channel = lookup(bridge, request.selection);
  if (!channel || request.owner != bridge->window) return;
  if (!request.property) request.property = request.target;
  struct data_source *source = channel->clipboard->source;
  const char *mime = text_type(source);
  if (!mime || source == &channel->foreign || bridge->server->locker) return reply(bridge, &request, false);
  if (request.target == bridge->targets) {
    xcb_atom_t targets[] = {bridge->targets, bridge->timestamp, bridge->utf8, bridge->text};
    xcb_change_property(bridge->connection, XCB_PROP_MODE_REPLACE, request.requestor, request.property,
                        XCB_ATOM_ATOM, 32, sizeof targets / sizeof targets[0], targets);
    return reply(bridge, &request, true);
  }
  if (request.target == bridge->timestamp) {
    xcb_change_property(bridge->connection, XCB_PROP_MODE_REPLACE, request.requestor, request.property,
                        XCB_ATOM_INTEGER, 32, 1, &channel->timestamp);
    return reply(bridge, &request, true);
  }
  if (!focused(channel) || channel->stage != IDLE ||
      (request.target != bridge->utf8 && request.target != bridge->text)) return reply(bridge, &request, false);
  int pipes[2];
  if (pipe2(pipes, O_CLOEXEC) < 0) return reply(bridge, &request, false);
  channel->request = request;
  channel->stage = TO_X;
  if (begin(channel, pipes[0])) {
    struct wl_event_loop *loop = wl_display_get_event_loop(bridge->server->display);
    channel->watch = wl_event_loop_add_fd(loop, pipes[0], WL_EVENT_READABLE, read_pipe, channel);
  }
  if (!channel->watch) {
    close(pipes[1]);
    return finish(channel, false);
  }
  source_send(source, mime, pipes[1]);
}

// Use a new requestor for each conversion. A delayed response from a
// previous X owner cannot be mistaken for a response to a newer paste.
static void convert(struct xselection *channel, int fd) {
  struct xselections *bridge = channel->bridge;
  if (!begin(channel, fd)) return finish(channel, false);
  channel->stage = fd < 0 ? TARGETS : FROM_X;
  channel->requestor = xcb_generate_id(bridge->connection);
  uint32_t events = XCB_EVENT_MASK_PROPERTY_CHANGE;
  xcb_create_window(bridge->connection, XCB_COPY_FROM_PARENT, channel->requestor, bridge->root,
                    0, 0, 1, 1, 0, XCB_WINDOW_CLASS_INPUT_ONLY, XCB_COPY_FROM_PARENT,
                    XCB_CW_EVENT_MASK, &events);
  xcb_convert_selection(bridge->connection, channel->requestor, channel->selection,
                        fd < 0 ? bridge->targets : bridge->utf8, channel->selection, XCB_CURRENT_TIME);
  xcb_flush(bridge->connection);
}

static void receive(struct data_source *source, int fd) {
  struct xselection *channel = wl_container_of(source, channel, foreign);
  if (!channel->owner || channel->stage != IDLE || channel->bridge->server->locker) return (void)close(fd);
  convert(channel, fd);
}

static int write_pipe(int fd, uint32_t mask, void *data) {
  struct xselection *channel = data;
  while (channel->offset < channel->bytes.size) {
    ssize_t written = write(fd, (char *)channel->bytes.data + channel->offset, channel->bytes.size - channel->offset);
    if (written < 0 && errno == EINTR) continue;
    if (written < 0 && errno == EAGAIN) return 0;
    if (written <= 0) break;
    channel->offset += written;
  }
  finish(channel, channel->offset == channel->bytes.size);
  return 0;
}

// Only read X properties while dispatching the X socket. The XCB loop
// drains any other events that a property reply queued internally.
static void property(struct xselection *channel) {
  struct xselections *bridge = channel->bridge;
  xcb_get_property_cookie_t cookie = xcb_get_property(bridge->connection, true, channel->requestor,
      channel->selection, XCB_GET_PROPERTY_TYPE_ANY, 0, bridge->limit / ATOM_BYTES);
  xcb_get_property_reply_t *value = xcb_get_property_reply(bridge->connection, cookie, NULL);
  if (!value || value->bytes_after || bridge->server->locker) goto failed;
  size_t length = xcb_get_property_value_length(value);
  void *bytes = xcb_get_property_value(value);
  if (channel->stage == TARGETS) {
    if (value->type != XCB_ATOM_ATOM || value->format != 32) goto failed;
    xcb_atom_t *atoms = bytes;
    bool supported = false;
    for (size_t i = 0; i < length / sizeof *atoms; i++) supported |= atoms[i] == bridge->utf8;
    free(value);
    finish(channel, true);
    if (supported) clipboard_replace(channel->clipboard, &channel->foreign);
    return;
  }
  if (value->type == bridge->incremental && channel->stage == FROM_X) {
    channel->stage = INCREMENTAL;
    free(value);
    return;
  }
  if (value->type != bridge->utf8 || value->format != 8 || !append(channel, bytes, length)) goto failed;
  free(value);
  if (channel->stage == INCREMENTAL && length) return;
  channel->stage = WRITING;
  channel->watch = wl_event_loop_add_fd(wl_display_get_event_loop(bridge->server->display),
      channel->fd, WL_EVENT_WRITABLE, write_pipe, channel);
  if (!channel->watch) finish(channel, false);
  return;
failed:
  free(value);
  finish(channel, false);
}

static void own(struct xselection *channel, bool active) {
  struct xselections *bridge = channel->bridge;
  xcb_set_selection_owner(bridge->connection, active ? bridge->window : XCB_NONE, channel->selection, XCB_CURRENT_TIME);
  xcb_flush(bridge->connection);
}

static void changed(struct clipboard *clipboard) {
  struct xselection *channel = clipboard->bridge;
  finish(channel, false);
  if (channel->reflecting || clipboard->source == &channel->foreign) return;
  channel->owner = XCB_NONE;
  own(channel, text_type(clipboard->source) != NULL);
}

static void focus_changed(struct clipboard *clipboard) {
  struct xselection *channel = clipboard->bridge;
  if (channel->stage != TARGETS || channel->bridge->server->locker) finish(channel, false);
}

static void ownership(struct xselections *bridge, xcb_xfixes_selection_notify_event_t *event) {
  struct xselection *channel = lookup(bridge, event->selection);
  if (!channel || event->window != bridge->window) return;
  if (event->owner == bridge->window) {
    channel->timestamp = event->selection_timestamp;
    return;
  }
  finish(channel, false);
  if (channel->clipboard->source == &channel->foreign) {
    channel->reflecting = true;
    clipboard_replace(channel->clipboard, NULL);
    channel->reflecting = false;
  }
  if (!event->owner) return;
  if (!focused(channel)) {
    if (text_type(channel->clipboard->source)) own(channel, true);
    return;
  }
  channel->owner = event->owner;
  channel->timestamp = event->selection_timestamp;
  convert(channel, -1);
}

void xselections_event(struct xselections *bridge, xcb_generic_event_t *raw) {
  if (!bridge) return;
  if (raw->response_type == bridge->notify) return ownership(bridge, (void *)raw);
  switch (raw->response_type & 0x7f) {
    case XCB_SELECTION_REQUEST:
      request_from_x(bridge, *(xcb_selection_request_event_t *)raw);
      break;
    case XCB_SELECTION_NOTIFY: {
      xcb_selection_notify_event_t *event = (void *)raw;
      struct xselection *channel = lookup(bridge, event->selection);
      if (!channel || channel->requestor != event->requestor ||
          (channel->stage != TARGETS && channel->stage != FROM_X)) return;
      if (event->property != channel->selection) return finish(channel, false);
      property(channel);
      break;
    }
    case XCB_PROPERTY_NOTIFY: {
      xcb_property_notify_event_t *event = (void *)raw;
      struct xselection *channel = lookup(bridge, event->atom);
      if (channel && channel->stage == INCREMENTAL && channel->requestor == event->window &&
          event->state == XCB_PROPERTY_NEW_VALUE) property(channel);
      break;
    }
  }
}

static void connect_channel(struct xselections *bridge, struct xselection *channel, struct clipboard *clipboard,
                            xcb_atom_t selection) {
  channel->bridge = bridge;
  channel->selection = selection;
  channel->clipboard = clipboard;
  channel->fd = -1;
  channel->foreign = (struct data_source){.clipboard = clipboard, .receive = receive,
      .types = {.size = sizeof types, .data = types}};
  clipboard->bridge = channel;
  clipboard->changed = changed;
  clipboard->focus_changed = focus_changed;
  xcb_xfixes_select_selection_input(bridge->connection, bridge->window, selection,
      XCB_XFIXES_SELECTION_EVENT_MASK_SET_SELECTION_OWNER | XCB_XFIXES_SELECTION_EVENT_MASK_SELECTION_WINDOW_DESTROY |
      XCB_XFIXES_SELECTION_EVENT_MASK_SELECTION_CLIENT_CLOSE);
  if (clipboard->source) changed(clipboard);
}

void xselections_finish(struct xselections *bridge) {
  if (!bridge) return;
  struct xselection *channels[] = {&bridge->regular, &bridge->primary};
  for (unsigned i = 0; i < sizeof channels / sizeof channels[0]; i++) {
    struct xselection *channel = channels[i];
    finish(channel, false);
    struct clipboard *clipboard = channel->clipboard;
    clipboard->changed = clipboard->focus_changed = NULL;
    clipboard->bridge = NULL;
    if (clipboard->source == &channel->foreign) clipboard_replace(clipboard, NULL);
  }
  free(bridge);
}

struct xselections *xselections_start(struct server *server, xcb_connection_t *connection,
                                      xcb_window_t root, xcb_window_t window) {
  const xcb_query_extension_reply_t *extension = xcb_get_extension_data(connection, &xcb_xfixes_id);
  if (!extension || !extension->present) return NULL;
  xcb_xfixes_query_version_reply_t *version =
      xcb_xfixes_query_version_reply(connection, xcb_xfixes_query_version(connection, 2, 0), NULL);
  if (!version) return NULL;
  free(version);
  struct xselections *bridge = calloc(1, sizeof *bridge);
  if (!bridge) return NULL;
  bridge->server = server;
  bridge->connection = connection;
  bridge->root = root;
  bridge->window = window;
  bridge->notify = extension->first_event + XCB_XFIXES_SELECTION_NOTIFY;
  bridge->limit = server->desktop_input->clipboard_limit;
  size_t maximum = (size_t)xcb_get_maximum_request_length(connection) * ATOM_BYTES;
  if (maximum <= sizeof(xcb_change_property_request_t) + ATOM_BYTES) goto fail;
  maximum -= sizeof(xcb_change_property_request_t) + ATOM_BYTES;
  if (bridge->limit > maximum) bridge->limit = maximum;
  bridge->targets = xwm_atom(connection, "TARGETS");
  bridge->utf8 = xwm_atom(connection, "UTF8_STRING");
  bridge->text = xwm_atom(connection, "text/plain;charset=utf-8");
  bridge->timestamp = xwm_atom(connection, "TIMESTAMP");
  bridge->incremental = xwm_atom(connection, "INCR");
  xcb_atom_t clipboard = xwm_atom(connection, "CLIPBOARD");
  if (!bridge->targets || !bridge->utf8 || !bridge->text || !bridge->timestamp || !bridge->incremental || !clipboard)
    goto fail;
  connect_channel(bridge, &bridge->regular, &server->seat->clipboard, clipboard);
  connect_channel(bridge, &bridge->primary, &server->seat->primary, XCB_ATOM_PRIMARY);
  return bridge;
fail:
  free(bridge);
  return NULL;
}
