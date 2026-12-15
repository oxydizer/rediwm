// A qualification applies to an exact GPU and driver build. The two gates are
// independent: desktop parity/cost for Automatic and physical PQ cursor colour.
#include "owned.h"

struct qualified_driver {
    uint32_t vendor, device, version;
    VkDriverId driver;
    struct scene_driver_policy policy;
};

static const struct qualified_driver qualified[] = {
    // Add a measured tuple here with the corresponding results in the plan.
    {0},
};

bool vk_has_automatic_candidate(void) {
    for (size_t i = 0; qualified[i].vendor; i++)
        if (qualified[i].policy.automatic) return true;
    return false;
}

struct scene_driver_policy vk_driver_policy(struct wlr_renderer *renderer) {
    struct owned_vk *owner = vk_owner(renderer);
    VkPhysicalDevice physical = owner ? owner->gpu.physical : wlr_vk_renderer_get_physical_device(renderer);
    VkPhysicalDeviceProperties props;
    vkGetPhysicalDeviceProperties(physical, &props);
    if (props.apiVersion < VK_API_VERSION_1_2) return (struct scene_driver_policy){0};
    VkPhysicalDeviceDriverProperties driver = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
    VkPhysicalDeviceProperties2 info = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &driver};
    vkGetPhysicalDeviceProperties2(physical, &info);
    wlr_log(WLR_INFO, "Vulkan scene device: %s (vendor=0x%04x device=0x%04x driver=%u version=0x%08x, %s)",
            props.deviceName, props.vendorID, props.deviceID, (unsigned)driver.driverID, props.driverVersion,
            driver.driverInfo);
    // The NVIDIA Vulkan allocator exports XR30 but its GBM capture clients
    // cannot allocate it. wlroots offers the swapchain order plus 8-bit
    // fallbacks. Prefer the interoperable 10-bit order when KMS accepts both.
    if (owner) return (struct scene_driver_policy){
        .prefer_xb30 = driver.driverID == VK_DRIVER_ID_NVIDIA_PROPRIETARY};
    for (size_t i = 0; qualified[i].vendor; i++) {
        const struct qualified_driver *record = &qualified[i];
        if (props.vendorID == record->vendor && props.deviceID == record->device &&
            props.driverVersion == record->version && driver.driverID == record->driver)
            return record->policy;
    }
    return (struct scene_driver_policy){0};
}
