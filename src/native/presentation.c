// Presentation feedback follows a specific submission, independently of
// frame callbacks. A feedback can outlive both the manager and the buffer.
#include <stdlib.h>
#include "server.h"
#include "presentation-protocol-server.h"

extern uint64_t frame_time_ns(void);

struct feedback {
  struct wl_resource *resource;
  struct wl_listener surface_destroy;
  struct wl_list samples;
};

// Several parent submissions can carry the same child update. Only retire
// its feedback once one presents, or every submission carrying it is lost.
struct sample {
  struct wl_list submission, update;
  struct feedback *feedback;
  unsigned head;
};

static void drop_sample(struct sample *sample) {
  wl_list_remove(&sample->submission);
  wl_list_remove(&sample->update);
  free(sample);
}

static void gone(struct wl_resource *resource) {
  struct feedback *feedback = wl_resource_get_user_data(resource);
  struct sample *sample, *next;
  wl_list_for_each_safe(sample, next, &feedback->samples, update) drop_sample(sample);
  wl_list_remove(&feedback->surface_destroy.link);
  wl_list_remove(wl_resource_get_link(resource));
  free(feedback);
}

static void surface_destroyed(struct wl_listener *listener, void *data) {
  struct feedback *feedback = wl_container_of(listener, feedback, surface_destroy);
  wp_presentation_feedback_send_discarded(feedback->resource);
  wl_resource_destroy(feedback->resource);
}

static void request(struct wl_client *client, struct wl_resource *manager, struct wl_resource *base,
                    uint32_t id) {
  struct surface *surface = wl_resource_get_user_data(base);
  struct feedback *feedback = calloc(1, sizeof *feedback);
  if (!feedback) return wl_client_post_no_memory(client);
  feedback->resource = wl_resource_create(client, &wp_presentation_feedback_interface,
                                          wl_resource_get_version(manager), id);
  if (!feedback->resource) {
    free(feedback);
    return wl_client_post_no_memory(client);
  }
  wl_list_init(&feedback->samples);
  feedback->surface_destroy.notify = surface_destroyed;
  wl_resource_add_destroy_listener(base, &feedback->surface_destroy);
  wl_resource_set_implementation(feedback->resource, NULL, feedback, gone);
  wl_list_insert(surface->pending_feedback.prev, wl_resource_get_link(feedback->resource));
}

static void bind_presentation(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_presentation_interface requests = {.destroy = destroy_request, .feedback = request};
  struct server *server = data;
  struct wl_resource *manager = wl_resource_create(client, &wp_presentation_interface, version, id);
  if (!manager) return wl_client_post_no_memory(client);
  wl_resource_set_implementation(manager, &requests, server, NULL);
  wp_presentation_send_clock_id(manager, server->presentation_clock);
}

bool init_presentation(struct server *server, uint32_t clock) {
  server->presentation_available = true;
  server->presentation_clock = clock;
  return wl_global_create(server->display, &wp_presentation_interface, 2, server, bind_presentation) != NULL;
}

static void discard_if_unused(struct feedback *feedback) {
  if (!wl_list_empty(&feedback->samples)) return;
  wp_presentation_feedback_send_discarded(feedback->resource);
  wl_resource_destroy(feedback->resource);
}

void discard_feedback(struct wl_list *list) {
  // A new client commit stops the old update from entering future
  // submissions. Already submitted frames can still be presented.
  struct wl_resource *resource, *next;
  wl_resource_for_each_safe(resource, next, list) {
    wl_list_remove(wl_resource_get_link(resource));
    wl_list_init(wl_resource_get_link(resource));
    discard_if_unused(wl_resource_get_user_data(resource));
  }
}

void discard_samples(struct wl_list *list, bool resubmitting) {
  struct sample *sample, *next;
  wl_list_for_each_safe(sample, next, list, submission) {
    struct feedback *feedback = sample->feedback;
    drop_sample(sample);
    if (resubmitting && !wl_list_empty(wl_resource_get_link(feedback->resource))) continue;
    discard_if_unused(feedback);
  }
}

bool sample_feedback(struct server *server, struct wl_list *list, unsigned head) {
  wl_list_init(list);
  struct surface *surface;
  wl_list_for_each(surface, &server->surfaces, link) {
    if (wl_list_empty(&surface->feedback)) continue;
    if (!surface->visual.outputs || !surface->visual.item.content.opacity) {
      discard_feedback(&surface->feedback);
      continue;
    }
    struct wl_resource *resource;
    if (surface->visual.primary != head) continue;
    wl_resource_for_each(resource, &surface->feedback) {
      struct sample *sample = malloc(sizeof *sample);
      if (!sample) {
        wl_resource_post_no_memory(resource);
        discard_samples(list, false);
        return false;
      }
      sample->head = head;
      sample->feedback = wl_resource_get_user_data(resource);
      wl_list_insert(&sample->feedback->samples, &sample->update);
      wl_list_insert(list->prev, &sample->submission);
    }
  }
  return true;
}

void presented(struct server *server, struct wl_list *list, uint32_t seconds_hi, uint32_t seconds_lo,
               uint32_t ns, uint32_t refresh, uint32_t seq_hi, uint32_t seq_lo, uint32_t flags) {
  while (!wl_list_empty(list)) {
    struct sample *sample = wl_container_of(list->next, sample, submission);
    struct wl_resource *resource = sample->feedback->resource, *output;
    wl_resource_for_each(output, &server->output_bindings)
      if (wl_resource_get_user_data(output) == &server->heads[sample->head] &&
          wl_resource_get_client(output) == wl_resource_get_client(resource))
        wp_presentation_feedback_send_sync_output(resource, output);
    // Both output paths still copy the composed image.
    wp_presentation_feedback_send_presented(resource, seconds_hi, seconds_lo, ns, refresh,
        seq_hi, seq_lo, flags & ~WP_PRESENTATION_FEEDBACK_KIND_ZERO_COPY);
    wl_resource_destroy(resource);
  }
}

void snapshot_presented(struct server *server) {
  struct wl_list list;
  if (!sample_feedback(server, &list, 0) || wl_list_empty(&list)) return;
  // Atomic snapshot publication has no scanout counter or guaranteed refresh.
  const uint64_t ns_per_second = 1000000000;
  uint64_t time = frame_time_ns(), seconds = time / ns_per_second;
  presented(server, &list, seconds >> 32, seconds, time % ns_per_second, 0, 0, 0, 0);
}
