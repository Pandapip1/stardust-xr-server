#import <CoreVideo/CVPixelBuffer.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <IOSurface/IOSurfaceObjC.h>
#import <Metal/Metal.h>
#define VK_USE_PLATFORM_METAL_EXT
#import <vulkan/vulkan.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/ucred.h>
#import <err.h>
#import <unistd.h>

enum { width = 64, height = 32, row = width * sizeof(uint32_t), bytes = height * row, frames = 2 };
typedef struct { uint64_t acquire, release; } Submission;

@protocol Import
- (void)importSurface:(IOSurface *)surface event:(MTLSharedEventHandle *)handle
                reply:(void (^)(uint64_t))reply;
@end

static int endpoint(const char *path, BOOL server) {
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    if (strlcpy(addr.sun_path, path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path))
        errx(EXIT_FAILURE, "Unix path too long");
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) err(EXIT_FAILURE, "socket");
    if (server) {
        if (bind(fd, (struct sockaddr *)&addr, SUN_LEN(&addr)) || listen(fd, 1))
            err(EXIT_FAILURE, "listen");
    } else if (connect(fd, (struct sockaddr *)&addr, SUN_LEN(&addr))) {
        err(EXIT_FAILURE, "connect");
    }
    return fd;
}

static void exchange(int fd, void *data, size_t n, BOOL sending) {
    while (n) {
        ssize_t result = sending ? write(fd, data, n) : read(fd, data, n);
        if (result < 0) err(EXIT_FAILURE, "Unix control");
        if (!result) errx(EXIT_FAILURE, "Unix control closed");
        data = (char *)data + result;
        n -= result;
    }
}

static id<MTLTexture> texture(id<MTLDevice> device, IOSurface *surface) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> result = [device newTextureWithDescriptor:desc
        iosurface:(__bridge IOSurfaceRef)surface plane:0];
    if (!result) errx(EXIT_FAILURE, "Metal rejected IOSurface");
    return result;
}

static void paint(id<MTLCommandBuffer> command, id<MTLTexture> target, uint64_t point) {
    id<MTLBuffer> source = [target.device newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    if (!source || !blit) errx(EXIT_FAILURE, "GPU paint allocation failed");
    for (NSUInteger y = 0; y < height; y++)
        [blit fillBuffer:source range:NSMakeRange(y * row, row) value:(uint8_t)(point * height + y)];
    [blit copyFromBuffer:source sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:bytes
        sourceSize:MTLSizeMake(width, height, 1) toTexture:target destinationSlice:0
        destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
}

static id<MTLBuffer> snapshot(id<MTLCommandBuffer> command, id<MTLTexture> target) {
    id<MTLBuffer> output = [target.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    if (!output || !blit) errx(EXIT_FAILURE, "GPU readback allocation failed");
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
        sourceSize:MTLSizeMake(width, height, 1) toBuffer:output destinationOffset:0
        destinationBytesPerRow:row destinationBytesPerImage:bytes];
    [blit endEncoding];
    return output;
}

static void complete(id<MTLCommandBuffer> command) {
    [command waitUntilCompleted];
    if (command.status != MTLCommandBufferStatusCompleted)
        errx(EXIT_FAILURE, "GPU status %lu: %s", (unsigned long)command.status,
             command.error.description.UTF8String);
}

static void verify(const uint8_t *pixels, uint64_t point) {
    for (NSUInteger i = 0; i < bytes; i++) {
        uint8_t expected = point * height + i / row;
        if (pixels[i] != expected)
            errx(EXIT_FAILURE, "point %llu byte %lu: expected %u got %u", point, i, expected, pixels[i]);
    }
    fprintf(stderr, "pid %d verified %d GPU bytes at point %llu\n", getpid(), bytes, point);
}

@protocol Consumer <NSObject>
- (instancetype)initWithDevice:(id<MTLDevice>)device surface:(IOSurface *)surface event:(id<MTLSharedEvent>)event;
- (void)submit:(Submission)submission;
- (uint64_t)readback:(uint64_t)point;
@end

@interface MetalConsumer : NSObject <Consumer> {
    id<MTLCommandQueue> queue;
    id<MTLSharedEvent> timeline;
    id<MTLTexture> target;
    id<MTLCommandBuffer> command;
    id<MTLBuffer> output;
}
@end

@implementation MetalConsumer
- (instancetype)initWithDevice:(id<MTLDevice>)device surface:(IOSurface *)surface event:(id<MTLSharedEvent>)event {
    self = [super init];
    if (!self) return nil;
    queue = [device newCommandQueue];
    if (!queue) errx(EXIT_FAILURE, "unable to create queue");
    timeline = event;
    target = texture(device, surface);
    return self;
}
- (void)submit:(Submission)submission {
    command = [queue commandBuffer];
    [command encodeWaitForEvent:timeline value:submission.acquire];
    output = snapshot(command, target);
    paint(command, target, submission.release);
    [command encodeSignalEvent:timeline value:submission.release];
    [command commit];
}
- (uint64_t)readback:(uint64_t)point {
    complete(command);
    verify(output.contents, point);
    return timeline.signaledValue;
}
@end

#define VK_CHECK(call) do { \
    VkResult result = (call); \
    if (result != VK_SUCCESS) errx(EXIT_FAILURE, "%s: VkResult %d", #call, result); \
} while (0)

static VKAPI_ATTR VkBool32 VKAPI_CALL validation(
    VkDebugUtilsMessageSeverityFlagBitsEXT severity, VkDebugUtilsMessageTypeFlagsEXT type,
    const VkDebugUtilsMessengerCallbackDataEXT *data, void *context) {
    (void)context;
    fprintf(stderr, "Vulkan validation (%u, %u) %s: %s\n", severity, type, data->pMessageIdName, data->pMessage);
    fflush(stderr);
    _Exit(EXIT_FAILURE);
}

static VkDeviceMemory allocate(VkPhysicalDevice gpu, VkDevice device, VkMemoryRequirements requirements,
                               VkMemoryPropertyFlags flags) {
    VkPhysicalDeviceMemoryProperties memory;
    vkGetPhysicalDeviceMemoryProperties(gpu, &memory);
    for (uint32_t i = 0; i < memory.memoryTypeCount; i++) {
        if (!(requirements.memoryTypeBits & (1u << i))) continue;
        if ((memory.memoryTypes[i].propertyFlags & flags) != flags) continue;
        VkMemoryAllocateInfo info = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = requirements.size, .memoryTypeIndex = i,
        };
        VkDeviceMemory allocation;
        VK_CHECK(vkAllocateMemory(device, &info, NULL, &allocation));
        return allocation;
    }
    errx(EXIT_FAILURE, "no Vulkan memory type with flags %#x in mask %#x", flags, requirements.memoryTypeBits);
}

static VkDevice matchDevice(VkPhysicalDevice gpu, uint64_t registry, uint32_t *family) {
    VkPhysicalDeviceProperties properties;
    vkGetPhysicalDeviceProperties(gpu, &properties);
    if (properties.apiVersion < VK_API_VERSION_1_2) return VK_NULL_HANDLE;
    uint32_t count;
    VK_CHECK(vkEnumerateDeviceExtensionProperties(gpu, NULL, &count, NULL));
    if (!count) return VK_NULL_HANDLE;
    VkExtensionProperties extensions[count];
    VK_CHECK(vkEnumerateDeviceExtensionProperties(gpu, NULL, &count, extensions));
    BOOL metal = NO, portability = NO;
    for (uint32_t i = 0; i < count; i++) {
        metal |= !strcmp(extensions[i].extensionName, VK_EXT_METAL_OBJECTS_EXTENSION_NAME);
        portability |= !strcmp(extensions[i].extensionName, "VK_KHR_portability_subset");
    }
    if (!metal) return VK_NULL_HANDLE;
    VkPhysicalDeviceTimelineSemaphoreFeatures timeline = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES,
    };
    VkPhysicalDeviceFeatures2 features = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &timeline,
    };
    vkGetPhysicalDeviceFeatures2(gpu, &features);
    if (!timeline.timelineSemaphore) return VK_NULL_HANDLE;
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, NULL);
    VkQueueFamilyProperties families[count];
    vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, families);
    for (*family = 0; *family < count; ++*family)
        if (families[*family].queueFlags & VK_QUEUE_GRAPHICS_BIT) break;
    if (*family == count) return VK_NULL_HANDLE;

    const float priority = 1;
    VkDeviceQueueCreateInfo queueInfo = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = *family,
        .queueCount = 1, .pQueuePriorities = &priority,
    };
    const char *names[] = {VK_EXT_METAL_OBJECTS_EXTENSION_NAME, "VK_KHR_portability_subset"};
    VkDeviceCreateInfo create = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &timeline,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &queueInfo,
        .enabledExtensionCount = portability ? 2 : 1, .ppEnabledExtensionNames = names,
    };
    VkDevice device;
    VK_CHECK(vkCreateDevice(gpu, &create, NULL, &device));
    PFN_vkExportMetalObjectsEXT exportObjects =
        (PFN_vkExportMetalObjectsEXT)vkGetDeviceProcAddr(device, "vkExportMetalObjectsEXT");
    if (!exportObjects) errx(EXIT_FAILURE, "vkExportMetalObjectsEXT unavailable");
    VkExportMetalDeviceInfoEXT native = {.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT};
    VkExportMetalObjectsInfoEXT objects = {
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, .pNext = &native,
    };
    exportObjects(device, &objects);
    if (native.mtlDevice.registryID == registry) {
        fprintf(stderr, "Vulkan %s registry %llu\n", properties.deviceName, registry);
        return device;
    }
    vkDestroyDevice(device, NULL);
    return VK_NULL_HANDLE;
}

@interface VulkanConsumer : NSObject <Consumer> {
    VkInstance instance;
    VkDebugUtilsMessengerEXT messenger;
    VkDevice device;
    VkQueue queue;
    VkSemaphore timeline;
    VkImage image;
    VkBuffer staging;
    VkDeviceMemory imageMemory, stagingMemory;
    void *pixels;
    VkCommandPool pool;
    VkCommandBuffer command;
}
@end

@implementation VulkanConsumer
- (instancetype)initWithDevice:(id<MTLDevice>)native surface:(IOSurface *)surface event:(id<MTLSharedEvent>)event {
    self = [super init];
    if (!self) return nil;
    VkDebugUtilsMessengerCreateInfoEXT debug = {
        .sType = VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
        .messageSeverity = VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT |
                           VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT,
        .messageType = VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT |
                       VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT |
                       VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT,
        .pfnUserCallback = validation,
    };
    VkValidationFeatureEnableEXT sync = VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT;
    VkValidationFeaturesEXT validationFeatures = {
        .sType = VK_STRUCTURE_TYPE_VALIDATION_FEATURES_EXT, .pNext = &debug,
        .enabledValidationFeatureCount = 1, .pEnabledValidationFeatures = &sync,
    };
    VkExportMetalObjectCreateInfoEXT exportDevice = {
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT, .pNext = &validationFeatures,
        .exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_DEVICE_BIT_EXT,
    };
    const char *layer = "VK_LAYER_KHRONOS_validation";
    const char *extensions[] = {
        VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME, VK_EXT_DEBUG_UTILS_EXTENSION_NAME,
        VK_EXT_VALIDATION_FEATURES_EXTENSION_NAME,
    };
    VkApplicationInfo app = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_2,
    };
    VkInstanceCreateInfo create = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pNext = &exportDevice,
        .flags = VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR, .pApplicationInfo = &app,
        .enabledLayerCount = 1, .ppEnabledLayerNames = &layer,
        .enabledExtensionCount = sizeof(extensions) / sizeof(*extensions), .ppEnabledExtensionNames = extensions,
    };
    VK_CHECK(vkCreateInstance(&create, NULL, &instance));
    PFN_vkCreateDebugUtilsMessengerEXT createMessenger =
        (PFN_vkCreateDebugUtilsMessengerEXT)vkGetInstanceProcAddr(instance, "vkCreateDebugUtilsMessengerEXT");
    if (!createMessenger) errx(EXIT_FAILURE, "vkCreateDebugUtilsMessengerEXT unavailable");
    VK_CHECK(createMessenger(instance, &debug, NULL, &messenger));
    uint32_t count, family;
    VK_CHECK(vkEnumeratePhysicalDevices(instance, &count, NULL));
    if (!count) errx(EXIT_FAILURE, "no Vulkan physical devices");
    VkPhysicalDevice devices[count];
    VK_CHECK(vkEnumeratePhysicalDevices(instance, &count, devices));
    VkPhysicalDevice gpu = VK_NULL_HANDLE;
    for (uint32_t i = 0; i < count; i++) {
        device = matchDevice(devices[i], native.registryID, &family);
        if (device) {
            gpu = devices[i];
            break;
        }
    }
    if (!gpu) errx(EXIT_FAILURE, "no Metal-backed timeline-capable Vulkan device for %llu", native.registryID);
    vkGetDeviceQueue(device, family, 0, &queue);

    VkImportMetalSharedEventInfoEXT shared = {
        .sType = VK_STRUCTURE_TYPE_IMPORT_METAL_SHARED_EVENT_INFO_EXT, .mtlSharedEvent = event,
    };
    VkSemaphoreTypeCreateInfo type = {
        .sType = VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO, .pNext = &shared,
        .semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE, .initialValue = event.signaledValue,
    };
    VkSemaphoreCreateInfo semaphore = {.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &type};
    VK_CHECK(vkCreateSemaphore(device, &semaphore, NULL, &timeline));
    VkImportMetalIOSurfaceInfoEXT imported = {
        .sType = VK_STRUCTURE_TYPE_IMPORT_METAL_IO_SURFACE_INFO_EXT,
        .ioSurface = (__bridge IOSurfaceRef)surface,
    };
    VkImageCreateInfo target = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .pNext = &imported,
        .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_B8G8R8A8_UNORM, .extent = {width, height, 1},
        .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL, .usage = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };
    VK_CHECK(vkCreateImage(device, &target, NULL, &image));
    VkMemoryRequirements requirements;
    vkGetImageMemoryRequirements(device, image, &requirements);
    imageMemory = allocate(gpu, device, requirements, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    VK_CHECK(vkBindImageMemory(device, image, imageMemory, 0));
    VkBufferCreateInfo buffer = {
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = bytes + bytes,
        .usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT,
    };
    VK_CHECK(vkCreateBuffer(device, &buffer, NULL, &staging));
    vkGetBufferMemoryRequirements(device, staging, &requirements);
    stagingMemory = allocate(gpu, device, requirements,
        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    VK_CHECK(vkBindBufferMemory(device, staging, stagingMemory, 0));
    VK_CHECK(vkMapMemory(device, stagingMemory, 0, bytes, 0, &pixels));
    VkCommandPoolCreateInfo poolInfo = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = family,
        .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
    };
    VK_CHECK(vkCreateCommandPool(device, &poolInfo, NULL, &pool));
    VkCommandBufferAllocateInfo allocation = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1,
    };
    VK_CHECK(vkAllocateCommandBuffers(device, &allocation, &command));
    VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    VK_CHECK(vkBeginCommandBuffer(command, &begin));
    [self transition:VK_IMAGE_LAYOUT_UNDEFINED to:VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL
              source:0 destination:VK_ACCESS_TRANSFER_READ_BIT];
    VK_CHECK(vkEndCommandBuffer(command));
    VkSubmitInfo initialize = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &command,
    };
    VK_CHECK(vkQueueSubmit(queue, 1, &initialize, VK_NULL_HANDLE));
    VK_CHECK(vkQueueWaitIdle(queue));
    return self;
}

- (void)transition:(VkImageLayout)from to:(VkImageLayout)to
            source:(VkAccessFlags)source destination:(VkAccessFlags)destination {
    VkImageMemoryBarrier barrier = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .image = image,
        .srcAccessMask = source, .dstAccessMask = destination, .oldLayout = from, .newLayout = to,
        .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .subresourceRange = {.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1},
    };
    vkCmdPipelineBarrier(command, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         0, 0, NULL, 0, NULL, 1, &barrier);
}

- (void)submit:(Submission)submission {
    VkCommandBufferBeginInfo begin = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    VK_CHECK(vkBeginCommandBuffer(command, &begin));
    VkBufferImageCopy region = {
        .imageSubresource = {.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1},
        .imageExtent = {width, height, 1},
    };
    vkCmdCopyImageToBuffer(command, image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, staging, 1, &region);
    for (unsigned y = 0; y < height; y++) {
        uint8_t value = submission.release * height + y;
        uint32_t pattern;
        memset(&pattern, value, sizeof(pattern));
        vkCmdFillBuffer(command, staging, bytes + y * row, row, pattern);
    }
    VkMemoryBarrier ready = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER, .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
        .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT | VK_ACCESS_HOST_READ_BIT,
    };
    vkCmdPipelineBarrier(command, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT | VK_PIPELINE_STAGE_HOST_BIT, 0,
                         1, &ready, 0, NULL, 0, NULL);
    [self transition:VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL to:VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL
              source:VK_ACCESS_TRANSFER_READ_BIT destination:VK_ACCESS_TRANSFER_WRITE_BIT];
    region.bufferOffset = bytes;
    vkCmdCopyBufferToImage(command, staging, image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
    [self transition:VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL to:VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL
              source:VK_ACCESS_TRANSFER_WRITE_BIT destination:VK_ACCESS_TRANSFER_READ_BIT];
    VK_CHECK(vkEndCommandBuffer(command));
    VkTimelineSemaphoreSubmitInfo points = {
        .sType = VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO,
        .waitSemaphoreValueCount = 1, .pWaitSemaphoreValues = &submission.acquire,
        .signalSemaphoreValueCount = 1, .pSignalSemaphoreValues = &submission.release,
    };
    VkPipelineStageFlags wait = VK_PIPELINE_STAGE_TRANSFER_BIT;
    VkSubmitInfo submit = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .pNext = &points,
        .waitSemaphoreCount = 1, .pWaitSemaphores = &timeline, .pWaitDstStageMask = &wait,
        .commandBufferCount = 1, .pCommandBuffers = &command,
        .signalSemaphoreCount = 1, .pSignalSemaphores = &timeline,
    };
    VK_CHECK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
}

- (uint64_t)readback:(uint64_t)point {
    VK_CHECK(vkQueueWaitIdle(queue));
    verify(pixels, point);
    uint64_t observed;
    VK_CHECK(vkGetSemaphoreCounterValue(device, timeline, &observed));
    return observed;
}

- (void)dealloc {
    vkDestroyCommandPool(device, pool, NULL);
    vkUnmapMemory(device, stagingMemory);
    vkDestroyBuffer(device, staging, NULL);
    vkFreeMemory(device, stagingMemory, NULL);
    vkDestroyImage(device, image, NULL);
    vkFreeMemory(device, imageMemory, NULL);
    vkDestroySemaphore(device, timeline, NULL);
    vkDestroyDevice(device, NULL);
    PFN_vkDestroyDebugUtilsMessengerEXT destroyMessenger =
        (PFN_vkDestroyDebugUtilsMessengerEXT)vkGetInstanceProcAddr(instance, "vkDestroyDebugUtilsMessengerEXT");
    if (!destroyMessenger) errx(EXIT_FAILURE, "vkDestroyDebugUtilsMessengerEXT unavailable");
    destroyMessenger(instance, messenger, NULL);
    vkDestroyInstance(instance, NULL);
}
@end

@interface Receiver : NSObject <NSXPCListenerDelegate, Import>
@property(nonatomic, copy) NSString *path;
@property(nonatomic) Class consumerClass;
@end

@implementation Receiver
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(Import)];
    connection.exportedObject = self;
    [connection resume];
    return YES;
}
- (void)importSurface:(IOSurface *)surface event:(MTLSharedEventHandle *)handle
                reply:(void (^)(uint64_t))reply {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    id<MTLSharedEvent> event = [device newSharedEventWithHandle:handle];
    if (!event) errx(EXIT_FAILURE, "unable to import event");
    id<Consumer> consumer = [[self.consumerClass alloc] initWithDevice:device surface:surface event:event];
    if (!consumer) errx(EXIT_FAILURE, "unable to create consumer");
    int fd = endpoint(self.path.fileSystemRepresentation, NO);
    reply(device.registryID);
    for (unsigned frame = 0; frame < frames; frame++) {
        Submission submit;
        exchange(fd, &submit, sizeof(submit), NO);
        [consumer submit:submit];
        exchange(fd, &submit.acquire, sizeof(submit.acquire), YES);
        uint64_t observed = [consumer readback:submit.acquire];
        if (frame + 1 == frames) consumer = nil;
        exchange(fd, &observed, sizeof(observed), YES);
    }
    close(fd);
}
@end

static void produce(NSString *label, const char *path) {
    int listener = endpoint(path, YES);
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLSharedEvent> event = [device newSharedEvent];
    if (!queue || !event) errx(EXIT_FAILURE, "GPU device, queue or event unavailable");
    IOSurface *surface = [[IOSurface alloc] initWithProperties:@{
        (id)kIOSurfaceWidth: @(width), (id)kIOSurfaceHeight: @(height),
        (id)kIOSurfaceBytesPerElement: @(sizeof(uint32_t)), (id)kIOSurfaceBytesPerRow: @(row),
        (id)kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA)
    }];
    if (!surface) errx(EXIT_FAILURE, "IOSurface allocation failed");
    id<MTLTexture> target = texture(device, surface);
    NSXPCConnection *connection = [[NSXPCConnection alloc] initWithMachServiceName:label options:0];
    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(Import)];
    [connection resume];
    id<Import> proxy = [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) {
        errx(EXIT_FAILURE, "XPC import: %s", error.description.UTF8String);
    }];
    [proxy importSurface:surface event:[event newSharedEventHandle] reply:^(uint64_t registry) {
        if (registry != device.registryID) errx(EXIT_FAILURE, "Metal device mismatch");
    }];
    int fd = accept(listener, NULL, NULL);
    if (fd < 0) err(EXIT_FAILURE, "accept");
    pid_t peer;
    socklen_t len = sizeof(peer);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &len)) err(EXIT_FAILURE, "peer PID");
    if (peer == getpid() || peer != connection.processIdentifier) errx(EXIT_FAILURE, "peer mismatch");
    fprintf(stderr, "Metal %s registry %llu producer %d consumer %d\n",
            device.name.UTF8String, device.registryID, getpid(), peer);
    uint64_t point = event.signaledValue;
    for (unsigned frame = 0; frame < frames; frame++) {
        Submission submit = { .acquire = point + 1, .release = point + 2 };
        exchange(fd, &submit, sizeof(submit), YES);
        uint64_t queued;
        exchange(fd, &queued, sizeof(queued), NO);
        if (queued != submit.acquire || event.signaledValue != point)
            errx(EXIT_FAILURE, "consumer did not queue ahead of acquire");
        id<MTLCommandBuffer> writeCommand = [queue commandBuffer];
        paint(writeCommand, target, submit.acquire);
        [writeCommand encodeSignalEvent:event value:submit.acquire];
        [writeCommand commit];
        id<MTLCommandBuffer> readCommand = [queue commandBuffer];
        [readCommand encodeWaitForEvent:event value:submit.release];
        id<MTLBuffer> output = snapshot(readCommand, target);
        [readCommand commit];
        complete(writeCommand);
        complete(readCommand);
        verify(output.contents, submit.release);
        uint64_t observed;
        exchange(fd, &observed, sizeof(observed), NO);
        if (observed != submit.release || event.signaledValue != submit.release)
            errx(EXIT_FAILURE, "release not observed");
        point = submit.release;
    }
    close(fd);
    close(listener);
    [connection invalidate];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 4) errx(EXIT_FAILURE, "expected role label path");
        NSString *label = @(argv[2]);
        if (!strcmp(argv[1], "producer")) {
            produce(label, argv[3]);
            return EXIT_SUCCESS;
        }
        Receiver *receiver = [Receiver new];
        if (!strcmp(argv[1], "metal")) receiver.consumerClass = MetalConsumer.class;
        else if (!strcmp(argv[1], "vulkan")) receiver.consumerClass = VulkanConsumer.class;
        else errx(EXIT_FAILURE, "unknown consumer %s", argv[1]);
        receiver.path = @(argv[3]);
        NSXPCListener *listener = [[NSXPCListener alloc] initWithMachServiceName:label];
        listener.delegate = receiver;
        [listener resume];
        [[NSRunLoop currentRunLoop] run];
        [listener invalidate];
        return EXIT_FAILURE;
    }
}
