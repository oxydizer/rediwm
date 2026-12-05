// Pipelines are lazy and keyed by render-target format, program variant,
// blending and (for video) the immutable YCbCr sampler conversion.
#include "internal.h"
#include <shader_modules.h>

struct vk_render_format *vk_render_format(struct vk_device *device, VkFormat format) {
    struct vk_render_format *entry;
    wl_list_for_each(entry, &device->formats, link) if (entry->format == format) return entry;
    entry = calloc(1, sizeof(*entry));
    if (!entry) return NULL;
    const VkAttachmentDescription attachment = {.format = format,
                                                .samples = VK_SAMPLE_COUNT_1_BIT,
                                                .loadOp = VK_ATTACHMENT_LOAD_OP_LOAD,
                                                .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
                                                .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
                                                .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
                                                .initialLayout = VK_IMAGE_LAYOUT_GENERAL,
                                                .finalLayout = VK_IMAGE_LAYOUT_GENERAL};
    const VkAttachmentReference color = {0, VK_IMAGE_LAYOUT_GENERAL};
    const VkSubpassDescription subpass = {.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
                                          .colorAttachmentCount = 1,
                                          .pColorAttachments = &color};
    const VkSubpassDependency deps[] = {
        {.srcSubpass = VK_SUBPASS_EXTERNAL,
         .dstSubpass = 0,
         .srcStageMask = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
         .dstStageMask = VK_PIPELINE_STAGE_ALL_GRAPHICS_BIT,
         .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
         .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT |
                          VK_ACCESS_SHADER_READ_BIT},
        {.srcSubpass = 0,
         .dstSubpass = VK_SUBPASS_EXTERNAL,
         .srcStageMask = VK_PIPELINE_STAGE_ALL_GRAPHICS_BIT,
         .dstStageMask = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
         .srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
         .dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT},
    };
    if (!vk_ok(device,
               vkCreateRenderPass(device->dev,
                                  &(VkRenderPassCreateInfo){.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
                                                            .attachmentCount = 1,
                                                            .pAttachments = &attachment,
                                                            .subpassCount = 1,
                                                            .pSubpasses = &subpass,
                                                            .dependencyCount = 2,
                                                            .pDependencies = deps},
                                  NULL, &entry->pass),
               "create render pass")) {
        free(entry);
        return NULL;
    }
    entry->format = format;
    wl_list_insert(&device->formats, &entry->link);
    return entry;
}

static void layout_destroy(struct vk_device *device, struct vk_layout *layout) {
    vkDestroyPipelineLayout(device->dev, layout->layout, NULL);
    vkDestroyDescriptorSetLayout(device->dev, layout->textures, NULL);
    vkDestroySampler(device->dev, layout->sampler, NULL);
    vkDestroySamplerYcbcrConversion(device->dev, layout->conversion, NULL);
    free(layout);
}

struct vk_layout *vk_layout(struct vk_device *device, VkFormat yuv, enum wlr_color_encoding encoding,
                            enum wlr_color_range range, bool nearest) {
    struct vk_layout *layout;
    wl_list_for_each(layout, &device->layouts, link) if (layout->yuv == yuv && layout->encoding == encoding &&
                                                         layout->range == range &&
                                                         layout->nearest == nearest) return layout;
    layout = calloc(1, sizeof(*layout));
    if (!layout) return NULL;
    layout->yuv = yuv;
    layout->encoding = encoding;
    layout->range = range;
    layout->nearest = nearest;
    if (yuv) {
        VkSamplerYcbcrModelConversion model = VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_601;
        if (encoding == WLR_COLOR_ENCODING_BT709) model = VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_709;
        if (encoding == WLR_COLOR_ENCODING_BT2020) model = VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_2020;
        const VkFilter filter = nearest ? VK_FILTER_NEAREST : VK_FILTER_LINEAR;
        if (!vk_ok(device,
                   vkCreateSamplerYcbcrConversion(
                       device->dev,
                       &(VkSamplerYcbcrConversionCreateInfo){
                           .sType = VK_STRUCTURE_TYPE_SAMPLER_YCBCR_CONVERSION_CREATE_INFO,
                           .format = yuv,
                           .ycbcrModel = model,
                           .ycbcrRange = range == WLR_COLOR_RANGE_FULL ? VK_SAMPLER_YCBCR_RANGE_ITU_FULL
                                                                       : VK_SAMPLER_YCBCR_RANGE_ITU_NARROW,
                           .xChromaOffset = VK_CHROMA_LOCATION_MIDPOINT,
                           .yChromaOffset = VK_CHROMA_LOCATION_MIDPOINT,
                           .chromaFilter = filter},
                       NULL, &layout->conversion),
                   "create video conversion"))
            goto fail;
        const VkSamplerYcbcrConversionInfo convert = {.sType = VK_STRUCTURE_TYPE_SAMPLER_YCBCR_CONVERSION_INFO,
                                                      .conversion = layout->conversion};
        if (!vk_ok(device,
                   vkCreateSampler(device->dev,
                                   &(VkSamplerCreateInfo){.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
                                                          .pNext = &convert,
                                                          .minFilter = filter,
                                                          .magFilter = filter,
                                                          .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
                                                          .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
                                                          .addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE},
                                   NULL, &layout->sampler),
                   "create video sampler"))
            goto fail;
    }
    const VkDescriptorSetLayoutBinding bindings[] = {
        {0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1, VK_SHADER_STAGE_FRAGMENT_BIT,
         yuv ? &layout->sampler : NULL},
        {1, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL},
    };
    if (!vk_ok(device,
               vkCreateDescriptorSetLayout(
                   device->dev,
                   &(VkDescriptorSetLayoutCreateInfo){.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
                                                      .bindingCount = 2,
                                                      .pBindings = bindings},
                   NULL, &layout->textures),
               "create texture layout") ||
        !vk_ok(device,
               vkCreatePipelineLayout(
                   device->dev,
                   &(VkPipelineLayoutCreateInfo){.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
                                                 .setLayoutCount = 2,
                                                 .pSetLayouts =
                                                     (VkDescriptorSetLayout[]){layout->textures, device->uniforms}},
                   NULL, &layout->layout),
               "create pipeline layout"))
        goto fail;
    wl_list_insert(&device->layouts, &layout->link);
    return layout;
fail:
    layout_destroy(device, layout);
    return NULL;
}

VkPipeline vk_pipeline(struct vk_device *device, struct vk_render_format *format, struct vk_layout *layout,
                       const struct program *program, bool blend) {
    struct vk_pipeline *entry;
    wl_list_for_each(entry, &device->pipelines, link) if (entry->format == format && entry->layout == layout &&
                                                          entry->family == program->family &&
                                                          entry->flags == program->flags &&
                                                          entry->blend == blend) return entry->pipeline;
    entry = calloc(1, sizeof(*entry));
    if (!entry) return VK_NULL_HANDLE;
    entry->format = format;
    entry->layout = layout;
    entry->family = program->family;
    entry->flags = program->flags;
    entry->blend = blend;
    const struct shader_pair pair = shader_modules[program->family][program->flags];
    VkShaderModule vert = VK_NULL_HANDLE, frag = VK_NULL_HANDLE;
    if (!pair.vert ||
        !vk_ok(
            device,
            vkCreateShaderModule(device->dev,
                                 &(VkShaderModuleCreateInfo){.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
                                                             .codeSize = pair.vert_bytes,
                                                             .pCode = pair.vert},
                                 NULL, &vert),
            "load vertex shader") ||
        !vk_ok(
            device,
            vkCreateShaderModule(device->dev,
                                 &(VkShaderModuleCreateInfo){.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
                                                             .codeSize = pair.frag_bytes,
                                                             .pCode = pair.frag},
                                 NULL, &frag),
            "load fragment shader"))
        goto done;
    const VkPipelineShaderStageCreateInfo stages[] = {
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_VERTEX_BIT,
         .module = vert,
         .pName = "main"},
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
         .module = frag,
         .pName = "main"},
    };
    const bool ribbon = program->family == SHADER_RIBBON;
    const VkPipelineColorBlendAttachmentState over = {.blendEnable = blend,
                                                      .srcColorBlendFactor = VK_BLEND_FACTOR_ONE,
                                                      .dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                                                      .srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE,
                                                      .dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                                                      .colorWriteMask = 0xf};
    vk_ok(
        device,
        vkCreateGraphicsPipelines(
            device->dev, device->cache, 1,
            &(VkGraphicsPipelineCreateInfo){
                .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                .stageCount = 2,
                .pStages = stages,
                .pVertexInputState =
                    &(VkPipelineVertexInputStateCreateInfo){
                        .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
                        .vertexBindingDescriptionCount = 1,
                        .pVertexBindingDescriptions =
                            &(VkVertexInputBindingDescription){0, ribbon ? sizeof(float) * 4 : sizeof(float) * 2,
                                                               VK_VERTEX_INPUT_RATE_VERTEX},
                        .vertexAttributeDescriptionCount = 1,
                        .pVertexAttributeDescriptions =
                            &(VkVertexInputAttributeDescription){
                                0, 0, ribbon ? VK_FORMAT_R32G32B32A32_SFLOAT : VK_FORMAT_R32G32_SFLOAT, 0}},
                .pInputAssemblyState =
                    &(VkPipelineInputAssemblyStateCreateInfo){
                        .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
                        .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP},
                .pViewportState =
                    &(VkPipelineViewportStateCreateInfo){.sType =
                                                             VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
                                                         .viewportCount = 1,
                                                         .scissorCount = 1},
                .pRasterizationState =
                    &(VkPipelineRasterizationStateCreateInfo){
                        .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
                        .polygonMode = VK_POLYGON_MODE_FILL,
                        .cullMode = VK_CULL_MODE_NONE,
                        .lineWidth = 1},
                .pMultisampleState =
                    &(VkPipelineMultisampleStateCreateInfo){
                        .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
                        .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT},
                .pColorBlendState =
                    &(VkPipelineColorBlendStateCreateInfo){
                        .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
                        .attachmentCount = 1,
                        .pAttachments = &over},
                .pDynamicState =
                    &(VkPipelineDynamicStateCreateInfo){
                        .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
                        .dynamicStateCount = 2,
                        .pDynamicStates = (VkDynamicState[]){VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR}},
                .layout = layout->layout,
                .renderPass = format->pass},
            NULL, &entry->pipeline),
        "build scene pipeline");
done:
    vkDestroyShaderModule(device->dev, vert, NULL);
    vkDestroyShaderModule(device->dev, frag, NULL);
    if (!entry->pipeline) {
        free(entry);
        return VK_NULL_HANDLE;
    }
    wl_list_insert(&device->pipelines, &entry->link);
    return entry->pipeline;
}

void vk_pipelines_finish(struct vk_device *device) {
    struct vk_pipeline *entry, *next;
    wl_list_for_each_safe(entry, next, &device->pipelines, link) {
        wl_list_remove(&entry->link);
        vkDestroyPipeline(device->dev, entry->pipeline, NULL);
        free(entry);
    }
    struct vk_layout *layout, *next_layout;
    wl_list_for_each_safe(layout, next_layout, &device->layouts, link) {
        wl_list_remove(&layout->link);
        layout_destroy(device, layout);
    }
    struct vk_render_format *format, *next_format;
    wl_list_for_each_safe(format, next_format, &device->formats, link) {
        wl_list_remove(&format->link);
        vkDestroyRenderPass(device->dev, format->pass, NULL);
        free(format);
    }
}
