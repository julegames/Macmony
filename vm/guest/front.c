// A Vulkan driver in front of iDroidmony's, for HarmonyOS in Macmony.
//
// A program that hands a finished picture to HarmonyOS gives a fence along. The
// driver makes it with semaphores of the first device that the program opened.
// HarmonyOS's browser opens one for OpenGL and another one for Vulkan, so its
// graphics process got "device lost" for the first picture, each time it started.
// Here every device has semaphores of its own. All else is passed on.
#define VK_NO_PROTOTYPES
#include <dlfcn.h>
#include <string.h>
#include <vulkan/vk_icd.h>

#define BEHIND "/vendor/lib64/passthrough/vulkan.msh.so"
#define EXPORT __attribute__((visibility("default")))
enum { DEVICES = 16, QUEUES = 64, SEMAPHORES = 32 };

typedef VkResult (VKAPI_PTR *Release)(VkQueue, uint32_t, const VkSemaphore *, VkImage, int *);
static PFN_vkGetInstanceProcAddr instance_proc, physical_proc;
static PFN_vkGetDeviceProcAddr device_proc;
static VkResult (*negotiate)(uint32_t *);
static Release release_behind;

static struct Device {
    VkDevice handle;
    PFN_vkCreateSemaphore create;
    PFN_vkDestroySemaphore destroy;
    PFN_vkQueueSubmit submit;
    PFN_vkGetSemaphoreFdKHR export;
    VkSemaphore ring[SEMAPHORES];
    uint32_t next;
} devices[DEVICES];
static struct { VkQueue queue; struct Device *device; } queues[QUEUES];
static char busy;
static void lock(void) { while (__atomic_test_and_set(&busy, __ATOMIC_ACQUIRE)) __asm__("yield"); }
static void unlock(void) { __atomic_clear(&busy, __ATOMIC_RELEASE); }

static int load(void)
{
    static int state;
    lock();
    if (!state) {
        void *lib = dlopen(BEHIND, RTLD_NOW | RTLD_LOCAL);
        if (lib) {
            instance_proc = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vk_icdGetInstanceProcAddr");
            physical_proc = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vk_icdGetPhysicalDeviceProcAddr");
            negotiate = (VkResult (*)(uint32_t *))dlsym(lib, "vk_icdNegotiateLoaderICDInterfaceVersion");
        }
        state = instance_proc && physical_proc && negotiate ? 1 : -1;
    }
    unlock();
    return state > 0;
}

static VKAPI_ATTR VkResult VKAPI_CALL create_device(VkPhysicalDevice physical, const VkDeviceCreateInfo *info,
                                                    const VkAllocationCallbacks *alloc, VkDevice *out)
{
    PFN_vkCreateDevice create = (PFN_vkCreateDevice)instance_proc(VK_NULL_HANDLE, "vkCreateDevice");
    const VkResult result = create(physical, info, alloc, out);
    if (result != VK_SUCCESS) return result;
    device_proc = (PFN_vkGetDeviceProcAddr)instance_proc(VK_NULL_HANDLE, "vkGetDeviceProcAddr");
    struct Device new = {
        .handle = *out,
        .create = (PFN_vkCreateSemaphore)device_proc(*out, "vkCreateSemaphore"),
        .destroy = (PFN_vkDestroySemaphore)device_proc(*out, "vkDestroySemaphore"),
        .submit = (PFN_vkQueueSubmit)device_proc(*out, "vkQueueSubmit"),
        .export = (PFN_vkGetSemaphoreFdKHR)device_proc(*out, "vkGetSemaphoreFdKHR"),
    };
    if (!new.create || !new.destroy || !new.submit || !new.export) return result;
    lock();
    for (int i = 0; i < DEVICES; i++)
        if (!devices[i].handle) {
            devices[i] = new;
            break;
        }
    unlock();
    return result;
}

static VKAPI_ATTR void VKAPI_CALL destroy_device(VkDevice handle, const VkAllocationCallbacks *alloc)
{
    if (!handle) return;
    struct Device gone = {0};
    lock();
    for (int i = 0; i < DEVICES; i++) {
        if (devices[i].handle != handle) continue;
        for (int j = 0; j < QUEUES; j++)
            if (queues[j].device == &devices[i]) memset(&queues[j], 0, sizeof queues[j]);
        gone = devices[i];
        memset(&devices[i], 0, sizeof devices[i]);
    }
    unlock();
    for (int i = 0; i < SEMAPHORES; i++)
        if (gone.ring[i]) gone.destroy(handle, gone.ring[i], NULL);
    ((PFN_vkDestroyDevice)device_proc(handle, "vkDestroyDevice"))(handle, alloc);
}

static void remember(VkDevice handle, VkQueue queue)
{
    int at = -1;
    if (!queue) return;
    lock();
    for (int i = QUEUES - 1; i >= 0; i--)
        if (!queues[i].queue || queues[i].queue == queue) {
            at = i;
            if (queues[i].queue) break;
        }
    for (int i = 0; at >= 0 && i < DEVICES; i++)
        if (devices[i].handle == handle) {
            queues[at].queue = queue;
            queues[at].device = &devices[i];
        }
    unlock();
}

static VKAPI_ATTR void VKAPI_CALL get_queue(VkDevice device, uint32_t family, uint32_t index, VkQueue *out)
{
    ((PFN_vkGetDeviceQueue)device_proc(device, "vkGetDeviceQueue"))(device, family, index, out);
    remember(device, *out);
}

static VKAPI_ATTR void VKAPI_CALL get_queue2(VkDevice device, const VkDeviceQueueInfo2 *info, VkQueue *out)
{
    ((PFN_vkGetDeviceQueue2)device_proc(device, "vkGetDeviceQueue2"))(device, info, out);
    remember(device, *out);
}

static VKAPI_ATTR VkResult VKAPI_CALL release(VkQueue queue, uint32_t count, const VkSemaphore *wait, VkImage image, int *fd)
{
    VkPipelineStageFlags stages[16];
    VkResult result = VK_SUCCESS;
    lock();
    struct Device *device = NULL;
    for (int i = 0; i < QUEUES; i++)
        if (queues[i].queue == queue) device = queues[i].device;
    if (!device || count > 16 || !fd) {
        unlock();
        return release_behind(queue, count, wait, image, fd);
    }
    *fd = -1;
    for (uint32_t i = 0; i < count; i++) stages[i] = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
    VkSemaphore *done = &device->ring[device->next++ % SEMAPHORES];
    if (!*done) {
        const VkExportSemaphoreCreateInfo kind = {
            .sType = VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO,
            .handleTypes = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
        };
        const VkSemaphoreCreateInfo info = {.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &kind};
        result = device->create(device->handle, &info, NULL, done);
    }
    if (result == VK_SUCCESS) {
        const VkSubmitInfo submit = {
            .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .waitSemaphoreCount = count,
            .pWaitSemaphores = wait,
            .pWaitDstStageMask = stages,
            .signalSemaphoreCount = 1,
            .pSignalSemaphores = done,
        };
        result = device->submit(queue, 1, &submit, VK_NULL_HANDLE);
    }
    if (result == VK_SUCCESS) {
        const VkSemaphoreGetFdInfoKHR info = {
            .sType = VK_STRUCTURE_TYPE_SEMAPHORE_GET_FD_INFO_KHR,
            .semaphore = *done,
            .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
        };
        result = device->export(device->handle, &info, fd);
    }
    unlock();
    return result;
}

static PFN_vkVoidFunction own(const char *name, PFN_vkVoidFunction behind);
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL get_instance_proc(VkInstance instance, const char *name)
{
    if (!name || !load()) return NULL;
    return own(name, instance_proc(instance, name));
}
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL get_device_proc(VkDevice device, const char *name)
{
    if (!name || !device_proc) return NULL;
    return own(name, device_proc(device, name));
}

static PFN_vkVoidFunction own(const char *name, PFN_vkVoidFunction behind)
{
    if (!behind) return NULL;
    if (!strcmp(name, "vkGetInstanceProcAddr")) return (PFN_vkVoidFunction)get_instance_proc;
    if (!strcmp(name, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)get_device_proc;
    if (!strcmp(name, "vkCreateDevice")) return (PFN_vkVoidFunction)create_device;
    if (!strcmp(name, "vkDestroyDevice")) return (PFN_vkVoidFunction)destroy_device;
    if (!strcmp(name, "vkGetDeviceQueue")) return (PFN_vkVoidFunction)get_queue;
    if (!strcmp(name, "vkGetDeviceQueue2")) return (PFN_vkVoidFunction)get_queue2;
    if (!strcmp(name, "vkQueueSignalReleaseImageOHOS")) {
        release_behind = (Release)behind;
        return (PFN_vkVoidFunction)release;
    }
    return behind;
}

EXPORT PFN_vkVoidFunction vk_icdGetInstanceProcAddr(VkInstance instance, const char *name)
{
    return get_instance_proc(instance, name);
}
EXPORT PFN_vkVoidFunction vk_icdGetPhysicalDeviceProcAddr(VkInstance instance, const char *name)
{
    return name && load() ? own(name, physical_proc(instance, name)) : NULL;
}
EXPORT VkResult vk_icdNegotiateLoaderICDInterfaceVersion(uint32_t *version)
{
    return load() ? negotiate(version) : VK_ERROR_INCOMPATIBLE_DRIVER;
}
