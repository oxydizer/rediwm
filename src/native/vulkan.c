// Offscreen SHM path. Use the scene pass's actual SPIR-V, alpha blend,
// texture mapping and quad. Output remains CPU-readable for both backends.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "vulkan.h"
#include "texture_mapping.h"
#include "../vk/pipeline_build.h"

struct image {
  VkImage handle;
  VkDeviceMemory memory;
  VkImageView view;
  uint32_t width, height;
};

struct draw {
  struct image texture;
  VkPipeline pipeline;
  pixman_image_t *source;
  VkDescriptorSet sets[2];
};

struct graphics {
  VkInstance instance;
  VkDevice device;
  VkPhysicalDeviceMemoryProperties memory;
  VkPhysicalDeviceLimits limits;
  VkQueue queue;
  VkCommandPool pool;
  VkCommandBuffer commands;
  VkDescriptorPool descriptors;
  VkDescriptorSetLayout sets[2];
  VkPipelineLayout layout;
  VkSampler sampler;
  VkRenderPass pass;
  VkPipeline pipeline, converted;
  struct image target;
  VkFramebuffer framebuffer;
  VkBuffer staging;
  VkDeviceMemory allocation;
  unsigned char *mapped;
  VkDeviceSize capacity;
  struct draw *draws;
  unsigned slots, used;
};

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
  const VkDeviceCreateInfo info = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1, .pQueueCreateInfos = &queue};
  VkDevice device;
  CHECK(vkCreateDevice(physical, &info, NULL, &device));
  gpu->device = device;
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

  const VkAttachmentDescription attachment = {.format = format, .samples = VK_SAMPLE_COUNT_1_BIT,
      .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
      .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE, .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
      .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED, .finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL};
  const VkAttachmentReference color = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
  const VkSubpassDescription subpass = {.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
      .colorAttachmentCount = 1, .pColorAttachments = &color};
  const VkSubpassDependency transfer = {.srcSubpass = 0, .dstSubpass = VK_SUBPASS_EXTERNAL,
      .srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, .dstStageMask = VK_PIPELINE_STAGE_TRANSFER_BIT,
      .srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT};
  const VkRenderPassCreateInfo render = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
      .attachmentCount = 1, .pAttachments = &attachment, .subpassCount = 1, .pSubpasses = &subpass,
      .dependencyCount = 1, .pDependencies = &transfer};
  CHECK(vkCreateRenderPass(device, &render, NULL, &gpu->pass));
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
    vkDestroyCommandPool(device, gpu->pool, NULL);
    vkDestroyFramebuffer(device, gpu->framebuffer, NULL);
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

struct graphics *vulkan_start(void) {
  struct graphics *gpu = calloc(1, sizeof *gpu);
  if (gpu && initialize(gpu)) return gpu;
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
  if (width == image->width && height == image->height) return true;
  if (!width || !height || width > gpu->limits.maxImageDimension2D || height > gpu->limits.maxImageDimension2D)
    return false;
  VkDevice device = gpu->device;
  if (output) {
    if (width > gpu->limits.maxFramebufferWidth || height > gpu->limits.maxFramebufferHeight ||
        width > gpu->limits.maxViewportDimensions[0] || height > gpu->limits.maxViewportDimensions[1]) return false;
    vkDestroyFramebuffer(device, gpu->framebuffer, NULL);
    gpu->framebuffer = VK_NULL_HANDLE;
  }
  drop_image(device, image);
  const VkImageCreateInfo info = {.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
      .format = format, .extent = {width, height, 1}, .mipLevels = 1, .arrayLayers = 1,
      .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
      .usage = output ? VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT :
                        VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT};
  CHECK(vkCreateImage(device, &info, NULL, &image->handle));
  VkMemoryRequirements requirements;
  vkGetImageMemoryRequirements(device, image->handle, &requirements);
  if (!allocate(gpu, requirements, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, &image->memory)) return false;
  CHECK(vkBindImageMemory(device, image->handle, image->memory, 0));
  const VkImageViewCreateInfo view = {.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
      .image = image->handle, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = format, .subresourceRange = color_range};
  CHECK(vkCreateImageView(device, &view, NULL, &image->view));
  image->width = width;
  image->height = height;
  if (output) {
    const VkFramebufferCreateInfo framebuffer = {.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
        .renderPass = gpu->pass, .attachmentCount = 1, .pAttachments = &image->view,
        .width = width, .height = height, .layers = 1};
    CHECK(vkCreateFramebuffer(device, &framebuffer, NULL, &gpu->framebuffer));
  }
  return true;
}

// The synchronous readback retires all frame resources together. Keep
// allocations between submissions, including across idle periods.
static bool reserve(struct graphics *gpu, unsigned count, VkDeviceSize bytes) {
  VkDevice device = gpu->device;
  CHECK(vkResetCommandPool(device, gpu->pool, 0));
  if (gpu->descriptors) CHECK(vkResetDescriptorPool(device, gpu->descriptors, 0));
  if (count > gpu->slots) {
    struct draw *draws = realloc(gpu->draws, count * sizeof *draws);
    if (!draws) return false;
    memset(draws + gpu->slots, 0, (count - gpu->slots) * sizeof *draws);
    gpu->draws = draws;
    gpu->slots = count;
    vkDestroyDescriptorPool(device, gpu->descriptors, NULL);
    gpu->descriptors = VK_NULL_HANDLE;
    const VkDescriptorPoolSize sizes[] = {{VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, count * 2},
                                         {VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, count}};
    const VkDescriptorPoolCreateInfo info = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
        .maxSets = count * 2, .poolSizeCount = 2, .pPoolSizes = sizes};
    CHECK(vkCreateDescriptorPool(device, &info, NULL, &gpu->descriptors));
  }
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

static bool bind_draw(struct graphics *gpu, struct draw *draw, const struct scene_draw *item,
                      VkDeviceSize uniforms, VkDeviceSize *offset) {
  const struct scene_view *view = item->view;
  pixman_image_t *pixels = view->buffer->image;
  if (!upload(gpu, draw, pixels, offset)) return false;
  struct shaped_uniforms params = {.target = {gpu->target.width, gpu->target.height},
      .alpha = view->item.content.opacity, .opaque = pixman_image_get_format(pixels) == PIXMAN_x8r8g8b8};
  bool convert = color_uniforms(view, params.source_color);
  if (convert && !gpu->converted) {
    const char *operation;
    VkResult result = scene_build_pipeline(gpu->device, VK_NULL_HANDLE, gpu->pass, gpu->layout,
                                           SHADER_SHAPED, SHADER_CLIENT_COLOR, true, &gpu->converted, &operation);
    if (!success(result, operation)) return false;
  }
  draw->pipeline = convert ? gpu->converted : gpu->pipeline;
  float uv[8];
  if (!texture_mapping(item, false, uv, params.dst)) return false;
  memcpy(params.coords, uv, sizeof uv);
  memcpy(gpu->mapped + uniforms, &params, sizeof params);
  const VkDescriptorSetAllocateInfo sets = {.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
      .descriptorPool = gpu->descriptors, .descriptorSetCount = 2, .pSetLayouts = gpu->sets};
  CHECK(vkAllocateDescriptorSets(gpu->device, &sets, draw->sets));
  const VkDescriptorImageInfo texture = {gpu->sampler, draw->texture.view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
  const VkDescriptorBufferInfo buffer = {gpu->staging, uniforms, sizeof params};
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

static VkDeviceSize aligned(VkDeviceSize bytes, VkDeviceSize alignment) {
  return (bytes + alignment - 1) & ~(alignment - 1);
}

static bool compose(struct graphics *gpu, struct server *server) {
  const uint32_t width = pixman_image_get_width(server->output), height = pixman_image_get_height(server->output);
  if (!resize(gpu, &gpu->target, width, height, true)) return false;
  const VkDeviceSize alignment = gpu->limits.minUniformBufferOffsetAlignment;
  const VkDeviceSize stride = aligned(sizeof(struct shaped_uniforms), alignment);
  const VkDeviceSize start = aligned(sizeof positions, alignment);
  const struct rediwm_snap damage = server->damage;
  VkDeviceSize bytes = start;
  unsigned count = 0;
  struct scene_draw *item;
  wl_array_for_each(item, &server->draws) {
    pixman_image_t *image = item->view->buffer->image;
    // One device allocation per texture plus the target and staging buffer.
    if (count + 2 >= gpu->limits.maxMemoryAllocationCount) return false;
    bytes += stride;
    if (draw_intersects(item, damage) && (count >= gpu->used || gpu->draws[count].source != image))
      bytes += (VkDeviceSize)pixman_image_get_width(image) * pixman_image_get_height(image) * 4;
    count++;
  }
  const VkDeviceSize readback = (VkDeviceSize)damage.width * damage.height * 4;
  if (!reserve(gpu, count, bytes + readback)) return false;
  memcpy(gpu->mapped, positions, sizeof positions);
  VkCommandBuffer commands = gpu->commands;
  const VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
  CHECK(vkBeginCommandBuffer(commands, &begin));
  unsigned index = 0;
  VkDeviceSize offset = start + count * stride;
  wl_array_for_each(item, &server->draws) {
    struct draw *draw = &gpu->draws[index];
    if (draw_intersects(item, damage)) {
      if (!bind_draw(gpu, draw, item, start + index * stride, &offset)) return false;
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
  const VkRect2D area = {.offset = {damage.x, damage.y}, .extent = {damage.width, damage.height}};
  const VkClearValue clear = {.color.float32 = {0, 0, 0, 1}};
  const VkRenderPassBeginInfo render = {.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
      .renderPass = gpu->pass, .framebuffer = gpu->framebuffer, .renderArea = area,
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
  const VkBufferImageCopy copy = {.bufferOffset = bytes, .imageSubresource = color_layers,
                                  .imageOffset = {damage.x, damage.y, 0},
                                  .imageExtent = {damage.width, damage.height, 1}};
  vkCmdCopyImageToBuffer(commands, gpu->target.handle, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, gpu->staging, 1, &copy);
  const VkMemoryBarrier barrier = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
      .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT};
  vkCmdPipelineBarrier(commands, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                       0, 1, &barrier, 0, NULL, 0, NULL);
  CHECK(vkEndCommandBuffer(commands));
  const VkSubmitInfo submit = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &commands};
  CHECK(vkQueueSubmit(gpu->queue, 1, &submit, VK_NULL_HANDLE));
  CHECK(vkQueueWaitIdle(gpu->queue));
  int pitch = pixman_image_get_stride(server->output) / 4;
  uint32_t *dest = pixman_image_get_data(server->output) + damage.y * pitch + damage.x;
  for (int y = 0; y < damage.height; y++)
    memcpy(dest + y * pitch, gpu->mapped + bytes + y * damage.width * 4, damage.width * 4);
  return true;
}

bool vulkan_frame(struct server *server) {
  if (!server->graphics) return false;
  if (compose(server->graphics, server)) return true;
  fprintf(stderr, "native Vulkan frame failed, using Pixman\n");
  vulkan_finish(server->graphics);
  server->graphics = NULL;
  server->damage = full_frame(server);
  return false;
}
