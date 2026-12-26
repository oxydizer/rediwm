// Noninstalled probe for the two native headless GPU renderers. Intercept
// only the readback and submission calls of the private process under test.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <vulkan/vulkan.h>

static bool fail;
static bool rejected_bgra;

static void measure(const char *api, int x, int y, unsigned width, unsigned height) {
  fprintf(stderr, "readback %s %d %d %u %u\n", api, x, y, width, height);
  if (x == 1 && y == 1 && width == 1 && height == 1 && getenv("REDIWM_TEST_READBACK_FAIL")) fail = true;
}

void glReadPixels(GLint x, GLint y, GLsizei width, GLsizei height, GLenum format, GLenum type, void *pixels) {
  PFNGLREADPIXELSPROC read_pixels = (PFNGLREADPIXELSPROC)dlsym(RTLD_NEXT, "glReadPixels");
  if (format == GL_BGRA_EXT && getenv("REDIWM_TEST_REJECT_BGRA")) {
    rejected_bgra = true;
    fprintf(stderr, "rejected BGRA\n");
    return;
  }
  measure("gles", x, y, width, height);
  read_pixels(x, y, width, height, format, type, pixels);
}

GLenum glGetError(void) {
  PFNGLGETERRORPROC get_error = (PFNGLGETERRORPROC)dlsym(RTLD_NEXT, "glGetError");
  GLenum result = get_error();
  if (rejected_bgra) {
    rejected_bgra = false;
    return GL_INVALID_OPERATION;
  }
  if (!fail) return result;
  fail = false;
  return GL_OUT_OF_MEMORY;
}

void vkCmdCopyImageToBuffer(VkCommandBuffer commands, VkImage image, VkImageLayout layout, VkBuffer buffer,
                            uint32_t count, const VkBufferImageCopy *copies) {
  PFN_vkCmdCopyImageToBuffer copy = (PFN_vkCmdCopyImageToBuffer)dlsym(RTLD_NEXT, "vkCmdCopyImageToBuffer");
  for (uint32_t i = 0; i < count; i++) {
    const VkBufferImageCopy *region = &copies[i];
    measure("vulkan", region->imageOffset.x, region->imageOffset.y, region->imageExtent.width, region->imageExtent.height);
  }
  copy(commands, image, layout, buffer, count, copies);
}

VkResult vkQueueSubmit(VkQueue queue, uint32_t count, const VkSubmitInfo *submits, VkFence fence) {
  PFN_vkQueueSubmit submit = (PFN_vkQueueSubmit)dlsym(RTLD_NEXT, "vkQueueSubmit");
  if (!fail) return submit(queue, count, submits, fence);
  fail = false;
  return VK_ERROR_OUT_OF_HOST_MEMORY;
}
