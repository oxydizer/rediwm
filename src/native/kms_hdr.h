#pragma once
#include "kms_connectors.h"
#include "desktop.h"

struct kms_hdr;
struct kms_hdr *kms_hdr_create(int fd, const struct kms_path *path, struct hdr_limits *limits);
// Whether Settings can offer HDR: the display and the driver both have it.
bool kms_hdr_offered(int fd, uint32_t connector);
bool kms_hdr_submit(struct kms_hdr *, uint32_t fb, void *page_flip);
bool kms_hdr_restore(struct kms_hdr *, uint32_t sdr_fb, void *page_flip);
void kms_hdr_destroy(struct kms_hdr *);
