#import <CoreVideo/CVPixelBuffer.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <IOSurface/IOSurfaceObjC.h>
#import <Metal/Metal.h>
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

static void verify(id<MTLBuffer> output, uint64_t point) {
    const uint8_t *pixels = output.contents;
    for (NSUInteger i = 0; i < bytes; i++) {
        uint8_t expected = point * height + i / row;
        if (pixels[i] != expected)
            errx(EXIT_FAILURE, "point %llu byte %lu: expected %u got %u", point, i, expected, pixels[i]);
    }
    fprintf(stderr, "pid %d verified %d GPU bytes at point %llu\n", getpid(), bytes, point);
}

@interface Receiver : NSObject <NSXPCListenerDelegate, Import>
@property(nonatomic, copy) NSString *path;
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
    id<MTLCommandQueue> queue = [device newCommandQueue];
    if (!event || !queue) errx(EXIT_FAILURE, "unable to import event or create queue");
    id<MTLTexture> target = texture(device, surface);
    int fd = endpoint(self.path.fileSystemRepresentation, NO);
    reply(device.registryID);
    for (unsigned frame = 0; frame < frames; frame++) {
        Submission submit;
        exchange(fd, &submit, sizeof(submit), NO);
        id<MTLCommandBuffer> command = [queue commandBuffer];
        [command encodeWaitForEvent:event value:submit.acquire];
        id<MTLBuffer> output = snapshot(command, target);
        paint(command, target, submit.release);
        [command encodeSignalEvent:event value:submit.release];
        [command commit];
        exchange(fd, &submit.acquire, sizeof(submit.acquire), YES);
        complete(command);
        verify(output, submit.acquire);
        uint64_t observed = event.signaledValue;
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
        verify(output, submit.release);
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
        receiver.path = @(argv[3]);
        NSXPCListener *listener = [[NSXPCListener alloc] initWithMachServiceName:label];
        listener.delegate = receiver;
        [listener resume];
        [[NSRunLoop currentRunLoop] run];
        [listener invalidate];
        return EXIT_FAILURE;
    }
}
