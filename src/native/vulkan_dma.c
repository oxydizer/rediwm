// Vulkan external memory and sync-file ownership for native RGB buffers.
#define _POSIX_C_SOURCE 200809L
#include <drm_fourcc.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "vulkan_dma.h"
#include "../vk/dma_layout.h"
#include "../platform/dmabuf_sync.h"

static const char *extensions[] = {
  VK_KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME, VK_EXT_EXTERNAL_MEMORY_DMA_BUF_EXTENSION_NAME,
  VK_EXT_IMAGE_DRM_FORMAT_MODIFIER_EXTENSION_NAME, VK_EXT_QUEUE_FAMILY_FOREIGN_EXTENSION_NAME,
  VK_EXT_PHYSICAL_DEVICE_DRM_EXTENSION_NAME, VK_KHR_EXTERNAL_SEMAPHORE_FD_EXTENSION_NAME,
  VK_KHR_IMAGE_FORMAT_LIST_EXTENSION_NAME,
};

bool vk_dma_configure(struct graphics *gpu, VkPhysicalDevice physical, VkDeviceCreateInfo *info) {
  uint32_t count = 0;
  if (vkEnumerateDeviceExtensionProperties(physical, NULL, &count, NULL) != VK_SUCCESS) return false;
  VkExtensionProperties *available = calloc(count, sizeof *available);
  if (!available) return false;
  bool ok = vkEnumerateDeviceExtensionProperties(physical, NULL, &count, available) == VK_SUCCESS;
  for (size_t i = 0; ok && i < sizeof extensions / sizeof *extensions; i++) {
    unsigned j = 0;
    while (j < count && strcmp(available[j].extensionName, extensions[i])) j++;
    if (j == count) ok = false;
  }
  free(available);
  if (!ok) return false;
  VkPhysicalDeviceDrmPropertiesEXT drm = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRM_PROPERTIES_EXT};
  VkPhysicalDeviceProperties2 properties = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drm};
  vkGetPhysicalDeviceProperties2(physical, &properties);
  if (!drm.hasRender) return false;
  snprintf(gpu->node, sizeof gpu->node, "/dev/dri/renderD%lld", (long long)drm.renderMinor);
  struct stat node;
  if (stat(gpu->node, &node) || !S_ISCHR(node.st_mode)) return false;
  const VkPhysicalDeviceExternalSemaphoreInfo query = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO,
    .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT};
  VkExternalSemaphoreProperties caps = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_SEMAPHORE_PROPERTIES};
  vkGetPhysicalDeviceExternalSemaphoreProperties(physical, &query, &caps);
  if (!(caps.externalSemaphoreFeatures & VK_EXTERNAL_SEMAPHORE_FEATURE_EXPORTABLE_BIT) ||
      !(caps.externalSemaphoreFeatures & VK_EXTERNAL_SEMAPHORE_FEATURE_IMPORTABLE_BIT)) return false;
  info->enabledExtensionCount = sizeof extensions / sizeof *extensions;
  info->ppEnabledExtensionNames = extensions;
  return true;
}

bool vk_dma_init(struct graphics *gpu) {
  gpu->fd_properties = (PFN_vkGetMemoryFdPropertiesKHR)vkGetDeviceProcAddr(gpu->device, "vkGetMemoryFdPropertiesKHR");
  gpu->export_fence = (PFN_vkGetSemaphoreFdKHR)vkGetDeviceProcAddr(gpu->device, "vkGetSemaphoreFdKHR");
  gpu->import_fence = (PFN_vkImportSemaphoreFdKHR)vkGetDeviceProcAddr(gpu->device, "vkImportSemaphoreFdKHR");
  VkExportSemaphoreCreateInfo external = {.sType = VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO,
      .handleTypes = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT};
  VkSemaphoreCreateInfo info = {.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &external};
  return gpu->fd_properties && gpu->export_fence && gpu->import_fence &&
         vkCreateSemaphore(gpu->device, &info, NULL, &gpu->ready) == VK_SUCCESS;
}

struct dma_formats *gpu_formats(struct graphics *gpu) {
  return gpu && !gpu->disabled ? gpu->formats : NULL;
}

static VkImageUsageFlags usage(bool target) {
  return VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
      (target ? VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT : VK_IMAGE_USAGE_SAMPLED_BIT);
}

static bool importable(struct graphics *gpu, VkFormat format, uint64_t modifier, bool target,
                       uint32_t width, uint32_t height) {
  VkPhysicalDeviceImageDrmFormatModifierInfoEXT layout = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT,
      .drmFormatModifier = modifier, .sharingMode = VK_SHARING_MODE_EXCLUSIVE};
  VkPhysicalDeviceExternalImageFormatInfo external = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,
      .pNext = &layout, .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
  VkPhysicalDeviceImageFormatInfo2 info = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
      .pNext = &external, .format = format, .type = VK_IMAGE_TYPE_2D,
      .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT, .usage = usage(target)};
  VkExternalImageFormatProperties memory = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES};
  VkImageFormatProperties2 props = {.sType = VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2, .pNext = &memory};
  return vkGetPhysicalDeviceImageFormatProperties2(gpu->physical, &info, &props) == VK_SUCCESS &&
      (memory.externalMemoryProperties.externalMemoryFeatures & VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT) &&
      width <= props.imageFormatProperties.maxExtent.width && height <= props.imageFormatProperties.maxExtent.height;
}

const char *gpu_enumerate(struct graphics *gpu, struct dma_formats *formats) {
  const uint32_t rgb[] = {DRM_FORMAT_XRGB8888, DRM_FORMAT_ARGB8888, DRM_FORMAT_XBGR8888, DRM_FORMAT_ABGR8888};
  for (unsigned i = 0; i < sizeof rgb / sizeof *rgb; i++) {
    VkDrmFormatModifierPropertiesListEXT list;
    VkFormat format = drm_format(rgb[i]);
    if (!attachment_modifiers(gpu->physical, format, &list)) continue;
    bool ok = true;
    for (unsigned j = 0; ok && j < list.drmFormatModifierCount; j++) {
      VkDrmFormatModifierPropertiesEXT *entry = &list.pDrmFormatModifierProperties[j];
      uint64_t modifier = entry->drmFormatModifier;
      if (entry->drmFormatModifierPlaneCount <= DMA_PLANES && importable(gpu, format, modifier, false, 1, 1))
        ok = dma_offer(formats, rgb[i], modifier);
    }
    free(list.pDrmFormatModifierProperties);
    if (!ok) return NULL;
  }
  return gpu->node;
}

bool vk_frame_wait(struct graphics *gpu) {
  if (!gpu->pending) return true;
  if (vkWaitForFences(gpu->device, 1, &gpu->completion, VK_TRUE, UINT64_MAX) != VK_SUCCESS) return false;
  gpu->pending = false;
  return true;
}

void gpu_drop(struct gpu_image *target) {
  if (!target) return;
  struct graphics *gpu = target->gpu;
  vk_frame_wait(gpu);
  vkDestroyFramebuffer(gpu->device, target->framebuffer, NULL);
  vkDestroyImageView(gpu->device, target->image.view, NULL);
  vkDestroyImage(gpu->device, target->image.handle, NULL);
  vkFreeMemory(gpu->device, target->image.memory, NULL);
  close(target->fd);
  free(target);
}

static bool bind_image(struct gpu_image *target) {
  struct graphics *gpu = target->gpu;
  VkMemoryRequirements req;
  vkGetImageMemoryRequirements(gpu->device, target->image.handle, &req);
  VkMemoryFdPropertiesKHR props = {.sType = VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR};
  if (gpu->fd_properties(gpu->device, VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
                         target->fd, &props) != VK_SUCCESS) return false;
  uint32_t bits = props.memoryTypeBits & req.memoryTypeBits;
  if (!bits) return false;
  VkMemoryDedicatedAllocateInfo dedicated = {.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
      .image = target->image.handle};
  VkImportMemoryFdInfoKHR imported = {.sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR, .pNext = &dedicated,
      .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, .fd = fcntl(target->fd, F_DUPFD_CLOEXEC, 0)};
  if (imported.fd < 0) return false;
  VkMemoryAllocateInfo info = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .pNext = &imported,
      .allocationSize = req.size, .memoryTypeIndex = __builtin_ctz(bits)};
  if (vkAllocateMemory(gpu->device, &info, NULL, &target->image.memory) != VK_SUCCESS) {
    close(imported.fd);
    return false;
  }
  return vkBindImageMemory(gpu->device, target->image.handle, target->image.memory, 0) == VK_SUCCESS;
}

struct gpu_image *gpu_import(struct graphics *gpu, const struct dma_layout *dma, bool output) {
  VkFormat format = drm_format(dma->format);
  if (!gpu->interop || format == VK_FORMAT_UNDEFINED || dma->modifier == DRM_FORMAT_MOD_INVALID ||
      !importable(gpu, format, dma->modifier, output, dma->width, dma->height)) return NULL;
  VkDrmFormatModifierPropertiesListEXT list;
  if (!attachment_modifiers(gpu->physical, format, &list)) return NULL;
  unsigned planes = 0;
  for (unsigned i = 0; i < list.drmFormatModifierCount; i++)
    if (list.pDrmFormatModifierProperties[i].drmFormatModifier == dma->modifier)
      planes = list.pDrmFormatModifierProperties[i].drmFormatModifierPlaneCount;
  free(list.pDrmFormatModifierProperties);
  if (!planes || planes != dma->planes || planes > DMA_PLANES) return NULL;
  if (!vk_shared_backing(dma->modifier, planes, dma->fd)) return NULL;
  VkSubresourceLayout layouts[DMA_PLANES] = {0};
  for (unsigned i = 0; i < planes; i++) {
    layouts[i].offset = dma->offset[i];
    layouts[i].rowPitch = dma->stride[i];
  }
  struct gpu_image *target = calloc(1, sizeof *target);
  if (!target) return NULL;
  target->gpu = gpu;
  target->format = format;
  target->fd = fcntl(dma->fd[0], F_DUPFD_CLOEXEC, 0);
  if (target->fd < 0) goto failed;
  VkImageDrmFormatModifierExplicitCreateInfoEXT layout = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
      .drmFormatModifier = dma->modifier, .drmFormatModifierPlaneCount = planes, .pPlaneLayouts = layouts};
  VkExternalMemoryImageCreateInfo external = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
      .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, .pNext = &layout};
  VkImageCreateInfo info = {.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .pNext = &external,
      .imageType = VK_IMAGE_TYPE_2D, .format = format, .extent = {dma->width, dma->height, 1}, .mipLevels = 1,
      .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .usage = usage(output),
      .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT};
  if (vkCreateImage(gpu->device, &info, NULL, &target->image.handle) != VK_SUCCESS || !bind_image(target)) goto failed;
  VkImageViewCreateInfo view = {.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = target->image.handle,
      .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = format, .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
  if (vkCreateImageView(gpu->device, &view, NULL, &target->image.view) != VK_SUCCESS) goto failed;
  target->image.width = dma->width;
  target->image.height = dma->height;
  if (output) {
    bool hdr = dma->format == DRM_FORMAT_XRGB2101010;
    if (hdr && !vk_hdr_init(gpu)) goto failed;
    VkFramebufferCreateInfo framebuffer = {.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
        .renderPass = hdr ? gpu->hdr_pass : gpu->pass, .attachmentCount = 1, .pAttachments = &target->image.view,
        .width = dma->width, .height = dma->height, .layers = 1};
    if (vkCreateFramebuffer(gpu->device, &framebuffer, NULL, &target->framebuffer) != VK_SUCCESS) goto failed;
  }
  return target;
failed:
  gpu_drop(target);
  return NULL;
}

void vk_foreign(struct graphics *gpu, struct gpu_image *target, bool acquire, VkImageLayout layout,
                VkAccessFlags access) {
  VkImageMemoryBarrier barrier = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
      .srcAccessMask = acquire ? 0 : access, .dstAccessMask = acquire ? access : 0,
      .oldLayout = acquire ? VK_IMAGE_LAYOUT_GENERAL : layout,
      .newLayout = acquire ? layout : VK_IMAGE_LAYOUT_GENERAL,
      .srcQueueFamilyIndex = acquire ? VK_QUEUE_FAMILY_FOREIGN_EXT : gpu->family,
      .dstQueueFamilyIndex = acquire ? gpu->family : VK_QUEUE_FAMILY_FOREIGN_EXT,
      .image = target->image.handle, .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
  vkCmdPipelineBarrier(gpu->commands, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                       0, 0, NULL, 0, NULL, 1, &barrier);
}

void vk_clear_waits(struct graphics *gpu) {
  while (gpu->waiting) vkDestroySemaphore(gpu->device, gpu->waits[--gpu->waiting], NULL);
  gpu->read_count = 0;
}

static bool import_wait(struct graphics *gpu, struct gpu_image *image, bool write) {
  int fd = dmabuf_export_fence(image->fd, write);
  if (fd < 0) return false;
  VkSemaphoreCreateInfo create = {.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO};
  VkSemaphore wait;
  if (vkCreateSemaphore(gpu->device, &create, NULL, &wait) != VK_SUCCESS) {
    close(fd);
    return false;
  }
  VkImportSemaphoreFdInfoKHR info = {.sType = VK_STRUCTURE_TYPE_IMPORT_SEMAPHORE_FD_INFO_KHR,
      .semaphore = wait, .flags = VK_SEMAPHORE_IMPORT_TEMPORARY_BIT,
      .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT, .fd = fd};
  if (gpu->import_fence(gpu->device, &info) != VK_SUCCESS) {
    close(fd);
    vkDestroySemaphore(gpu->device, wait, NULL);
    return false;
  }
  gpu->stages[gpu->waiting] = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
  gpu->waits[gpu->waiting++] = wait;
  return true;
}

bool vk_acquire_image(struct graphics *gpu, struct gpu_image *image, bool explicit_sync) {
  for (unsigned i = 0; i < gpu->read_count; i++) if (gpu->reads[i] == image) return true;
  if (!explicit_sync && !import_wait(gpu, image, false)) return false;
  gpu->reads[gpu->read_count++] = image;
  return true;
}

bool vk_submit_frame(struct graphics *gpu, struct server *server, struct gpu_image *output) {
  if (output && !import_wait(gpu, output, true)) return false;
  VkSubmitInfo submit = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .waitSemaphoreCount = gpu->waiting, .pWaitSemaphores = gpu->waits, .pWaitDstStageMask = gpu->stages,
      .commandBufferCount = 1, .pCommandBuffers = &gpu->commands,
      .signalSemaphoreCount = output ? 1 : 0, .pSignalSemaphores = &gpu->ready};
  if (vkResetFences(gpu->device, 1, &gpu->completion) != VK_SUCCESS ||
      vkQueueSubmit(gpu->queue, 1, &submit, gpu->completion) != VK_SUCCESS) return false;
  gpu->pending = true;
  if (!output) return vk_frame_wait(gpu);
  VkSemaphoreGetFdInfoKHR info = {.sType = VK_STRUCTURE_TYPE_SEMAPHORE_GET_FD_INFO_KHR,
      .semaphore = gpu->ready, .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT};
  int fd;
  if (gpu->export_fence(gpu->device, &info, &fd) != VK_SUCCESS) {
    vk_frame_wait(gpu);
    gpu->disabled = true;
    return false;
  }
  return dma_publish(server, output->fd, fd) || vk_frame_wait(gpu);
}
