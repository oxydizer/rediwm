// A timeline point belongs to an attachment, not the wl_buffer. The client
// can destroy its timeline proxies immediately after setting the points.
#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <xf86drm.h>
#include "dmabuf.h"
#include "sync.h"
#include "syncobj-server.h"

extern int native_wake_fd(void);

struct timeline_manager {
  int fd;
};

struct timeline {
  int fd;
  uint32_t handle;
  unsigned references;
};

struct point {
  struct timeline *timeline;
  uint64_t value;
};

struct sync_surface {
  struct surface *surface;
  struct wl_listener destroy;
  struct wl_resource *resource;
  struct point acquire, release;
};

struct timeline_wait {
  struct server *server;
  struct point acquire, release;
  int wake;
  struct wl_event_source *source;
};

static void unref(struct timeline *timeline) {
  if (!timeline || --timeline->references) return;
  drmSyncobjDestroy(timeline->fd, timeline->handle);
  free(timeline);
}

static void timeline_gone(struct wl_resource *resource) {
  unref(wl_resource_get_user_data(resource));
}

static void import_timeline(struct wl_client *client, struct wl_resource *resource, uint32_t id, int fd) {
  static const struct wp_linux_drm_syncobj_timeline_v1_interface requests = {.destroy = destroy_request};
  struct timeline_manager *manager = wl_resource_get_user_data(resource);
  struct timeline *timeline = calloc(1, sizeof *timeline);
  if (!timeline) {
    close(fd);
    return wl_client_post_no_memory(client);
  }
  timeline->fd = manager->fd;
  timeline->references = 1;
  int result = drmSyncobjFDToHandle(manager->fd, fd, &timeline->handle);
  close(fd);
  if (result) {
    free(timeline);
    return wl_resource_post_error(resource, WP_LINUX_DRM_SYNCOBJ_MANAGER_V1_ERROR_INVALID_TIMELINE,
                                  "cannot import timeline");
  }
  if (!create_resource(client, id, &wp_linux_drm_syncobj_timeline_v1_interface,
                       &requests, timeline, timeline_gone)) unref(timeline);
}

static void set_point(struct wl_resource *resource, struct wl_resource *proxy,
                      uint32_t high, uint32_t low, bool acquire) {
  struct sync_surface *sync = wl_resource_get_user_data(resource);
  if (!sync->surface)
    return wl_resource_post_error(resource, WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_NO_SURFACE, "surface destroyed");
  struct point *point = acquire ? &sync->acquire : &sync->release;
  struct timeline *timeline = wl_resource_get_user_data(proxy);
  timeline->references++;
  unref(point->timeline);
  *point = (struct point){timeline, (uint64_t)high << 32 | low};
}

static void set_acquire(struct wl_client *client, struct wl_resource *resource, struct wl_resource *proxy,
                        uint32_t high, uint32_t low) {
  set_point(resource, proxy, high, low, true);
}

static void set_release(struct wl_client *client, struct wl_resource *resource, struct wl_resource *proxy,
                        uint32_t high, uint32_t low) {
  set_point(resource, proxy, high, low, false);
}

static void detach(struct sync_surface *sync) {
  if (!sync->surface) return;
  sync->surface->sync = NULL;
  sync->surface = NULL;
  wl_list_remove(&sync->destroy.link);
  unref(sync->acquire.timeline);
  unref(sync->release.timeline);
}

static void surface_gone(struct wl_listener *listener, void *data) {
  struct sync_surface *sync = wl_container_of(listener, sync, destroy);
  detach(sync);
}

static void sync_gone(struct wl_resource *resource) {
  struct sync_surface *sync = wl_resource_get_user_data(resource);
  detach(sync);
  free(sync);
}

static void get_surface(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                        struct wl_resource *base) {
  static const struct wp_linux_drm_syncobj_surface_v1_interface requests = {
    .destroy = destroy_request, .set_acquire_point = set_acquire, .set_release_point = set_release};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->sync)
    return wl_resource_post_error(manager, WP_LINUX_DRM_SYNCOBJ_MANAGER_V1_ERROR_SURFACE_EXISTS,
                                  "surface already has explicit synchronization");
  struct sync_surface *sync = calloc(1, sizeof *sync);
  if (!sync) return wl_client_post_no_memory(client);
  sync->resource = create_resource(client, id, &wp_linux_drm_syncobj_surface_v1_interface,
                                   &requests, sync, sync_gone);
  if (!sync->resource) return free(sync);
  sync->surface = surface;
  surface->sync = sync;
  sync->destroy.notify = surface_gone;
  wl_resource_add_destroy_listener(base, &sync->destroy);
}

static void bind_manager(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_linux_drm_syncobj_manager_v1_interface requests = {
    .destroy = destroy_request, .get_surface = get_surface, .import_timeline = import_timeline};
  create_resource(client, id, &wp_linux_drm_syncobj_manager_v1_interface, &requests, data, NULL);
}

bool timeline_validate(struct surface *surface) {
  struct sync_surface *sync = surface->sync;
  if (!sync) return true;
  struct point acquire = sync->acquire, release = sync->release;
  if (!surface->pending) {
    if (!acquire.timeline && !release.timeline) return true;
    wl_resource_post_error(sync->resource, WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_NO_BUFFER, "missing buffer");
  } else if (!dma_resource(surface->pending)) {
    wl_resource_post_error(sync->resource, WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_UNSUPPORTED_BUFFER, "expected DMA-BUF");
  } else if (!acquire.timeline) {
    wl_resource_post_error(sync->resource, WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_NO_ACQUIRE_POINT, "missing acquire");
  } else if (!release.timeline) {
    wl_resource_post_error(sync->resource, WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_NO_RELEASE_POINT, "missing release");
  } else if (acquire.timeline == release.timeline && acquire.value >= release.value) {
    wl_resource_post_error(sync->resource, WP_LINUX_DRM_SYNCOBJ_SURFACE_V1_ERROR_CONFLICTING_POINTS, "unordered points");
  } else return true;
  return false;
}

static void cancel_wait(struct timeline_wait *wait) {
  if (wait->source) wl_event_source_remove(wait->source);
  if (wait->wake >= 0) close(wait->wake);
  wait->source = NULL;
  wait->wake = -1;
  unref(wait->acquire.timeline);
  wait->acquire.timeline = NULL;
}

static int acquired(int fd, uint32_t mask, void *data) {
  struct timeline_wait *wait = data;
  struct server *server = wait->server;
  if (!(mask & WL_EVENT_READABLE)) {
    server->failed = 1;
    wl_display_terminate(server->display);
    return 0;
  }
  cancel_wait(wait);
  tree_resume(server);
  return 0;
}

static bool sample_ready(pixman_image_t *image) {
  struct texture *texture = pixman_image_get_destroy_data(image);
  return !texture || !texture->wait || !texture->wait->source;
}

bool timeline_attach(struct surface *surface, struct timeline_wait **result) {
  struct sync_surface *sync = surface->sync;
  if (!sync) return true;
  struct timeline_wait *wait = calloc(1, sizeof *wait);
  if (!wait) return false;
  wait->server = surface->server;
  wait->wake = native_wake_fd();
  struct timeline *timeline = sync->acquire.timeline;
  if (wait->wake >= 0 && !drmSyncobjEventfd(timeline->fd, timeline->handle, sync->acquire.value, wait->wake, 0))
    wait->source = wl_event_loop_add_fd(wl_display_get_event_loop(surface->server->display),
                                       wait->wake, WL_EVENT_READABLE, acquired, wait);
  if (!wait->source) {
    cancel_wait(wait);
    free(wait);
    return false;
  }
  wait->acquire = sync->acquire;
  wait->release = sync->release;
  sync->acquire = sync->release = (struct point){0};
  *result = wait;
  return true;
}

void timeline_release(struct timeline_wait *wait) {
  if (!wait) return;
  cancel_wait(wait);
  struct timeline *timeline = wait->release.timeline;
  if (drmSyncobjTimelineSignal(timeline->fd, &timeline->handle, &wait->release.value, 1)) {
    fprintf(stderr, "native DRM release point failed\n");
    wait->server->failed = 1;
    wl_display_terminate(wait->server->display);
  }
  unref(timeline);
  free(wait);
}

void timeline_finish(struct timeline_manager *manager) {
  if (!manager) return;
  close(manager->fd);
  free(manager);
}

struct timeline_manager *timeline_start(struct server *server, const char *node) {
  int fd = open(node, O_RDWR | O_CLOEXEC);
  if (fd < 0) return NULL;
  uint64_t cap = 0;
  uint32_t handle;
  if (drmGetCap(fd, DRM_CAP_SYNCOBJ_TIMELINE, &cap) || !cap || drmSyncobjCreate(fd, 0, &handle)) {
    close(fd);
    return NULL;
  }
  int wake = native_wake_fd();
  uint64_t probe = 1;
  bool available = wake >= 0 && !drmSyncobjEventfd(fd, handle, probe, wake, 0) &&
                   !drmSyncobjTimelineSignal(fd, &handle, &probe, 1);
  if (wake >= 0) close(wake);
  drmSyncobjDestroy(fd, handle);
  struct timeline_manager *manager = available ? malloc(sizeof *manager) : NULL;
  if (!manager) {
    close(fd);
    return NULL;
  }
  manager->fd = fd;
  if (!wl_global_create(server->display, &wp_linux_drm_syncobj_manager_v1_interface, 1, manager, bind_manager)) {
    timeline_finish(manager);
    return NULL;
  }
  server->sample_ready = sample_ready;
  return manager;
}
