// DMA-BUF implicit synchronization support. A missing kernel interface
// disables the Vulkan pass, which requires explicit fence exchange.
#pragma once
#include <errno.h>
#include <stdbool.h>
#include <sys/ioctl.h>
#if __has_include(<linux/dma-buf.h>)
#include <linux/dma-buf.h>
#endif
static inline int dmabuf_export_fence(int fd, bool write_access) {
#ifdef DMA_BUF_IOCTL_EXPORT_SYNC_FILE
    struct dma_buf_export_sync_file request = {.flags = write_access ? DMA_BUF_SYNC_WRITE : DMA_BUF_SYNC_READ, .fd = -1};
    int result;
    do result = ioctl(fd, DMA_BUF_IOCTL_EXPORT_SYNC_FILE, &request); while (result < 0 && errno == EINTR);
    return result < 0 ? -1 : request.fd;
#else
    (void)fd; (void)write_access;
    return -1;
#endif
}
static inline bool dmabuf_import_fence(int fd, int fence, bool write_access) {
#ifdef DMA_BUF_IOCTL_IMPORT_SYNC_FILE
    struct dma_buf_import_sync_file request = {.flags = write_access ? DMA_BUF_SYNC_WRITE : DMA_BUF_SYNC_READ, .fd = fence};
    int result;
    do result = ioctl(fd, DMA_BUF_IOCTL_IMPORT_SYNC_FILE, &request); while (result < 0 && errno == EINTR);
    return result == 0;
#else
    (void)fd; (void)fence; (void)write_access;
    return false;
#endif
}
