// SPDX-License-Identifier: GPL-2.0-only
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static PFN_vkGetInstanceProcAddr p_gipa;
static PFN_vkCreateInstance p_vkCreateInstance;
static PFN_vkDestroyInstance p_vkDestroyInstance;
static PFN_vkEnumerateInstanceVersion p_vkEnumerateInstanceVersion;
static PFN_vkEnumeratePhysicalDevices p_vkEnumeratePhysicalDevices;
static PFN_vkGetPhysicalDeviceProperties p_vkGetPhysicalDeviceProperties;
static PFN_vkGetPhysicalDeviceProperties2 p_vkGetPhysicalDeviceProperties2;
static PFN_vkGetPhysicalDeviceMemoryProperties p_vkGetPhysicalDeviceMemoryProperties;
static PFN_vkGetPhysicalDeviceFeatures2 p_vkGetPhysicalDeviceFeatures2;
static PFN_vkEnumerateDeviceExtensionProperties p_vkEnumerateDeviceExtensionProperties;
static PFN_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR p_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR;

static void *open_vulkan(int *is_icd_direct) {
    const char *icd = getenv("VT_ICD");
    *is_icd_direct = 0;
    if (icd && icd[0]) {
        void *h = dlopen(icd, RTLD_NOW | RTLD_LOCAL);
        if (!h) {
            fprintf(stderr, "FAIL dlopen VT_ICD=%s: %s\n", icd, dlerror());
            exit(1);
        }
        *is_icd_direct = 1;
        printf("loaded (VT_ICD): %s\n", icd);
        return h;
    }
#ifdef __APPLE__
    const char *candidates[] = {
        "/Library/GPUBundles/XnuCpuMetal.bundle/Contents/Frameworks/libvulkan.1.dylib",
        "libvulkan.1.dylib",
        "/Library/GPUBundles/XnuCpuMetal.bundle/Contents/Frameworks/libvulkan_virtio.dylib",
        NULL
    };
#else
    const char *candidates[] = { "libvulkan.so.1", "libvulkan.so", NULL };
#endif
    for (int i = 0; candidates[i]; i++) {
        void *h = dlopen(candidates[i], RTLD_NOW | RTLD_LOCAL);
        if (h) {
            if (strstr(candidates[i], "virtio") || strstr(candidates[i], "lvp"))
                *is_icd_direct = 1;
            printf("loaded: %s\n", candidates[i]);
            return h;
        }
    }
    fprintf(stderr, "FAIL: no Vulkan loader/ICD found (set VT_ICD=<path>)\n");
    exit(1);
}

static const char *dev_type_str(VkPhysicalDeviceType t) {
    switch (t) {
        case VK_PHYSICAL_DEVICE_TYPE_OTHER: return "OTHER";
        case VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: return "INTEGRATED_GPU";
        case VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU: return "DISCRETE_GPU";
        case VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU: return "VIRTUAL_GPU";
        case VK_PHYSICAL_DEVICE_TYPE_CPU: return "CPU";
        default: return "UNKNOWN";
    }
}

static const char *comp_type_str(VkComponentTypeKHR t) {
    switch (t) {
        case VK_COMPONENT_TYPE_FLOAT16_KHR: return "f16";
        case VK_COMPONENT_TYPE_FLOAT32_KHR: return "f32";
        case VK_COMPONENT_TYPE_FLOAT64_KHR: return "f64";
        case VK_COMPONENT_TYPE_SINT8_KHR: return "i8";
        case VK_COMPONENT_TYPE_SINT16_KHR: return "i16";
        case VK_COMPONENT_TYPE_SINT32_KHR: return "i32";
        case VK_COMPONENT_TYPE_SINT64_KHR: return "i64";
        case VK_COMPONENT_TYPE_UINT8_KHR: return "u8";
        case VK_COMPONENT_TYPE_UINT16_KHR: return "u16";
        case VK_COMPONENT_TYPE_UINT32_KHR: return "u32";
        case VK_COMPONENT_TYPE_UINT64_KHR: return "u64";
        case VK_COMPONENT_TYPE_BFLOAT16_KHR: return "bf16";
        case VK_COMPONENT_TYPE_FLOAT8_E4M3_EXT: return "fp8_e4m3";
        case VK_COMPONENT_TYPE_FLOAT8_E5M2_EXT: return "fp8_e5m2";
        default: return "?";
    }
}

static const char *scope_str(VkScopeKHR s) {
    switch (s) {
        case VK_SCOPE_DEVICE_KHR: return "DEVICE";
        case VK_SCOPE_WORKGROUP_KHR: return "WORKGROUP";
        case VK_SCOPE_SUBGROUP_KHR: return "SUBGROUP";
        case VK_SCOPE_QUEUE_FAMILY_KHR: return "QUEUE_FAMILY";
        default: return "?";
    }
}

static int has_ext(const VkExtensionProperties *exts, uint32_t count, const char *name) {
    for (uint32_t i = 0; i < count; i++) {
        if (strcmp(exts[i].extensionName, name) == 0)
            return 1;
    }
    return 0;
}

static void print_mem_flags(VkMemoryPropertyFlags f) {
    if (!f) { printf("none"); return; }
    int first = 1;
    struct { VkMemoryPropertyFlags bit; const char *name; } map[] = {
        { VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, "DEVICE_LOCAL" },
        { VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT, "HOST_VISIBLE" },
        { VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, "HOST_COHERENT" },
        { VK_MEMORY_PROPERTY_HOST_CACHED_BIT, "HOST_CACHED" },
        { VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT, "LAZILY_ALLOCATED" },
        { VK_MEMORY_PROPERTY_PROTECTED_BIT, "PROTECTED" },
    };
    for (size_t i = 0; i < sizeof(map)/sizeof(map[0]); i++) {
        if (f & map[i].bit) {
            printf("%s%s", first ? "" : "|", map[i].name);
            first = 0;
        }
    }
}

int main(int argc, char **argv) {
    int list_all_exts = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--all-exts") == 0) list_all_exts = 1;
    }

    int is_icd = 0;
    void *h = open_vulkan(&is_icd);
    p_gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, is_icd ? "vk_icdGetInstanceProcAddr" : "vkGetInstanceProcAddr");
    if (!p_gipa) p_gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr");
    if (!p_gipa) p_gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vk_icdGetInstanceProcAddr");
    if (!p_gipa) {
        fprintf(stderr, "FAIL: no vkGetInstanceProcAddr / vk_icdGetInstanceProcAddr\n");
        return 1;
    }

    p_vkCreateInstance = (PFN_vkCreateInstance)p_gipa(VK_NULL_HANDLE, "vkCreateInstance");
    p_vkEnumerateInstanceVersion = (PFN_vkEnumerateInstanceVersion)p_gipa(VK_NULL_HANDLE, "vkEnumerateInstanceVersion");
    if (!p_vkCreateInstance) {
        fprintf(stderr, "FAIL: vkCreateInstance missing\n");
        return 1;
    }

    uint32_t inst_ver = VK_API_VERSION_1_0;
    if (p_vkEnumerateInstanceVersion) p_vkEnumerateInstanceVersion(&inst_ver);
    uint32_t req_ver = (inst_ver >= VK_API_VERSION_1_3) ? VK_API_VERSION_1_3 :
                       (inst_ver >= VK_API_VERSION_1_2) ? VK_API_VERSION_1_2 :
                       (inst_ver >= VK_API_VERSION_1_1) ? VK_API_VERSION_1_1 : VK_API_VERSION_1_0;
    printf("instance apiVersion: %u.%u.%u (requesting %u.%u.%u)\n",
           VK_VERSION_MAJOR(inst_ver), VK_VERSION_MINOR(inst_ver), VK_VERSION_PATCH(inst_ver),
           VK_VERSION_MAJOR(req_ver), VK_VERSION_MINOR(req_ver), VK_VERSION_PATCH(req_ver));

    VkApplicationInfo ai = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName = "vk-ai-probe",
        .applicationVersion = 1,
        .apiVersion = req_ver,
    };
    VkInstanceCreateInfo ici = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &ai,
    };
    VkInstance inst = VK_NULL_HANDLE;
    VkResult vr = p_vkCreateInstance(&ici, NULL, &inst);
    if (vr != VK_SUCCESS) {
        fprintf(stderr, "FAIL: vkCreateInstance = %d\n", vr);
        return 1;
    }

    p_vkDestroyInstance = (PFN_vkDestroyInstance)p_gipa(inst, "vkDestroyInstance");
    p_vkEnumeratePhysicalDevices = (PFN_vkEnumeratePhysicalDevices)p_gipa(inst, "vkEnumeratePhysicalDevices");
    p_vkGetPhysicalDeviceProperties = (PFN_vkGetPhysicalDeviceProperties)p_gipa(inst, "vkGetPhysicalDeviceProperties");
    p_vkGetPhysicalDeviceProperties2 = (PFN_vkGetPhysicalDeviceProperties2)p_gipa(inst, "vkGetPhysicalDeviceProperties2");
    if (!p_vkGetPhysicalDeviceProperties2)
        p_vkGetPhysicalDeviceProperties2 = (PFN_vkGetPhysicalDeviceProperties2)p_gipa(inst, "vkGetPhysicalDeviceProperties2KHR");
    p_vkGetPhysicalDeviceMemoryProperties = (PFN_vkGetPhysicalDeviceMemoryProperties)p_gipa(inst, "vkGetPhysicalDeviceMemoryProperties");
    p_vkGetPhysicalDeviceFeatures2 = (PFN_vkGetPhysicalDeviceFeatures2)p_gipa(inst, "vkGetPhysicalDeviceFeatures2");
    if (!p_vkGetPhysicalDeviceFeatures2)
        p_vkGetPhysicalDeviceFeatures2 = (PFN_vkGetPhysicalDeviceFeatures2)p_gipa(inst, "vkGetPhysicalDeviceFeatures2KHR");
    p_vkEnumerateDeviceExtensionProperties = (PFN_vkEnumerateDeviceExtensionProperties)p_gipa(inst, "vkEnumerateDeviceExtensionProperties");
    p_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR =
        (PFN_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR)p_gipa(inst, "vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR");

    uint32_t dev_count = 0;
    vr = p_vkEnumeratePhysicalDevices(inst, &dev_count, NULL);
    if (vr != VK_SUCCESS || dev_count == 0) {
        fprintf(stderr, "FAIL: vkEnumeratePhysicalDevices = %d (count=%u)\n", vr, dev_count);
        if (p_vkDestroyInstance) p_vkDestroyInstance(inst, NULL);
        return 1;
    }
    VkPhysicalDevice *pds = calloc(dev_count, sizeof(VkPhysicalDevice));
    p_vkEnumeratePhysicalDevices(inst, &dev_count, pds);
    printf("physicalDevices: %u\n", dev_count);

    for (uint32_t d = 0; d < dev_count; d++) {
        VkPhysicalDevice pd = pds[d];
        VkPhysicalDeviceProperties props;
        memset(&props, 0, sizeof(props));
        p_vkGetPhysicalDeviceProperties(pd, &props);

        printf("\n=== PhysicalDevice[%u]: %s ===\n", d, props.deviceName);
        printf("  deviceType:            %s (%d)\n", dev_type_str(props.deviceType), props.deviceType);
        printf("  vendorID/deviceID:     0x%04x / 0x%04x\n", props.vendorID, props.deviceID);
        printf("  apiVersion:            %u.%u.%u (0x%08x)\n",
               VK_VERSION_MAJOR(props.apiVersion), VK_VERSION_MINOR(props.apiVersion),
               VK_VERSION_PATCH(props.apiVersion), props.apiVersion);
        printf("  driverVersion:         0x%08x (%u.%u.%u)\n", props.driverVersion,
               VK_VERSION_MAJOR(props.driverVersion), VK_VERSION_MINOR(props.driverVersion),
               VK_VERSION_PATCH(props.driverVersion));
        printf("  maxStorageBufferRange: %u (%.2f GiB)\n",
               props.limits.maxStorageBufferRange,
               (double)props.limits.maxStorageBufferRange / (1024.0 * 1024.0 * 1024.0));
        printf("  maxPushConstantsSize:  %u bytes\n", props.limits.maxPushConstantsSize);
        printf("  maxComputeSharedMem:   %u bytes\n", props.limits.maxComputeSharedMemorySize);
        printf("  maxWorkGroupInvoc:     %u\n", props.limits.maxComputeWorkGroupInvocations);
        printf("  maxWorkGroupSize:      [%u, %u, %u]\n",
               props.limits.maxComputeWorkGroupSize[0],
               props.limits.maxComputeWorkGroupSize[1],
               props.limits.maxComputeWorkGroupSize[2]);

        uint32_t ext_count = 0;
        p_vkEnumerateDeviceExtensionProperties(pd, NULL, &ext_count, NULL);
        VkExtensionProperties *exts = calloc(ext_count ? ext_count : 1, sizeof(VkExtensionProperties));
        if (ext_count) p_vkEnumerateDeviceExtensionProperties(pd, NULL, &ext_count, exts);

        const char *target_exts[] = {
            "VK_KHR_16bit_storage",
            "VK_KHR_shader_float16_int8",
            "VK_KHR_shader_integer_dot_product",
            "VK_KHR_cooperative_matrix",
            "VK_EXT_subgroup_size_control",
            "VK_KHR_vulkan_memory_model",
            "VK_KHR_buffer_device_address",
            "VK_KHR_driver_properties",
            "VK_EXT_memory_budget",
            "VK_KHR_push_descriptor",
        };
        printf("  extensions (total %u):\n", ext_count);
        for (size_t i = 0; i < sizeof(target_exts)/sizeof(target_exts[0]); i++) {
            int ok = has_ext(exts, ext_count, target_exts[i]);
            printf("    %-38s %s\n", target_exts[i], ok ? "YES" : "no");
        }
        if (list_all_exts) {
            printf("  all extensions:\n");
            for (uint32_t i = 0; i < ext_count; i++) {
                printf("    %s (spec %u)\n", exts[i].extensionName, exts[i].specVersion);
            }
        }

        VkPhysicalDeviceMemoryProperties mp;
        memset(&mp, 0, sizeof(mp));
        p_vkGetPhysicalDeviceMemoryProperties(pd, &mp);
        printf("  memoryHeaps (%u):\n", mp.memoryHeapCount);
        for (uint32_t i = 0; i < mp.memoryHeapCount; i++) {
            printf("    heap[%u]: size=%" PRIu64 " (%.2f GiB) flags=0x%x (%s)\n",
                   i, (uint64_t)mp.memoryHeaps[i].size,
                   (double)mp.memoryHeaps[i].size / (1024.0 * 1024.0 * 1024.0),
                   mp.memoryHeaps[i].flags,
                   (mp.memoryHeaps[i].flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) ? "DEVICE_LOCAL" : "HOST");
        }
        printf("  memoryTypes (%u):\n", mp.memoryTypeCount);
        for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
            printf("    type[%u]: heap=%u flags=0x%02x (",
                   i, mp.memoryTypes[i].heapIndex, mp.memoryTypes[i].propertyFlags);
            print_mem_flags(mp.memoryTypes[i].propertyFlags);
            printf(")\n");
        }

        int has_16bit = has_ext(exts, ext_count, "VK_KHR_16bit_storage") || props.apiVersion >= VK_API_VERSION_1_1;
        int has_f16i8 = has_ext(exts, ext_count, "VK_KHR_shader_float16_int8") || props.apiVersion >= VK_API_VERSION_1_2;
        int has_dot   = has_ext(exts, ext_count, "VK_KHR_shader_integer_dot_product") || props.apiVersion >= VK_API_VERSION_1_3;
        int has_coop  = has_ext(exts, ext_count, "VK_KHR_cooperative_matrix");
        int has_subg  = has_ext(exts, ext_count, "VK_EXT_subgroup_size_control") || props.apiVersion >= VK_API_VERSION_1_3;
        int has_vmm   = has_ext(exts, ext_count, "VK_KHR_vulkan_memory_model") || props.apiVersion >= VK_API_VERSION_1_2;
        int has_drv   = has_ext(exts, ext_count, "VK_KHR_driver_properties") || props.apiVersion >= VK_API_VERSION_1_2;

        if (p_vkGetPhysicalDeviceProperties2) {
            VkPhysicalDeviceProperties2 p2 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2 };
            VkPhysicalDeviceVulkan11Properties v11 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES };
            VkPhysicalDeviceSubgroupSizeControlProperties ssc = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_PROPERTIES };
            VkPhysicalDeviceDriverProperties drv = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES };
            VkPhysicalDeviceCooperativeMatrixPropertiesKHR cm = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_COOPERATIVE_MATRIX_PROPERTIES_KHR };
            void **tail = &p2.pNext;
            if (props.apiVersion >= VK_API_VERSION_1_1) { *tail = &v11; tail = &v11.pNext; }
            if (has_subg) { *tail = &ssc; tail = &ssc.pNext; }
            if (has_drv) { *tail = &drv; tail = &drv.pNext; }
            if (has_coop) { *tail = &cm; tail = &cm.pNext; }
            p_vkGetPhysicalDeviceProperties2(pd, &p2);
            if (has_drv) {
                printf("  driverInfo:            %s | %s\n", drv.driverName, drv.driverInfo);
            }
            if (props.apiVersion >= VK_API_VERSION_1_1) {
                printf("  subgroupSize:          %u (maxMemoryAllocationSize=%" PRIu64 " %.2f GiB)\n",
                       v11.subgroupSize, (uint64_t)v11.maxMemoryAllocationSize,
                       (double)v11.maxMemoryAllocationSize / (1024.0 * 1024.0 * 1024.0));
            }
            if (has_subg) {
                printf("  subgroupSizeControl:   min=%u max=%u maxSubgroups=%u stages=0x%x\n",
                       ssc.minSubgroupSize, ssc.maxSubgroupSize, ssc.maxComputeWorkgroupSubgroups,
                       ssc.requiredSubgroupSizeStages);
            }
            if (has_coop) {
                printf("  cooperativeMatrixProp: supportedStages=0x%x\n", cm.cooperativeMatrixSupportedStages);
            }
        }

        if (p_vkGetPhysicalDeviceFeatures2) {
            VkPhysicalDeviceFeatures2 f2 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 };
            VkPhysicalDevice16BitStorageFeatures f16s = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_16BIT_STORAGE_FEATURES };
            VkPhysicalDeviceShaderFloat16Int8Features ff16i8 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_FLOAT16_INT8_FEATURES };
            VkPhysicalDeviceShaderIntegerDotProductFeatures fdot = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_INTEGER_DOT_PRODUCT_FEATURES };
            VkPhysicalDeviceCooperativeMatrixFeaturesKHR fcoop = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_COOPERATIVE_MATRIX_FEATURES_KHR };
            VkPhysicalDeviceSubgroupSizeControlFeatures fsub = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_FEATURES };
            VkPhysicalDeviceVulkanMemoryModelFeatures fvmm = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_MEMORY_MODEL_FEATURES };
            void **tail = &f2.pNext;
            if (has_16bit) { *tail = &f16s; tail = &f16s.pNext; }
            if (has_f16i8) { *tail = &ff16i8; tail = &ff16i8.pNext; }
            if (has_dot)   { *tail = &fdot; tail = &fdot.pNext; }
            if (has_coop)  { *tail = &fcoop; tail = &fcoop.pNext; }
            if (has_subg)  { *tail = &fsub; tail = &fsub.pNext; }
            if (has_vmm)   { *tail = &fvmm; tail = &fvmm.pNext; }
            p_vkGetPhysicalDeviceFeatures2(pd, &f2);

            printf("  features2:\n");
            printf("    shaderInt16=%u shaderInt64=%u\n", f2.features.shaderInt16, f2.features.shaderInt64);
            printf("    storageBuffer16BitAccess=%u (uniformAndStorage=%u pushConst16=%u)\n",
                   f16s.storageBuffer16BitAccess, f16s.uniformAndStorageBuffer16BitAccess, f16s.storagePushConstant16);
            printf("    shaderFloat16=%u shaderInt8=%u\n", ff16i8.shaderFloat16, ff16i8.shaderInt8);
            printf("    shaderIntegerDotProduct=%u\n", fdot.shaderIntegerDotProduct);
            printf("    cooperativeMatrix=%u (robustBufferAccess=%u)\n",
                   fcoop.cooperativeMatrix, fcoop.cooperativeMatrixRobustBufferAccess);
            printf("    subgroupSizeControl=%u computeFullSubgroups=%u\n",
                   fsub.subgroupSizeControl, fsub.computeFullSubgroups);
            printf("    vulkanMemoryModel=%u (deviceScope=%u)\n",
                   fvmm.vulkanMemoryModel, fvmm.vulkanMemoryModelDeviceScope);
        } else {
            printf("  features2: unavailable\n");
        }

        if (has_coop && p_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR) {
            uint32_t cm_count = 0;
            vr = p_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR(pd, &cm_count, NULL);
            printf("  cooperativeMatrixProperties (%u, res=%d):\n", cm_count, vr);
            if (vr == VK_SUCCESS && cm_count > 0) {
                VkCooperativeMatrixPropertiesKHR *cms = calloc(cm_count, sizeof(*cms));
                for (uint32_t i = 0; i < cm_count; i++)
                    cms[i].sType = VK_STRUCTURE_TYPE_COOPERATIVE_MATRIX_PROPERTIES_KHR;
                if (p_vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR(pd, &cm_count, cms) == VK_SUCCESS) {
                    for (uint32_t i = 0; i < cm_count; i++) {
                        printf("    [%2u] %ux%ux%u A=%s B=%s C=%s R=%s sat=%u scope=%s\n",
                               i, cms[i].MSize, cms[i].NSize, cms[i].KSize,
                               comp_type_str(cms[i].AType), comp_type_str(cms[i].BType),
                               comp_type_str(cms[i].CType), comp_type_str(cms[i].ResultType),
                               cms[i].saturatingAccumulation, scope_str(cms[i].scope));
                    }
                }
                free(cms);
            }
        }
        free(exts);
    }

    free(pds);
    if (p_vkDestroyInstance) p_vkDestroyInstance(inst, NULL);
    dlclose(h);
    return 0;
}
