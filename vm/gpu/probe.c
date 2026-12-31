/* Reports what Macmony has to know about this Mac's GPU before a start.
 *
 * Prints the GPU's name, then how linear images are laid out in memory: the
 * number of bytes that rows are rounded up to for 16, 32 and 64 bit pixels and
 * for 8 and 10 bit video. HarmonyOS allocates its pictures itself and has to
 * use the same layout. Fails when the GPU cannot be used.
 */
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>

#define LOAD(name) PFN_##name name = (PFN_##name)get(instance, #name)
#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
    fprintf(stderr, "%s: %d\n", #call, r); return 1; } } while (0)

static uint64_t rounded(uint64_t n, uint64_t to) { return (n + to - 1) / to * to; }

int main(int argc, char **argv)
{
    static const struct { VkFormat format; uint32_t bytes, video; } kinds[] = {
        { VK_FORMAT_R5G6B5_UNORM_PACK16, 2, 0 },
        { VK_FORMAT_R8G8B8A8_UNORM, 4, 0 },
        { VK_FORMAT_R16G16B16A16_SFLOAT, 8, 0 },
        { VK_FORMAT_G8_B8R8_2PLANE_420_UNORM, 1, 1 },
        { VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16, 2, 1 },
    };
    enum { KINDS = sizeof kinds / sizeof *kinds };
    void *lib = dlopen(argc > 1 ? argv[1] : "libMoltenVK.dylib", RTLD_NOW);
    PFN_vkGetInstanceProcAddr get = lib ? (PFN_vkGetInstanceProcAddr)dlsym(lib, "vkGetInstanceProcAddr") : NULL;
    if (!get) {
        fprintf(stderr, "%s\n", dlerror());
        return 1;
    }

    VkInstance instance = VK_NULL_HANDLE;
    LOAD(vkCreateInstance);
    CHECK(vkCreateInstance(&(VkInstanceCreateInfo){
        VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .pApplicationInfo = &(VkApplicationInfo){
            VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1 },
    }, NULL, &instance));
    LOAD(vkEnumeratePhysicalDevices);
    LOAD(vkGetPhysicalDeviceProperties);
    LOAD(vkCreateDevice);
    LOAD(vkCreateImage);
    LOAD(vkDestroyImage);
    LOAD(vkGetImageSubresourceLayout);

    uint32_t count = 1;
    VkPhysicalDevice gpu;
    VkResult found = vkEnumeratePhysicalDevices(instance, &count, &gpu);
    if (found < 0 || !count) {
        fprintf(stderr, "no GPU: %d\n", found);
        return 1;
    }
    VkPhysicalDeviceProperties about;
    vkGetPhysicalDeviceProperties(gpu, &about);

    VkDevice device;
    const float priority = 1;
    CHECK(vkCreateDevice(gpu, &(VkDeviceCreateInfo){
        VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &(VkDeviceQueueCreateInfo){
            VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &priority },
    }, NULL, &device));

    uint64_t align[KINDS];
    for (int k = 0; k < KINDS; k++) {
        enum { WIDTHS = 512 };
        uint64_t pitch[WIDTHS + 1];
        const uint32_t step = kinds[k].video ? 2 : 1;
        for (uint32_t w = step; w <= WIDTHS; w += step) {
            VkImage image;
            CHECK(vkCreateImage(device, &(VkImageCreateInfo){
                VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
                .format = kinds[k].format, .extent = { w, 64, 1 }, .mipLevels = 1, .arrayLayers = 1,
                .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_LINEAR,
                .usage = VK_IMAGE_USAGE_SAMPLED_BIT |
                    (kinds[k].video ? 0 : VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT),
            }, NULL, &image));
            VkSubresourceLayout layout;
            vkGetImageSubresourceLayout(device, image, &(VkImageSubresource){
                kinds[k].video ? VK_IMAGE_ASPECT_PLANE_0_BIT : VK_IMAGE_ASPECT_COLOR_BIT }, &layout);
            vkDestroyImage(device, image, NULL);
            pitch[w] = layout.rowPitch;
        }
        /* The smallest rounding that explains every width. */
        for (align[k] = kinds[k].bytes; align[k] <= 4096; align[k] *= 2) {
            uint32_t w = step;
            while (w <= WIDTHS && rounded((uint64_t)w * kinds[k].bytes, align[k]) == pitch[w])
                w += step;
            if (w > WIDTHS)
                break;
        }
        if (align[k] > 4096) {
            fprintf(stderr, "format %d: rows follow no simple rule\n", kinds[k].format);
            return 1;
        }
    }

    printf("%s\n", about.deviceName);
    for (int k = 0; k < KINDS; k++)
        printf("%s%llu", k ? "," : "", (unsigned long long)align[k]);
    puts("");
    return 0;
}
