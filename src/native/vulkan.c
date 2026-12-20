// Native Vulkan shares the scene pass SPIR-V. Imported images are borrowed
// only while recording a frame and retained by the completion fence.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "vulkan.h"
#include "texture_mapping.h"
#include "../vk/pipeline_build.h"

#include "vulkan_dma.h"
static const VkFormat format = VK_FORMAT_B8G8R8A8_UNORM;

static bool success(VkResult result, const char *operation) {
  if (result == VK_SUCCESS) return true;
  fprintf(stderr, "native Vulkan: %s failed (%d)\n", operation, result);
  return false;
}

#define CHECK(call) do { if (!success((call), #call)) return false; } while (0)

static bool select_device(struct graphics *gpu, VkPhysicalDevice physical) {
  VkPhysicalDeviceProperties props;
  vkGetPhysicalDeviceProperties(physical, &props);
  if (props.apiVersion < VK_API_VERSION_1_1) return false;
  VkFormatProperties features;
  vkGetPhysicalDeviceFormatProperties(physical, format, &features);
  VkFormatFeatureFlags required = VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT | VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT |
                                  VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT |
                                  VK_FORMAT_FEATURE_TRANSFER_SRC_BIT | VK_FORMAT_FEATURE_TRANSFER_DST_BIT;
  if ((features.optimalTilingFeatures & required) != required) return false;
  uint32_t count = 0;
  vkGetPhysicalDeviceQueueFamilyProperties(physical, &count, NULL);
  VkQueueFamilyProperties *families = calloc(count, sizeof *families);
  if (!families) return false;
  vkGetPhysicalDeviceQueueFamilyProperties(physical, &count, families);
  uint32_t family = 0;
  while (family < count && !(families[family].queueFlags & VK_QUEUE_GRAPHICS_BIT)) family++;
  free(families);
  if (family == count) return false;
  const VkDeviceQueueCreateInfo queue = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = family, .queueCount = 1, .pQueuePriorities = &(float){1}};
  VkDeviceCreateInfo info = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1, .pQueueCreateInfos = &queue};
  gpu->interop = vk_dma_configure(gpu, physical, &info);
  const char *requested = getenv("REDIWM_RENDER_DRM_DEVICE");
  if (requested && *requested && (!gpu->interop || strcmp(requested, gpu->node))) return false;
  VkDevice device;
  CHECK(vkCreateDevice(physical, &info, NULL, &device));
  gpu->device = device;
  gpu->physical = physical;
  gpu->family = family;
  VkFenceCreateInfo fence = {.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
  CHECK(vkCreateFence(device, &fence, NULL, &gpu->completion));
  if (gpu->interop) gpu->interop = vk_dma_init(gpu);
  gpu->limits = props.limits;
  vkGetPhysicalDeviceMemoryProperties(physical, &gpu->memory);
  vkGetDeviceQueue(device, family, 0, &gpu->queue);
  const VkCommandPoolCreateInfo pool = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = family};
  CHECK(vkCreateCommandPool(device, &pool, NULL, &gpu->pool));
  const VkCommandBufferAllocateInfo allocate = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = gpu->pool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1};
  CHECK(vkAllocateCommandBuffers(device, &allocate, &gpu->commands));
  fprintf(stderr, "native Vulkan renderer: %s\n", props.deviceName);
  return true;
}

static bool render_pass(struct graphics *gpu, VkFormat pixel, bool linear, VkRenderPass *pass) {
  const VkAttachmentDescription attachment = {.format = pixel, .samples = VK_SAMPLE_COUNT_1_BIT,
      .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
      .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE, .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
      .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED, .finalLayout = linear ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL};
  const VkAttachmentReference color = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
  const VkSubpassDescription subpass = {.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
      .colorAttachmentCount = 1, .pColorAttachments = &color};
  const VkSubpassDependency transfer = {.srcSubpass = 0, .dstSubpass = VK_SUBPASS_EXTERNAL,
      .srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, .dstStageMask = linear ? VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT : VK_PIPELINE_STAGE_TRANSFER_BIT,
      .srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, .dstAccessMask = linear ? VK_ACCESS_SHADER_READ_BIT : VK_ACCESS_TRANSFER_READ_BIT};
  const VkRenderPassCreateInfo render = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
      .attachmentCount = 1, .pAttachments = &attachment, .subpassCount = 1, .pSubpasses = &subpass,
      .dependencyCount = 1, .pDependencies = &transfer};
  CHECK(vkCreateRenderPass(gpu->device, &render, NULL, pass));
  return true;
}

bool vk_hdr_init(struct graphics *gpu) {
  if (gpu->encode) return true;
  VkFormatProperties properties;
  vkGetPhysicalDeviceFormatProperties(gpu->physical, VK_FORMAT_R16G16B16A16_SFLOAT, &properties);
  VkFormatFeatureFlags required = VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT |
      VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT | VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT;
  if ((properties.optimalTilingFeatures & required) != required) return false;
  if (!gpu->linear_pass && !render_pass(gpu, VK_FORMAT_R16G16B16A16_SFLOAT, true, &gpu->linear_pass)) return false;
  if (!gpu->hdr_pass && !render_pass(gpu, VK_FORMAT_A2R10G10B10_UNORM_PACK32, false, &gpu->hdr_pass)) return false;
  const char *operation;
  CHECK(scene_build_pipeline(gpu->device, VK_NULL_HANDLE, gpu->hdr_pass, gpu->layout,
                              SHADER_ENCODE, 0, false, &gpu->encode, &operation));
  return true;
}

static bool initialize(struct graphics *gpu) {
  const VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "RediWM",
      .apiVersion = VK_API_VERSION_1_1};
  const VkInstanceCreateInfo instance = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
  CHECK(vkCreateInstance(&instance, NULL, &gpu->instance));
  uint32_t count = 0;
  CHECK(vkEnumeratePhysicalDevices(gpu->instance, &count, NULL));
  VkPhysicalDevice *devices = calloc(count, sizeof *devices);
  if (!devices) return false;
  bool selected = false;
  if (vkEnumeratePhysicalDevices(gpu->instance, &count, devices) == VK_SUCCESS) {
    for (unsigned i = 0; i < count && !gpu->device; i++) selected = select_device(gpu, devices[i]);
  }
  free(devices);
  if (!selected) return false;
  VkDevice device = gpu->device;
  const VkSamplerCreateInfo sampler = {.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
      .minFilter = VK_FILTER_NEAREST, .magFilter = VK_FILTER_NEAREST,
      .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
      .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
      .addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE};
  CHECK(vkCreateSampler(device, &sampler, NULL, &gpu->sampler));
  const VkDescriptorSetLayoutBinding images[] = {
    {0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
    {1, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL}};
  const VkDescriptorSetLayoutBinding uniforms = {0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1,
      VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, NULL};
  VkDescriptorSetLayoutCreateInfo set = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
      .bindingCount = 2, .pBindings = images};
  CHECK(vkCreateDescriptorSetLayout(device, &set, NULL, &gpu->sets[0]));
  set.bindingCount = 1;
  set.pBindings = &uniforms;
  CHECK(vkCreateDescriptorSetLayout(device, &set, NULL, &gpu->sets[1]));
  const VkPipelineLayoutCreateInfo layout = {.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
      .setLayoutCount = 2, .pSetLayouts = gpu->sets};
  CHECK(vkCreatePipelineLayout(device, &layout, NULL, &gpu->layout));

  if (!render_pass(gpu, format, false, &gpu->pass)) return false;
  const char *operation;
  VkResult result = scene_build_pipeline(device, VK_NULL_HANDLE, gpu->pass, gpu->layout,
                                         SHADER_SHAPED, 0, true, &gpu->pipeline, &operation);
  return success(result, operation);
}

static void drop_image(VkDevice device, struct image *image) {
  vkDestroyImageView(device, image->view, NULL);
  vkDestroyImage(device, image->handle, NULL);
  vkFreeMemory(device, image->memory, NULL);
  *image = (struct image){0};
}

static void drop_draw(VkDevice device, struct draw *draw) {
  drop_image(device, &draw->texture);
  if (draw->source) pixman_image_unref(draw->source);
  draw->source = NULL;
}

static void drop_staging(struct graphics *gpu) {
  if (gpu->mapped) vkUnmapMemory(gpu->device, gpu->allocation);
  vkDestroyBuffer(gpu->device, gpu->staging, NULL);
  vkFreeMemory(gpu->device, gpu->allocation, NULL);
  gpu->mapped = NULL;
  gpu->allocation = VK_NULL_HANDLE;
  gpu->staging = VK_NULL_HANDLE;
}

void vulkan_finish(struct graphics *gpu) {
  if (!gpu) return;
  VkDevice device = gpu->device;
  if (device) {
    vkDeviceWaitIdle(device);
    gpu->pending = false;
    dma_finish(gpu->formats);
    vk_clear_waits(gpu);
    free(gpu->waits);
    free(gpu->stages);
    free(gpu->reads);
    vkDestroySemaphore(device, gpu->ready, NULL);
    vkDestroyFence(device, gpu->completion, NULL);
    vkDestroyCommandPool(device, gpu->pool, NULL);
    vkDestroyFramebuffer(device, gpu->framebuffer, NULL);
    vkDestroyFramebuffer(device, gpu->linear_frame, NULL);
    drop_image(device, &gpu->fp16);
    vkDestroyPipeline(device, gpu->linear, NULL);
    vkDestroyPipeline(device, gpu->linear_color, NULL);
    vkDestroyPipeline(device, gpu->encode, NULL);
    vkDestroyRenderPass(device, gpu->linear_pass, NULL);
    vkDestroyRenderPass(device, gpu->hdr_pass, NULL);
    vkDestroyDescriptorPool(device, gpu->descriptors, NULL);
    for (unsigned i = 0; i < gpu->slots; i++) drop_draw(device, &gpu->draws[i]);
    drop_image(device, &gpu->target);
    drop_staging(gpu);
    vkDestroyPipeline(device, gpu->pipeline, NULL);
    vkDestroyPipeline(device, gpu->converted, NULL);
    vkDestroyRenderPass(device, gpu->pass, NULL);
    vkDestroyPipelineLayout(device, gpu->layout, NULL);
    vkDestroyDescriptorSetLayout(device, gpu->sets[0], NULL);
    vkDestroyDescriptorSetLayout(device, gpu->sets[1], NULL);
    vkDestroySampler(device, gpu->sampler, NULL);
    vkDestroyDevice(device, NULL);
  }
  if (gpu->instance) vkDestroyInstance(gpu->instance, NULL);
  free(gpu->draws);
  free(gpu);
}

struct graphics *vulkan_start(struct server *server) {
  struct graphics *gpu = calloc(1, sizeof *gpu);
  if (gpu && initialize(gpu)) {
    if (gpu->interop) gpu->formats = dma_start(server, gpu);
    return gpu;
  }
  vulkan_finish(gpu);
  fprintf(stderr, "native Vulkan unavailable, using Pixman\n");
  return NULL;
}

static bool allocate(struct graphics *gpu, VkMemoryRequirements requirements,
                     VkMemoryPropertyFlags flags, VkDeviceMemory *allocation) {
  for (unsigned i = 0; i < gpu->memory.memoryTypeCount; i++) {
    if (!(requirements.memoryTypeBits & (1u << i)) ||
        (gpu->memory.memoryTypes[i].propertyFlags & flags) != flags) continue;
    const VkMemoryAllocateInfo info = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = requirements.size, .memoryTypeIndex = i};
    CHECK(vkAllocateMemory(gpu->device, &info, NULL, allocation));
    return true;
  }
  return false;
}

static const VkImageSubresourceRange color_range = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};

static bool resize(struct graphics *gpu, struct image *image, uint32_t width, uint32_t height, bool output) {
  bool linear = image == &gpu->fp16;
  VkFormat pixel = linear ? VK_FORMAT_R16G16B16A16_SFLOAT : format;
  VkFramebuffer *frame = linear ? &gpu->linear_frame : &gpu->framebuffer;
  if (width == image->width && height == image->height) return true;
  if (!width || !height || width > gpu->limits.maxImageDimension2D || height > gpu->limits.maxImageDimension2D)
    return false;
  VkDevice device = gpu->device;
  if (output) {
    if (width > gpu->limits.maxFramebufferWidth || height > gpu->limits.maxFramebufferHeight ||
        width > gpu->limits.maxViewportDimensions[0] || height > gpu->limits.maxViewportDimensions[1]) return false;
    vkDestroyFramebuffer(device, *frame, NULL);
    *frame = VK_NULL_HANDLE;
  }
  drop_image(device, image);
  const VkImageCreateInfo info = {.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
      .format = pixel, .extent = {width, height, 1}, .mipLevels = 1, .arrayLayers = 1,
      .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
      .usage = linear ? VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT :
               output ? VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT :
                        VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT};
  CHECK(vkCreateImage(device, &info, NULL, &image->handle));
  VkMemoryRequirements requirements;
  vkGetImageMemoryRequirements(device, image->handle, &requirements);
  if (!allocate(gpu, requirements, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, &image->memory)) return false;
  CHECK(vkBindImageMemory(device, image->handle, image->memory, 0));
  const VkImageViewCreateInfo view = {.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
      .image = image->handle, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = pixel, .subresourceRange = color_range};
  CHECK(vkCreateImageView(device, &view, NULL, &image->view));
  image->width = width;
  image->height = height;
  if (output) {
    const VkFramebufferCreateInfo framebuffer = {.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
        .renderPass = linear ? gpu->linear_pass : gpu->pass, .attachmentCount = 1, .pAttachments = &image->view,
        .width = width, .height = height, .layers = 1};
    CHECK(vkCreateFramebuffer(device, &framebuffer, NULL, frame));
  }
  return true;
}

// The completion fence guards reuse of the command pool and staging
// allocation. A direct frame can remain in flight during event dispatch.
static bool reserve(struct graphics *gpu, unsigned count, VkDeviceSize bytes) {
  VkDevice device = gpu->device;
  if (!vk_frame_wait(gpu)) return false;
  vk_clear_waits(gpu);
  CHECK(vkResetCommandPool(device, gpu->pool, 0));
  if (gpu->descriptors) CHECK(vkResetDescriptorPool(device, gpu->descriptors, 0));
  if (count > gpu->slots) {
    struct draw *draws = realloc(gpu->draws, count * sizeof *draws);
    if (!draws) return false;
    memset(draws + gpu->slots, 0, (count - gpu->slots) * sizeof *draws);
    gpu->draws = draws;
    gpu->slots = count;
    free(gpu->waits);
    free(gpu->stages);
    free(gpu->reads);
    gpu->waits = calloc(count + 1, sizeof *gpu->waits);
    gpu->stages = calloc(count + 1, sizeof *gpu->stages);
    gpu->reads = calloc(count, sizeof *gpu->reads);
    vkDestroyDescriptorPool(device, gpu->descriptors, NULL);
    gpu->descriptors = VK_NULL_HANDLE;
    const VkDescriptorPoolSize sizes[] = {{VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, count * 2},
                                         {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, count}};
    const VkDescriptorPoolCreateInfo info = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
        .maxSets = count * 2, .poolSizeCount = 2, .pPoolSizes = sizes};
    CHECK(vkCreateDescriptorPool(device, &info, NULL, &gpu->descriptors));
  }
  if (!gpu->waits || !gpu->stages || !gpu->reads) return false;
  for (unsigned i = count; i < gpu->used; i++) drop_draw(device, &gpu->draws[i]);
  gpu->used = count;
  if (bytes <= gpu->capacity) return true;
  drop_staging(gpu);
  const VkBufferCreateInfo buffer = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = bytes,
      .usage = VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT |
               VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT};
  CHECK(vkCreateBuffer(device, &buffer, NULL, &gpu->staging));
  VkMemoryRequirements requirements;
  vkGetBufferMemoryRequirements(device, gpu->staging, &requirements);
  if (!allocate(gpu, requirements, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                &gpu->allocation)) return false;
  CHECK(vkBindBufferMemory(device, gpu->staging, gpu->allocation, 0));
  void *mapped;
  CHECK(vkMapMemory(device, gpu->allocation, 0, bytes, 0, &mapped));
  gpu->mapped = mapped;
  gpu->capacity = bytes;
  return true;
}

static const VkImageSubresourceLayers color_layers = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};

// SHM snapshots and desktop rasters are immutable. A retained reference
// makes identity safe even if the allocator recycles the previous address.
// Geometry and opacity still get a fresh uniform block on every draw.
static bool upload(struct graphics *gpu, struct draw *draw, pixman_image_t *pixels, VkDeviceSize *offset) {
  if (draw->source == pixels) return true;
  uint32_t width = pixman_image_get_width(pixels), height = pixman_image_get_height(pixels);
  if (!resize(gpu, &draw->texture, width, height, false)) return false;
  VkCommandBuffer commands = gpu->commands;
  VkImageMemoryBarrier barrier = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
      .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
      .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .image = draw->texture.handle,
      .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .subresourceRange = color_range};
  vkCmdPipelineBarrier(commands, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                       0, 0, NULL, 0, NULL, 1, &barrier);
  const VkBufferImageCopy copy = {.bufferOffset = *offset, .imageSubresource = color_layers,
                                  .imageExtent = {width, height, 1}};
  const unsigned char *source = (const unsigned char *)pixman_image_get_data(pixels);
  for (uint32_t y = 0; y < height; y++) {
    memcpy(gpu->mapped + *offset, source + y * pixman_image_get_stride(pixels), width * 4);
    *offset += width * 4;
  }
  vkCmdCopyBufferToImage(commands, gpu->staging, barrier.image, barrier.newLayout, 1, &copy);
  barrier.oldLayout = barrier.newLayout;
  barrier.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
  barrier.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
  barrier.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
  vkCmdPipelineBarrier(commands, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
                       0, 0, NULL, 0, NULL, 1, &barrier);

  if (draw->source) pixman_image_unref(draw->source);
  draw->source = pixman_image_ref(pixels);
  return true;
}

static bool bind_sets(struct graphics *gpu, struct draw *draw, VkImageView image, VkDeviceSize uniforms, size_t length) {
  const VkDescriptorSetAllocateInfo sets = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
      .descriptorPool = gpu->descriptors, .descriptorSetCount = 2, .pSetLayouts = gpu->sets};
  CHECK(vkAllocateDescriptorSets(gpu->device, &sets, draw->sets));
  const VkDescriptorImageInfo texture = {gpu->sampler, image, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
  const VkDescriptorBufferInfo buffer = {gpu->staging, uniforms, length};
  VkWriteDescriptorSet writes[3];
  for (unsigned i = 0; i < 2; i++)
    writes[i] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = draw->sets[0], .dstBinding = i, .descriptorCount = 1,
        .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .pImageInfo = &texture};
  writes[2] = (VkWriteDescriptorSet){.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
      .dstSet = draw->sets[1], .descriptorCount = 1,
      .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = &buffer};
  vkUpdateDescriptorSets(gpu->device, 3, writes, 0, NULL);
  return true;
}

static bool bind_draw(struct graphics *gpu, struct draw *draw, const struct scene_draw *item,
                      VkDeviceSize uniforms, VkDeviceSize *offset, uint32_t width, uint32_t height) {
  const struct scene_view *view = item->view;
  pixman_image_t *pixels = view->buffer->image;
  struct texture *imported = pixman_image_get_destroy_data(pixels);
  if (imported) {
    if (draw->source) drop_draw(gpu->device, draw);
    unsigned before = gpu->read_count;
    if (!vk_acquire_image(gpu, imported->image, imported->wait != NULL)) return false;
    if (before != gpu->read_count)
      vk_foreign(gpu, imported->image, true, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_ACCESS_SHADER_READ_BIT);
  } else if (!upload(gpu, draw, pixels, offset)) return false;
  struct shaped_uniforms params = {.target = {width, height},
      .alpha = view->item.content.opacity, .opaque = pixman_image_get_format(pixels) == PIXMAN_x8r8g8b8};
  bool convert = color_uniforms(view, params.source_color, gpu->hdr_white);
  VkPipeline *pipeline = convert ? &gpu->converted : &gpu->pipeline;
  unsigned flags = convert ? SHADER_CLIENT_COLOR : 0;
  if (gpu->hdr_white) {
    pipeline = convert ? &gpu->linear_color : &gpu->linear;
    flags |= SHADER_LINEAR;
  }
  if (!*pipeline) {
    const char *operation;
    VkRenderPass pass = gpu->hdr_white ? gpu->linear_pass : gpu->pass;
    VkResult result = scene_build_pipeline(gpu->device, VK_NULL_HANDLE, pass, gpu->layout,
                                            SHADER_SHAPED, flags, true, pipeline, &operation);
    if (!success(result, operation)) return false;
  }
  draw->pipeline = *pipeline;
  float uv[8];
  if (!texture_mapping(item, imported && imported->inverted, uv, params.dst)) return false;
  memcpy(params.coords, uv, sizeof uv);
  memcpy(gpu->mapped + uniforms, &params, sizeof params);
  return bind_sets(gpu, draw, imported ? imported->image->image.view : draw->texture.view, uniforms, sizeof params);
}

static VkDeviceSize aligned(VkDeviceSize bytes, VkDeviceSize alignment) {
  return (bytes + alignment - 1) & ~(alignment - 1);
}

static bool compose(struct graphics *gpu, struct server *server, struct gpu_image *output, unsigned head) {
  if (!vk_frame_wait(gpu)) return false;
  struct rediwm_snap box = output ? server->heads[head].pixels : full_frame(server);
  const uint32_t width = box.width, height = box.height;
  if (!output && !resize(gpu, &gpu->target, width, height, true)) return false;
  bool hdr = gpu->hdr_white > 0;
  if (hdr && !resize(gpu, &gpu->fp16, width, height, true)) return false;
  const VkDeviceSize alignment = gpu->limits.minUniformBufferOffsetAlignment;
  const VkDeviceSize stride = aligned(sizeof(struct shaped_uniforms), alignment);
  const VkDeviceSize start = aligned(sizeof positions, alignment);
  const struct rediwm_snap damage = output ? box : server->damage;
  VkDeviceSize base = start + (hdr ? aligned(sizeof(struct encode_uniforms), alignment) : 0);
  VkDeviceSize bytes = base;
  unsigned count = 0;
  struct scene_draw *item;
  wl_array_for_each(item, &server->draws) {
    pixman_image_t *image = item->view->buffer->image;
    // One device allocation per texture plus the target and staging buffer.
    if (count + 2 >= gpu->limits.maxMemoryAllocationCount) return false;
    bytes += stride;
    if (!pixman_image_get_destroy_data(image) && draw_intersects(item, damage) &&
        (count >= gpu->used || gpu->draws[count].source != image))
      bytes += (VkDeviceSize)pixman_image_get_width(image) * pixman_image_get_height(image) * 4;
    count++;
  }
  const VkDeviceSize readback = output ? 0 : (VkDeviceSize)damage.width * damage.height * 4;
  if (!reserve(gpu, count + 1, bytes + readback)) return false;
  memcpy(gpu->mapped, positions, sizeof positions);
  VkCommandBuffer commands = gpu->commands;
  const VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
  CHECK(vkBeginCommandBuffer(commands, &begin));
  unsigned index = 0;
  VkDeviceSize offset = base + count * stride;
  wl_array_for_each(item, &server->draws) {
    struct draw *draw = &gpu->draws[index];
    if (draw_intersects(item, damage)) {
      struct scene_draw local = *item;
      local.target.x -= box.x;
      local.target.y -= box.y;
      if (!bind_draw(gpu, draw, &local, base + index * stride, &offset, width, height)) return false;
    } else {
      // An insertion can move an unrelated snapshot into this slot.
      if (draw->source && draw->source != item->view->buffer->image) drop_draw(gpu->device, draw);
      draw->pipeline = VK_NULL_HANDLE;
    }
    index++;
  }
  if (offset != bytes) return false;
  // The CPU output retains pixels outside the render area. The Vulkan
  // target can still start each frame with undefined contents.
  if (output) vk_foreign(gpu, output, true, VK_IMAGE_LAYOUT_GENERAL, VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT);
  const VkRect2D area = {.offset = {damage.x - box.x, damage.y - box.y}, .extent = {damage.width, damage.height}};
  const VkClearValue clear = {.color.float32 = {0, 0, 0, 1}};
  VkRenderPassBeginInfo render = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
      .renderPass = hdr ? gpu->linear_pass : gpu->pass, .renderArea = area,
      .framebuffer = hdr ? gpu->linear_frame : output ? output->framebuffer : gpu->framebuffer,
      .clearValueCount = 1, .pClearValues = &clear};
  vkCmdBeginRenderPass(commands, &render, VK_SUBPASS_CONTENTS_INLINE);
  VkPipeline bound = VK_NULL_HANDLE;
  vkCmdSetViewport(commands, 0, 1, &(VkViewport){0, 0, width, height, 0, 1});
  vkCmdSetScissor(commands, 0, 1, &area);
  vkCmdBindVertexBuffers(commands, 0, 1, &gpu->staging, &(VkDeviceSize){0});
  for (unsigned i = 0; i < count; i++) {
    if (!gpu->draws[i].pipeline) continue;
    if (bound != gpu->draws[i].pipeline) {
      bound = gpu->draws[i].pipeline;
      vkCmdBindPipeline(commands, VK_PIPELINE_BIND_POINT_GRAPHICS, bound);
    }
    vkCmdBindDescriptorSets(commands, VK_PIPELINE_BIND_POINT_GRAPHICS, gpu->layout, 0, 2, gpu->draws[i].sets, 0, NULL);
    vkCmdDraw(commands, 4, 1, 0, 0);
  }
  vkCmdEndRenderPass(commands);
  if (hdr) {
    struct encode_uniforms params = {.target = {width, height}, .mode = 1, .white = gpu->hdr_white / 10000.f,
        .adjust = {{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}};
    memcpy(gpu->mapped + start, &params, sizeof params);
    struct draw encode = {0};
    if (!bind_sets(gpu, &encode, gpu->fp16.view, start, sizeof params)) return false;
    render.renderPass = gpu->hdr_pass;
    render.framebuffer = output->framebuffer;
    vkCmdBeginRenderPass(commands, &render, VK_SUBPASS_CONTENTS_INLINE);
    vkCmdBindPipeline(commands, VK_PIPELINE_BIND_POINT_GRAPHICS, gpu->encode);
    vkCmdBindDescriptorSets(commands, VK_PIPELINE_BIND_POINT_GRAPHICS, gpu->layout, 0, 2, encode.sets, 0, NULL);
    vkCmdDraw(commands, 4, 1, 0, 0);
    vkCmdEndRenderPass(commands);
  }
  for (unsigned i = 0; i < gpu->read_count; i++)
    vk_foreign(gpu, gpu->reads[i], false, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_ACCESS_SHADER_READ_BIT);
  if (output) {
    vk_foreign(gpu, output, false, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT);
    CHECK(vkEndCommandBuffer(commands));
    return vk_submit_frame(gpu, server, output);
  }
  const VkBufferImageCopy copy = {.bufferOffset = bytes, .imageSubresource = color_layers,
                                  .imageOffset = {damage.x, damage.y, 0},
                                  .imageExtent = {damage.width, damage.height, 1}};
  vkCmdCopyImageToBuffer(commands, gpu->target.handle, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, gpu->staging, 1, &copy);
  const VkMemoryBarrier barrier = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
      .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT};
  vkCmdPipelineBarrier(commands, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                       0, 1, &barrier, 0, NULL, 0, NULL);
  CHECK(vkEndCommandBuffer(commands));
  if (!vk_submit_frame(gpu, server, NULL)) return false;
  int pitch = pixman_image_get_stride(server->output) / 4;
  uint32_t *dest = pixman_image_get_data(server->output) + damage.y * pitch + damage.x;
  for (int y = 0; y < damage.height; y++)
    memcpy(dest + y * pitch, gpu->mapped + bytes + y * damage.width * 4, damage.width * 4);
  return true;
}

bool vulkan_frame(struct server *server) {
  if (!server->graphics || server->graphics->disabled) return false;
  if (compose(server->graphics, server, NULL, 0)) return true;
  fprintf(stderr, "native Vulkan frame failed, using Pixman\n");
  server->graphics->disabled = true;
  server->damage = full_frame(server);
  return false;
}

bool gpu_render(struct server *server, struct gpu_image *target, unsigned head, struct rediwm_snap repair, float hdr_white) {
  struct graphics *gpu = server->graphics;
  if (!gpu_formats(gpu)) return false;
  gpu->hdr_white = hdr_white;
  bool ok = compose(gpu, server, target, head);
  gpu->hdr_white = 0;
  return ok;
}

// Software fallback and CPU capture can outlive the last GPU draw.
bool gpu_materialize(pixman_image_t *pixels) {
  struct texture *texture = pixman_image_get_destroy_data(pixels);
  if (!texture || texture->copied) return true;
  struct gpu_image *image = texture->image;
  struct graphics *gpu = image->gpu;
  unsigned width = image->image.width, height = image->image.height;
  if (!reserve(gpu, 1, (VkDeviceSize)width * height * 4) ||
      !vk_acquire_image(gpu, image, texture->wait != NULL)) return false;
  VkCommandBufferBeginInfo info = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
  CHECK(vkBeginCommandBuffer(gpu->commands, &info));
  vk_foreign(gpu, image, true, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_ACCESS_TRANSFER_READ_BIT);
  VkBufferImageCopy copy = {.imageSubresource = color_layers, .imageExtent = {width, height, 1}};
  vkCmdCopyImageToBuffer(gpu->commands, image->image.handle, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, gpu->staging, 1, &copy);
  vk_foreign(gpu, image, false, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_ACCESS_TRANSFER_READ_BIT);
  VkMemoryBarrier barrier = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
      .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT};
  vkCmdPipelineBarrier(gpu->commands, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                       0, 1, &barrier, 0, NULL, 0, NULL);
  CHECK(vkEndCommandBuffer(gpu->commands));
  if (!vk_submit_frame(gpu, NULL, NULL)) return false;
  for (unsigned y = 0; y < height; y++) {
    uint32_t *row = (uint32_t *)gpu->mapped + (texture->inverted ? height - 1 - y : y) * width;
    uint32_t *dest = pixman_image_get_data(pixels) + y * width;
    if (image->format == VK_FORMAT_B8G8R8A8_UNORM) memcpy(dest, row, width * 4);
    else for (unsigned x = 0; x < width; x++)
      dest[x] = (row[x] & 0xff00ff00) | ((row[x] & 0xff) << 16) | ((row[x] >> 16) & 0xff);
  }
  texture->copied = true;
  return true;
}
