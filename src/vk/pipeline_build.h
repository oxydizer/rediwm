// The production renderer and native offscreen renderer use the same
// SPIR-V pair, vertex format, premultiplied blend and dynamic viewport.
#pragma once
#include <stdbool.h>
#include <vulkan/vulkan.h>
#include <draw_uniforms.h>
#include <shader_modules.h>

static inline VkResult scene_link_pipeline(VkDevice device, VkPipelineCache cache, VkRenderPass pass,
                                           VkPipelineLayout layout, enum shader_family family, bool blend,
                                           VkShaderModule vert, VkShaderModule frag, VkPipeline *pipeline) {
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
    const bool ribbon = family == SHADER_RIBBON;
    const VkPipelineColorBlendAttachmentState over = {.blendEnable = blend,
                                                      .srcColorBlendFactor = VK_BLEND_FACTOR_ONE,
                                                      .dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                                                      .srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE,
                                                      .dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                                                      .colorWriteMask = 0xf};
    return vkCreateGraphicsPipelines(
            device, cache, 1,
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
                .layout = layout,
                .renderPass = pass},
            NULL, pipeline);
}

static inline VkResult scene_build_pipeline(VkDevice device, VkPipelineCache cache, VkRenderPass pass,
                                            VkPipelineLayout layout, enum shader_family family, unsigned flags,
                                            bool blend, VkPipeline *pipeline, const char **operation) {
    const struct shader_pair pair = shader_modules[family][flags];
    *operation = "load vertex shader";
    if (!pair.vert) return VK_ERROR_INITIALIZATION_FAILED;
    VkShaderModule vert = VK_NULL_HANDLE, frag = VK_NULL_HANDLE;
    VkShaderModuleCreateInfo module = {.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
                                       .codeSize = pair.vert_bytes, .pCode = pair.vert};
    VkResult result = vkCreateShaderModule(device, &module, NULL, &vert);
    if (result == VK_SUCCESS) {
        *operation = "load fragment shader";
        module.codeSize = pair.frag_bytes;
        module.pCode = pair.frag;
        result = vkCreateShaderModule(device, &module, NULL, &frag);
    }
    if (result == VK_SUCCESS) {
        *operation = "build scene pipeline";
        result = scene_link_pipeline(device, cache, pass, layout, family, blend, vert, frag, pipeline);
    }
    vkDestroyShaderModule(device, vert, NULL);
    vkDestroyShaderModule(device, frag, NULL);
    return result;
}
