#pragma once
#include <vulkan/vulkan.h>
#include "dmabuf.h"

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
  VkPhysicalDevice physical;
  unsigned family;
  VkFence completion;
  VkSemaphore ready;
  VkSemaphore *waits;
  VkPipelineStageFlags *stages;
  unsigned waiting;
  struct gpu_image **reads;
  unsigned read_count;
  bool pending, disabled, interop;
  char node[128];
  struct dma_formats *formats;
  PFN_vkGetMemoryFdPropertiesKHR fd_properties;
  PFN_vkGetSemaphoreFdKHR export_fence;
  PFN_vkImportSemaphoreFdKHR import_fence;
  VkPhysicalDeviceMemoryProperties memory;
  VkPhysicalDeviceLimits limits;
  VkQueue queue;
  VkCommandPool pool;
  VkCommandBuffer commands;
  VkDescriptorPool descriptors;
  VkDescriptorSetLayout sets[2];
  VkPipelineLayout layout;
  VkSampler sampler;
  VkRenderPass pass, linear_pass, hdr_pass;
  VkPipeline linear, linear_color, encode;
  struct image fp16;
  VkFramebuffer linear_frame;
  float hdr_white;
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

struct gpu_image {
  struct graphics *gpu;
  struct image image;
  VkFramebuffer framebuffer;
  VkFormat format;
  int fd;
};

bool vk_hdr_init(struct graphics *);
bool vk_dma_configure(struct graphics *, VkPhysicalDevice, VkDeviceCreateInfo *);
bool vk_dma_init(struct graphics *);
void vk_clear_waits(struct graphics *);
bool vk_acquire_image(struct graphics *, struct gpu_image *, bool explicit_sync);
bool vk_submit_frame(struct graphics *, struct server *, struct gpu_image *);
bool vk_frame_wait(struct graphics *);
void vk_foreign(struct graphics *, struct gpu_image *, bool acquire, VkImageLayout layout, VkAccessFlags access);
