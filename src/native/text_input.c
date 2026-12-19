// A child text-input endpoint is a client of the parent input method.
// Give the currently focused field its own parent proxy. Destroy that
// proxy on a switch so an old reply cannot reach a different field.
#define _POSIX_C_SOURCE 200809L
#include <stdlib.h>
#include <string.h>
#include "seat.h"
#include "text-input-client.h"
#include "text-input-server.h"

struct field {
  char *text;
  int32_t cursor, anchor;
  uint32_t hints, purpose, cause;
  struct rediwm_snap rect;
  bool content, rectangle;
};

struct text_input {
  struct seat *seat;
  struct wl_list link;
  struct wl_resource *resource;
  struct surface *entered;
  struct zwp_text_input_v3 *parent;
  struct field pending, current;
  enum { UNCHANGED, ENABLE, DISABLE } change;
  uint64_t enabled;
  uint32_t commits, parent_commits;
  int32_t x, y;
  bool inside;
};

static void reset(struct field *field) {
  free(field->text);
  *field = (struct field){0};
}

static void publish(struct text_input *input, bool initial) {
  struct zwp_text_input_v3 *parent = input->parent;
  struct field *field = &input->current;
  if (initial) zwp_text_input_v3_enable(parent);
  if (field->text) zwp_text_input_v3_set_surrounding_text(parent, field->text, field->cursor, field->anchor);
  if (field->content) zwp_text_input_v3_set_content_type(parent, field->hints, field->purpose);
  if (field->cause) zwp_text_input_v3_set_text_change_cause(parent, field->cause);
  field->cause = 0;
  input->x = input->entered->visual.box.x;
  input->y = input->entered->visual.box.y;
  if (field->rectangle)
    zwp_text_input_v3_set_cursor_rectangle(parent,
        rediwm_node_coordinate((int64_t)input->x + field->rect.x),
        rediwm_node_coordinate((int64_t)input->y + field->rect.y), field->rect.width, field->rect.height);
  zwp_text_input_v3_commit(parent);
  input->parent_commits++;
  nested_flush(input->seat->server);
}

static void enter(void *data, struct zwp_text_input_v3 *parent, struct wl_surface *window) {
  struct text_input *input = data;
  input->inside = true;
  publish(input, true);
}

static void leave(void *data, struct zwp_text_input_v3 *parent, struct wl_surface *window) {
  struct text_input *input = data;
  if (!input->inside) return;
  input->inside = false;
  zwp_text_input_v3_disable(parent);
  zwp_text_input_v3_commit(parent);
  input->parent_commits++;
  if (input->seat->server->publish) nested_flush(input->seat->server);
}

static void preedit(void *data, struct zwp_text_input_v3 *parent, const char *text, int32_t begin, int32_t end) {
  struct text_input *input = data;
  if (input->inside) zwp_text_input_v3_send_preedit_string(input->resource, text, begin, end);
}

static void commit_string(void *data, struct zwp_text_input_v3 *parent, const char *text) {
  struct text_input *input = data;
  if (input->inside) zwp_text_input_v3_send_commit_string(input->resource, text);
}

static void delete_text(void *data, struct zwp_text_input_v3 *parent, uint32_t before, uint32_t after) {
  struct text_input *input = data;
  if (input->inside) zwp_text_input_v3_send_delete_surrounding_text(input->resource, before, after);
}

static void done(void *data, struct zwp_text_input_v3 *parent, uint32_t serial) {
  struct text_input *input = data;
  if (!input->inside) return;
  // The two commit counts differ after focus recovery or a compositor
  // caret move. Preserve whether the reply matches the latest commit.
  uint32_t lag = input->parent_commits - serial;
  zwp_text_input_v3_send_done(input->resource, input->commits - lag);
}

static void deactivate(struct text_relay *relay) {
  struct text_input *input = relay->active;
  if (!input) return;
  leave(input, input->parent, NULL);
  zwp_text_input_v3_destroy(input->parent);
  input->parent = NULL;
  input->parent_commits = 0;
  relay->active = NULL;
  if (input->seat->server->publish) nested_flush(input->seat->server);
}

static void sync_fields(struct seat *seat, struct text_input *changed) {
  static const struct zwp_text_input_v3_listener events = {
    .enter = enter, .leave = leave, .preedit_string = preedit, .commit_string = commit_string,
    .delete_surrounding_text = delete_text, .done = done};
  struct text_relay *relay = &seat->text;
  struct text_input *input, *best = NULL;
  wl_list_for_each(input, &relay->inputs, link) {
    struct surface *target = seat->server->locker ? NULL : seat->focus;
    if (target && (!target->base || wl_resource_get_client(target->base) != wl_resource_get_client(input->resource)))
      target = NULL;
    if (input->entered != target) {
      if (relay->active == input) deactivate(relay);
      if (input->entered && input->entered->base)
        zwp_text_input_v3_send_leave(input->resource, input->entered->base);
      input->entered = target;
      if (target) zwp_text_input_v3_send_enter(input->resource, target->base);
    }
    if (target && input->enabled && (!best || input->enabled > best->enabled)) best = input;
  }
  if (relay->active != best) deactivate(relay);
  if (!best || !seat->parent) return;
  if (!best->parent) {
    best->parent = zwp_text_input_manager_v3_get_text_input(relay->manager, seat->parent);
    if (!best->parent) return wl_resource_post_no_memory(best->resource);
    relay->active = best;
    zwp_text_input_v3_add_listener(best->parent, &events, best);
    nested_flush(seat->server);
  } else if (best->inside && (best == changed || (best->current.rectangle &&
             (best->x != best->entered->visual.box.x || best->y != best->entered->visual.box.y)))) {
    publish(best, false);
  }
}

void text_sync(struct seat *seat) {
  if (seat->server->publish && seat->text.manager) sync_fields(seat, NULL);
}

static void enable(struct wl_client *client, struct wl_resource *resource) {
  struct text_input *input = wl_resource_get_user_data(resource);
  reset(&input->pending);
  input->change = ENABLE;
}

static void disable(struct wl_client *client, struct wl_resource *resource) {
  struct text_input *input = wl_resource_get_user_data(resource);
  reset(&input->pending);
  input->change = DISABLE;
}

static void surrounding(struct wl_client *client, struct wl_resource *resource,
                        const char *text, int32_t cursor, int32_t anchor) {
  enum { MAX_SURROUNDING = 4000 };
  size_t length = strlen(text);
  if (length > MAX_SURROUNDING || cursor < 0 || anchor < 0 ||
      (size_t)cursor > length || (size_t)anchor > length) return;
  struct text_input *input = wl_resource_get_user_data(resource);
  free(input->pending.text);
  input->pending.text = strdup(text);
  if (!input->pending.text) return wl_client_post_no_memory(client);
  input->pending.cursor = cursor;
  input->pending.anchor = anchor;
}

static void cause(struct wl_client *client, struct wl_resource *resource, uint32_t value) {
  struct text_input *input = wl_resource_get_user_data(resource);
  input->pending.cause = value;
}

static void content(struct wl_client *client, struct wl_resource *resource, uint32_t hints, uint32_t purpose) {
  struct text_input *input = wl_resource_get_user_data(resource);
  input->pending.content = true;
  input->pending.hints = hints;
  input->pending.purpose = purpose;
}

static void rectangle(struct wl_client *client, struct wl_resource *resource,
                      int32_t x, int32_t y, int32_t width, int32_t height) {
  struct text_input *input = wl_resource_get_user_data(resource);
  input->pending.rectangle = true;
  input->pending.rect = (struct rediwm_snap){x, y, width, height};
}

static void commit(struct wl_client *client, struct wl_resource *resource) {
  struct text_input *input = wl_resource_get_user_data(resource);
  struct field *field = &input->current, *pending = &input->pending;
  input->commits++;
  if (input->change == DISABLE || (input->change == ENABLE && !input->enabled)) reset(field);
  if (input->change == ENABLE) input->enabled = ++input->seat->text.order;
  if (input->change == DISABLE) input->enabled = 0;
  input->change = UNCHANGED;
  if (pending->text) {
    free(field->text);
    field->text = pending->text;
    pending->text = NULL;
    field->cursor = pending->cursor;
    field->anchor = pending->anchor;
  }
  if (pending->content) {
    field->content = true;
    field->hints = pending->hints;
    field->purpose = pending->purpose;
  }
  if (pending->rectangle) {
    field->rectangle = true;
    field->rect = pending->rect;
  }
  field->cause = pending->cause;
  reset(pending);
  sync_fields(input->seat, input);
}

static void gone(struct wl_resource *resource) {
  struct text_input *input = wl_resource_get_user_data(resource);
  struct seat *seat = input->seat;
  if (seat->text.active == input) deactivate(&seat->text);
  wl_list_remove(&input->link);
  reset(&input->pending);
  reset(&input->current);
  free(input);
  text_sync(seat);
}

static void get_input(struct wl_client *client, struct wl_resource *manager, uint32_t id, struct wl_resource *binding) {
  static const struct zwp_text_input_v3_interface requests = {
    .destroy = destroy_request, .enable = enable, .disable = disable, .commit = commit,
    .set_surrounding_text = surrounding, .set_text_change_cause = cause,
    .set_content_type = content, .set_cursor_rectangle = rectangle};
  struct text_input *input = calloc(1, sizeof *input);
  if (!input) return wl_client_post_no_memory(client);
  input->seat = wl_resource_get_user_data(binding);
  input->resource = create_resource(client, id, &zwp_text_input_v3_interface, &requests, input, gone);
  if (!input->resource) return free(input);
  wl_list_insert(&input->seat->text.inputs, &input->link);
  text_sync(input->seat);
}

static void bind_manager(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct zwp_text_input_manager_v3_interface requests = {
    .destroy = destroy_request, .get_text_input = get_input};
  create_resource(client, id, &zwp_text_input_manager_v3_interface, &requests, data, NULL);
}

void text_bind_parent(struct seat *seat, struct wl_registry *registry, uint32_t name) {
  struct text_relay *relay = &seat->text;
  if (relay->manager) return;
  relay->manager = wl_registry_bind(registry, name, &zwp_text_input_manager_v3_interface, 1);
  if (!relay->manager) return;
  if (!wl_global_create(seat->server->display, &zwp_text_input_manager_v3_interface, 1, seat, bind_manager)) {
    seat->server->failed = 1;
    wl_display_terminate(seat->server->display);
  }
}

void text_finish(struct seat *seat) {
  deactivate(&seat->text);
  if (seat->text.manager) zwp_text_input_manager_v3_destroy(seat->text.manager);
}
