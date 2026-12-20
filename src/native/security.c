// The creator supplies immutable context metadata. A committed listener
// survives its creator's proxy. Each accepted client independently retains
// its context after the listener's close descriptor signals hangup.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include "server.h"
#include "desktop.h"
#include "security-context-server.h"

struct context {
  struct server *server;
  unsigned refs;
  int socket, close_fd;
  struct wl_list link;
  struct wl_event_source *accept, *hangup;
  char *engine, *app, *instance;
  bool committed;
};

struct identity {
  struct wl_listener destroyed;
  struct context *context;
};

static void release(struct context *context) {
  if (--context->refs) return;
  if (context->socket >= 0) close(context->socket);
  if (context->close_fd >= 0) close(context->close_fd);
  free(context->engine);
  free(context->app);
  free(context->instance);
  free(context);
}

static void proxy_gone(struct wl_resource *resource) {
  release(wl_resource_get_user_data(resource));
}

static void client_gone(struct wl_listener *listener, void *data) {
  struct identity *identity = wl_container_of(listener, identity, destroyed);
  wl_list_remove(&identity->destroyed.link);
  release(identity->context);
  free(identity);
}

static struct context *lookup(const struct wl_client *client) {
  struct wl_listener *listener = wl_client_get_destroy_listener((struct wl_client *)client, client_gone);
  if (!listener) return NULL;
  struct identity *identity = wl_container_of(listener, identity, destroyed);
  return identity->context;
}

static bool visible(const struct wl_client *client, const struct wl_global *global, void *data) {
  struct server *server = data;
  if (global == server->xwayland_shell) return client == server->xwayland;
  struct context *context = lookup(client);
  if (!context) return true;
  const struct desktop_host *host = context->server->desktop_input;
  return host && host->allow_global(host->context, context->engine, context->app,
                                    wl_global_get_interface(global)->name);
}

static void retire(struct context *context) {
  wl_event_source_remove(context->accept);
  wl_event_source_remove(context->hangup);
  wl_list_remove(&context->link);
  close(context->socket);
  close(context->close_fd);
  context->socket = context->close_fd = -1;
  release(context);
}

static int closed(int fd, uint32_t mask, void *data) {
  struct context *context = data;
  if (mask & (WL_EVENT_HANGUP | WL_EVENT_ERROR)) retire(context);
  return 0;
}

static int accept_client(int fd, uint32_t mask, void *data) {
  struct context *context = data;
  // Give closure priority if both descriptors became ready together.
  struct pollfd end = {.fd = context->close_fd};
  int ready;
  do {
    ready = poll(&end, 1, 0);
  } while (ready < 0 && errno == EINTR);
  if ((mask & (WL_EVENT_HANGUP | WL_EVENT_ERROR)) || ready != 0) {
    retire(context);
    return 0;
  }
  int accepted = accept4(fd, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
  if (accepted < 0) {
    if (errno != EAGAIN && errno != EINTR && errno != ECONNABORTED) retire(context);
    return 0;
  }
  struct identity *identity = calloc(1, sizeof *identity);
  if (!identity) {
    close(accepted);
    return 0;
  }
  struct wl_client *client = wl_client_create(context->server->display, accepted);
  if (!client) {
    close(accepted);
    free(identity);
    return 0;
  }
  identity->context = context;
  context->refs++;
  identity->destroyed.notify = client_gone;
  wl_client_add_destroy_listener(client, &identity->destroyed);
  return 0;
}

static bool editable(struct wl_resource *resource) {
  struct context *context = wl_resource_get_user_data(resource);
  if (!context->committed) return true;
  wl_resource_post_error(resource, WP_SECURITY_CONTEXT_V1_ERROR_ALREADY_USED, "context already committed");
  return false;
}

static void metadata(struct wl_resource *resource, char **field, const char *value) {
  if (!editable(resource)) return;
  if (*field) return wl_resource_post_error(resource, WP_SECURITY_CONTEXT_V1_ERROR_ALREADY_SET, "duplicate metadata");
  *field = strdup(value);
  if (!*field) wl_resource_post_no_memory(resource);
}

static void set_engine(struct wl_client *client, struct wl_resource *resource, const char *value) {
  struct context *context = wl_resource_get_user_data(resource);
  metadata(resource, &context->engine, value);
}

static void set_app(struct wl_client *client, struct wl_resource *resource, const char *value) {
  struct context *context = wl_resource_get_user_data(resource);
  metadata(resource, &context->app, value);
}

static void set_instance(struct wl_client *client, struct wl_resource *resource, const char *value) {
  struct context *context = wl_resource_get_user_data(resource);
  metadata(resource, &context->instance, value);
}

static void commit(struct wl_client *client, struct wl_resource *resource) {
  if (!editable(resource)) return;
  struct context *context = wl_resource_get_user_data(resource);
  struct wl_event_loop *loop = wl_display_get_event_loop(context->server->display);
  context->hangup = wl_event_loop_add_fd(loop, context->close_fd, 0, closed, context);
  if (!context->hangup) return wl_client_post_no_memory(client);
  context->accept = wl_event_loop_add_fd(loop, context->socket, WL_EVENT_READABLE, accept_client, context);
  if (!context->accept) {
    wl_event_source_remove(context->hangup);
    return wl_client_post_no_memory(client);
  }
  context->committed = true;
  context->refs++;
  wl_list_insert(&context->server->contexts, &context->link);
}

static bool listening(int fd) {
  struct sockaddr_storage address;
  socklen_t size = sizeof address;
  if (getsockname(fd, (struct sockaddr *)&address, &size) || address.ss_family != AF_UNIX) return false;
  int value;
  size = sizeof value;
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &value, &size) || value != SOCK_STREAM) return false;
  if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &value, &size) || !value) return false;
  int flags = fcntl(fd, F_GETFL);
  return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

static void create_listener(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                            int32_t socket, int32_t close_fd) {
  static const struct wp_security_context_v1_interface requests = {
    .destroy = destroy_request, .set_sandbox_engine = set_engine, .set_app_id = set_app,
    .set_instance_id = set_instance, .commit = commit};
  if (lookup(client)) {
    wl_resource_post_error(manager, WP_SECURITY_CONTEXT_MANAGER_V1_ERROR_NESTED, "nested security context");
  } else if (!listening(socket)) {
    wl_resource_post_error(manager, WP_SECURITY_CONTEXT_MANAGER_V1_ERROR_INVALID_LISTEN_FD, "expected Unix listener");
  } else {
    struct context *context = calloc(1, sizeof *context);
    if (context) {
      context->server = wl_resource_get_user_data(manager);
      context->socket = socket;
      context->close_fd = close_fd;
      context->refs = 1;
      if (create_resource(client, id, &wp_security_context_v1_interface, &requests, context, proxy_gone)) return;
      free(context);
    } else wl_client_post_no_memory(client);
  }
  close(socket);
  close(close_fd);
}

static void bind_manager(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_security_context_manager_v1_interface requests = {
    .destroy = destroy_request, .create_listener = create_listener};
  create_resource(client, id, &wp_security_context_manager_v1_interface, &requests, data, NULL);
}

bool security_init(struct server *server) {
  wl_list_init(&server->contexts);
  wl_display_set_global_filter(server->display, visible, server);
  return wl_global_create(server->display, &wp_security_context_manager_v1_interface, 1, server, bind_manager) != NULL;
}

void security_finish(struct server *server) {
  while (!wl_list_empty(&server->contexts)) {
    struct context *context = wl_container_of(server->contexts.next, context, link);
    retire(context);
  }
}
