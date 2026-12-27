// What the first simulated display says about itself. The second says nothing.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <xf86drmMode.h>

enum { CONNECTOR = 59, EDID = 7 };

drmModeObjectProperties *drmModeObjectGetProperties(int fd, uint32_t id, uint32_t type) {
  (void)fd;
  if (id != CONNECTOR || type != DRM_MODE_OBJECT_CONNECTOR) return NULL;
  drmModeObjectProperties *props = calloc(1, sizeof *props);
  props->count_props = 1;
  props->props = calloc(1, sizeof *props->props);
  props->prop_values = calloc(1, sizeof *props->prop_values);
  *props->props = *props->prop_values = EDID;
  return props;
}

drmModePropertyRes *drmModeGetProperty(int fd, uint32_t key) {
  (void)fd;
  drmModePropertyRes *prop = calloc(1, sizeof *prop);
  prop->prop_id = key;
  strcpy(prop->name, "EDID");
  return prop;
}

drmModePropertyBlobRes *drmModeGetPropertyBlob(int fd, uint32_t id) {
  (void)fd;
  drmModePropertyBlobRes *blob = calloc(1, sizeof *blob);
  blob->id = id;
  blob->length = 128;
  uint8_t *bytes = blob->data = calloc(1, blob->length);
  memcpy(bytes, "\x00\xff\xff\xff\xff\xff\xff\x00\x10\xac", 10); // DEL
  memcpy(bytes + 54, "\x00\x00\x00\xfc\x00" "Fixture 27\n  ", 18);
  memcpy(bytes + 72, "\x00\x00\x00\xff\x00" "SN42\n        ", 18);
  return blob;
}
