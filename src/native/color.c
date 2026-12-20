// Named color descriptions for SDR and HDR10 outputs. The surface stores values
// independently of the description proxy and latches them at commit.
#include <stdlib.h>
#include "server.h"
#include "color-management-server.h"

struct description {
  struct color_signal signal;
  bool information;
  unsigned white, peak;
};

struct parameters {
  struct server *server;
  uint32_t transfer, primaries, cll, fall;
  bool has_cll, has_fall;
};

static void destroy_data(struct wl_resource *resource) {
  free(wl_resource_get_user_data(resource));
}

static void information(struct wl_client *client, struct wl_resource *image, uint32_t id) {
  struct description *description = wl_resource_get_user_data(image);
  if (!description || !description->information)
    return wl_resource_post_error(image, WP_IMAGE_DESCRIPTION_V1_ERROR_NO_INFORMATION, "information unavailable");
  struct wl_resource *info = create_version(client, id, wl_resource_get_version(image),
      &wp_image_description_info_v1_interface, NULL, NULL, NULL);
  if (!info) return;
  // Named RGB primary coordinates and D65 in protocol millionths.
  bool hdr = description->signal.transfer == TRANSFER_PQ;
  const int red_x = hdr ? 708000 : 640000, red_y = hdr ? 292000 : 330000;
  const int green_x = hdr ? 170000 : 300000, green_y = hdr ? 797000 : 600000;
  const int blue_x = hdr ? 131000 : 150000, blue_y = hdr ? 46000 : 60000;
  const int white_x = 312700, white_y = 329000;
  const unsigned minimum = hdr ? 0 : 2000, white = hdr ? description->white : 80;
  wp_image_description_info_v1_send_primaries(info, red_x, red_y, green_x, green_y, blue_x, blue_y, white_x, white_y);
  wp_image_description_info_v1_send_primaries_named(info, hdr ? WP_COLOR_MANAGER_V1_PRIMARIES_BT2020 :
                                                           WP_COLOR_MANAGER_V1_PRIMARIES_SRGB);
  wp_image_description_info_v1_send_tf_named(info, hdr ? WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ :
                                                     WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA22);
  wp_image_description_info_v1_send_luminances(info, minimum, hdr ? 10000 : white, white);
  wp_image_description_info_v1_send_target_primaries(info, red_x, red_y, green_x, green_y, blue_x, blue_y, white_x, white_y);
  wp_image_description_info_v1_send_target_luminance(info, minimum, hdr ? description->peak : white);
  wp_image_description_info_v1_send_done(info);
  wl_resource_destroy(info);
}

static void describe(struct wl_client *client, struct wl_resource *resource, uint32_t id,
                     const struct color_signal *signal, uint64_t identity, bool allow_info, const struct output_head *head) {
  static const struct wp_image_description_v1_interface requests = {
    .destroy = destroy_request, .get_information = information};
  int version = wl_resource_get_version(resource);
  struct wl_resource *image = create_version(client, id, version, &wp_image_description_v1_interface,
                                             &requests, NULL, destroy_data);
  if (!image) return;
  if (!signal) return wp_image_description_v1_send_failed(image, WP_IMAGE_DESCRIPTION_V1_CAUSE_NO_OUTPUT,
                                                         "output disconnected");
  struct description *data = malloc(sizeof *data);
  if (!data) return wl_client_post_no_memory(client);
  *data = (struct description){.signal = *signal, .information = allow_info};
  if (head && head->hdr_white) {
    data->white = head->hdr_white + .5f;
    data->peak = head->hdr_peak ? head->hdr_peak : 10000;
  }
  wl_resource_set_user_data(image, data);
  if (version >= WP_IMAGE_DESCRIPTION_V1_READY2_SINCE_VERSION)
    wp_image_description_v1_send_ready2(image, identity >> 32, (uint32_t)identity);
  else
    wp_image_description_v1_send_ready(image, (uint32_t)identity);
}

static void create(struct wl_client *client, struct wl_resource *creator, uint32_t id) {
  struct parameters *params = wl_resource_get_user_data(creator);
  if (!params->transfer || !params->primaries)
    return wl_resource_post_error(creator, WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INCOMPLETE_SET,
                                  "missing transfer function or primaries");
  struct color_signal signal = {.wide = params->primaries == WP_COLOR_MANAGER_V1_PRIMARIES_BT2020};
  switch (params->transfer) {
    case WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_COMPOUND_POWER_2_4:
    case WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_SRGB: signal.transfer = TRANSFER_SRGB; break;
    case WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ: signal.transfer = TRANSFER_PQ; break;
    case WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_EXT_LINEAR: signal.transfer = TRANSFER_LINEAR; break;
    default: signal.transfer = TRANSFER_GAMMA22;
  }
  uint32_t maximum = signal.transfer == TRANSFER_PQ ? 10000 : 80;
  if ((params->has_cll && params->has_fall && params->fall > params->cll) ||
      (wl_resource_get_version(creator) == 1 &&
       ((params->has_cll && (!params->cll || params->cll > maximum)) ||
        (params->has_fall && (!params->fall || params->fall > maximum)))))
    return wl_resource_post_error(creator, WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_LUMINANCE,
                                  "invalid content light levels");
  // Identity 1 is reserved for the default SDR description.
  uint64_t identity = ++params->server->description_id;
  if (identity > UINT32_MAX && wl_resource_get_version(creator) == 1)
    return wl_client_post_no_memory(client);
  describe(client, creator, id, &signal, identity, false, NULL);
  wl_resource_destroy(creator);
}

static void repeated(struct wl_resource *creator) {
  wl_resource_post_error(creator, WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_ALREADY_SET, "parameter already set");
}

static void transfer(struct wl_client *client, struct wl_resource *creator, uint32_t value) {
  struct parameters *params = wl_resource_get_user_data(creator);
  if (params->transfer) return repeated(creator);
  if (value != WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA22 &&
      value != WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_EXT_LINEAR &&
      value != WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ &&
      !(value == WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_SRGB && wl_resource_get_version(creator) == 1) &&
      !(value == WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_COMPOUND_POWER_2_4 && wl_resource_get_version(creator) >= 2))
    return wl_resource_post_error(creator, WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_TF,
                                  "unsupported transfer function");
  params->transfer = value;
}

static void primaries(struct wl_client *client, struct wl_resource *creator, uint32_t value) {
  struct parameters *params = wl_resource_get_user_data(creator);
  if (params->primaries) return repeated(creator);
  if (value != WP_COLOR_MANAGER_V1_PRIMARIES_SRGB && value != WP_COLOR_MANAGER_V1_PRIMARIES_BT2020)
    return wl_resource_post_error(creator, WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_INVALID_PRIMARIES_NAMED,
                                  "unsupported primaries");
  params->primaries = value;
}

static void set_cll(struct wl_client *client, struct wl_resource *creator, uint32_t value) {
  struct parameters *params = wl_resource_get_user_data(creator);
  if (params->has_cll) return repeated(creator);
  params->has_cll = true;
  params->cll = value;
}

static void set_fall(struct wl_client *client, struct wl_resource *creator, uint32_t value) {
  struct parameters *params = wl_resource_get_user_data(creator);
  if (params->has_fall) return repeated(creator);
  params->has_fall = true;
  params->fall = value;
}

static void unsupported(struct wl_client *client, struct wl_resource *creator, uint32_t value) {
  wl_resource_post_error(creator, WP_IMAGE_DESCRIPTION_CREATOR_PARAMS_V1_ERROR_UNSUPPORTED_FEATURE,
                         "only named parameters supported");
}

static void coordinates(struct wl_client *client, struct wl_resource *creator, int32_t rx, int32_t ry,
                        int32_t gx, int32_t gy, int32_t bx, int32_t by, int32_t wx, int32_t wy) {
  unsupported(client, creator, 0);
}

static void luminance(struct wl_client *client, struct wl_resource *creator,
                      uint32_t minimum, uint32_t maximum, uint32_t reference) {
  unsupported(client, creator, 0);
}

static void mastering(struct wl_client *client, struct wl_resource *creator, uint32_t minimum, uint32_t maximum) {
  unsupported(client, creator, 0);
}

static void parametric(struct wl_client *client, struct wl_resource *manager, uint32_t id) {
  static const struct wp_image_description_creator_params_v1_interface requests = {
    .create = create, .set_tf_named = transfer, .set_tf_power = unsupported,
    .set_primaries_named = primaries, .set_primaries = coordinates, .set_luminances = luminance,
    .set_mastering_display_primaries = coordinates, .set_mastering_luminance = mastering,
    .set_max_cll = set_cll, .set_max_fall = set_fall};
  struct parameters *params = calloc(1, sizeof *params);
  if (!params) return wl_client_post_no_memory(client);
  params->server = wl_resource_get_user_data(manager);
  if (!create_version(client, id, wl_resource_get_version(manager), &wp_image_description_creator_params_v1_interface,
                      &requests, params, destroy_data)) free(params);
}

static struct surface *owner(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) wl_resource_post_error(resource, WP_COLOR_MANAGEMENT_SURFACE_V1_ERROR_INERT, "surface gone");
  return surface;
}

static void set_image(struct wl_client *client, struct wl_resource *resource, struct wl_resource *image,
                      uint32_t intent) {
  struct surface *surface = owner(resource);
  if (!surface) return;
  struct description *description = wl_resource_get_user_data(image);
  if (!description)
    return wl_resource_post_error(resource, WP_COLOR_MANAGEMENT_SURFACE_V1_ERROR_IMAGE_DESCRIPTION, "image not ready");
  if (intent != WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL)
    return wl_resource_post_error(resource, WP_COLOR_MANAGEMENT_SURFACE_V1_ERROR_RENDER_INTENT, "unsupported intent");
  surface->pending_color = description->signal;
}

static void unset_image(struct wl_client *client, struct wl_resource *resource) {
  struct surface *surface = owner(resource);
  if (surface) surface->pending_color = (struct color_signal){0};
}

static void control_gone(struct wl_resource *resource) {
  struct surface *surface = wl_resource_get_user_data(resource);
  if (!surface) return;
  surface->pending_color = (struct color_signal){0};
  surface->color_control = NULL;
}

static void get_surface(struct wl_client *client, struct wl_resource *manager, uint32_t id, struct wl_resource *base) {
  static const struct wp_color_management_surface_v1_interface requests = {
    .destroy = destroy_request, .set_image_description = set_image, .unset_image_description = unset_image};
  struct surface *surface = wl_resource_get_user_data(base);
  if (surface->color_control)
    return wl_resource_post_error(manager, WP_COLOR_MANAGER_V1_ERROR_SURFACE_EXISTS, "duplicate color control");
  surface->color_control = create_version(client, id, wl_resource_get_version(manager),
                                         &wp_color_management_surface_v1_interface, &requests, surface, control_gone);
}

static const struct color_signal sdr = {TRANSFER_GAMMA22, false}, pq = {TRANSFER_PQ, true};

static struct output_head *preferred_head(struct surface *surface) {
  struct scene_view *view = &surface->visual;
  if (!view->outputs) return NULL;
  unsigned index = view->primary;
  if (!(view->outputs & (1u << index))) index = __builtin_ctz(view->outputs);
  return &surface->server->heads[index];
}

static uint64_t identity_for(struct output_head *head) {
  return head && head->hdr_white ? head->color_id : 1;
}

void color_membership(struct surface *surface) {
  uint64_t identity = identity_for(preferred_head(surface));
  if (surface->preferred_color_id == identity) return;
  surface->preferred_color_id = identity;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &surface->color_feedback) {
    if (wl_resource_get_version(resource) >= WP_COLOR_MANAGEMENT_SURFACE_FEEDBACK_V1_PREFERRED_CHANGED2_SINCE_VERSION)
      wp_color_management_surface_feedback_v1_send_preferred_changed2(resource, identity >> 32, identity);
    else wp_color_management_surface_feedback_v1_send_preferred_changed(resource, identity);
  }
}

void color_output_hdr(struct output_head *head, float white, uint16_t peak) {
  if (head->hdr_white == white && head->hdr_peak == peak) return;
  head->hdr_white = white;
  head->hdr_peak = peak;
  head->color_id = white ? ++head->server->description_id : 1;
  struct wl_resource *resource;
  wl_resource_for_each(resource, &head->color_outputs)
    wp_color_management_output_v1_send_image_description_changed(resource);
  wl_resource_for_each(resource, &head->server->output_bindings)
    if (wl_resource_get_user_data(resource) == head &&
        wl_resource_get_version(resource) >= WL_OUTPUT_DONE_SINCE_VERSION) wl_output_send_done(resource);
  struct surface *surface;
  wl_list_for_each(surface, &head->server->surfaces, link) color_membership(surface);
}

static void output_image(struct wl_client *client, struct wl_resource *output, uint32_t id) {
  struct output_head *head = wl_resource_get_user_data(output);
  describe(client, output, id, !head ? NULL : head->hdr_white ? &pq : &sdr, identity_for(head), true, head);
}

static void resource_gone_color(struct wl_resource *resource) {
  wl_list_remove(wl_resource_get_link(resource));
}

static void get_output(struct wl_client *client, struct wl_resource *manager, uint32_t id, struct wl_resource *output) {
  static const struct wp_color_management_output_v1_interface requests = {
    .destroy = destroy_request, .get_image_description = output_image};
  struct output_head *head = wl_resource_get_user_data(output);
  struct wl_resource *resource = create_version(client, id, wl_resource_get_version(manager),
      &wp_color_management_output_v1_interface, &requests, head, resource_gone_color);
  if (!resource) return;
  if (head) wl_list_insert(&head->color_outputs, wl_resource_get_link(resource));
  else wl_list_init(wl_resource_get_link(resource));
}

static void get_preferred(struct wl_client *client, struct wl_resource *feedback, uint32_t id) {
  if (!wl_resource_get_user_data(feedback))
    return wl_resource_post_error(feedback, WP_COLOR_MANAGEMENT_SURFACE_FEEDBACK_V1_ERROR_INERT, "surface gone");
  struct output_head *head = preferred_head(wl_resource_get_user_data(feedback));
  describe(client, feedback, id, head && head->hdr_white ? &pq : &sdr, identity_for(head), true, head);
}

static void get_feedback(struct wl_client *client, struct wl_resource *manager, uint32_t id, struct wl_resource *base) {
  static const struct wp_color_management_surface_feedback_v1_interface requests = {
    .destroy = destroy_request, .get_preferred = get_preferred, .get_preferred_parametric = get_preferred};
  struct surface *surface = wl_resource_get_user_data(base);
  struct wl_resource *resource = create_version(client, id, wl_resource_get_version(manager),
      &wp_color_management_surface_feedback_v1_interface, &requests, surface, resource_gone_color);
  if (resource) {
    surface->preferred_color_id = identity_for(preferred_head(surface));
    wl_list_insert(&surface->color_feedback, wl_resource_get_link(resource));
  }
}

static void disconnect_targets(struct wl_list *resources) {
  struct wl_resource *resource, *next;
  wl_resource_for_each_safe(resource, next, resources) {
    wl_list_remove(wl_resource_get_link(resource));
    wl_list_init(wl_resource_get_link(resource));
    wl_resource_set_user_data(resource, NULL);
  }
}

void color_output_gone(struct output_head *head) {
  disconnect_targets(&head->color_outputs);
}

void color_forget(struct surface *surface) {
  if (surface->color_control) wl_resource_set_user_data(surface->color_control, NULL);
  disconnect_targets(&surface->color_feedback);
  if (surface->converted) pixman_image_unref(surface->converted);
  surface->converted = NULL;
}

static void unavailable(struct wl_client *client, struct wl_resource *manager, uint32_t id) {
  wl_resource_post_error(manager, WP_COLOR_MANAGER_V1_ERROR_UNSUPPORTED_FEATURE, "unsupported color feature");
}

static void from_reference(struct wl_client *client, struct wl_resource *manager, uint32_t id,
                           struct wl_resource *reference) {
  // No protocol in this backend creates image description references.
  unavailable(client, manager, id);
}

static void bind_color(struct wl_client *client, void *data, uint32_t version, uint32_t id) {
  static const struct wp_color_manager_v1_interface requests = {
    .destroy = destroy_request, .get_surface = get_surface, .get_output = get_output,
    .get_surface_feedback = get_feedback, .create_parametric_creator = parametric,
    .create_icc_creator = unavailable, .create_windows_scrgb = unavailable, .get_image_description = from_reference};
  struct wl_resource *manager = create_version(client, id, version, &wp_color_manager_v1_interface,
                                              &requests, data, NULL);
  if (!manager) return;
  wp_color_manager_v1_send_supported_intent(manager, WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL);
  wp_color_manager_v1_send_supported_feature(manager, WP_COLOR_MANAGER_V1_FEATURE_PARAMETRIC);
  wp_color_manager_v1_send_supported_tf_named(manager, WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_GAMMA22);
  wp_color_manager_v1_send_supported_tf_named(manager, WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_EXT_LINEAR);
  wp_color_manager_v1_send_supported_tf_named(manager, WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_ST2084_PQ);
  wp_color_manager_v1_send_supported_tf_named(manager, version >= 2 ?
      WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_COMPOUND_POWER_2_4 : WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_SRGB);
  wp_color_manager_v1_send_supported_primaries_named(manager, WP_COLOR_MANAGER_V1_PRIMARIES_SRGB);
  wp_color_manager_v1_send_supported_primaries_named(manager, WP_COLOR_MANAGER_V1_PRIMARIES_BT2020);
  wp_color_manager_v1_send_done(manager);
}

bool color_init(struct server *server) {
  server->description_id = 1;
  return wl_global_create(server->display, &wp_color_manager_v1_interface, 2, server, bind_color) != NULL;
}
