#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <mpv/client.h>
#include <mpv/render.h>
#include <mpv/render_mtl.h>
#include <stdbool.h>
#include <stdio.h>
#include <unistd.h>

static void fail(const char *step, int error)
{
    fprintf(stderr, "%s: %s (%d)\n", step, mpv_error_string(error), error);
    exit(1);
}

@interface ChromaLayer : CAMetalLayer
@property(nonatomic, strong) id<CAMetalDrawable> lastDrawable;
@end

@implementation ChromaLayer
- (id<CAMetalDrawable>)nextDrawable
{
    self.lastDrawable = [super nextDrawable];
    return self.lastDrawable;
}
@end

// Read a colored region of the same paused SDR frame for each filter. Retain
// the first drawable until the swapchain has retired its command buffer.
static NSData *sampleChroma(mpv_handle *mpv, mpv_render_context *render,
                            ChromaLayer *layer, const char *filter)
{
    int error = mpv_set_property_string(mpv, "cscale", filter);
    if (error < 0)
        fail("cscale", error);
    id<CAMetalDrawable> first = nil;
    for (NSUInteger i = 0; i < layer.maximumDrawableCount; i++) @autoreleasepool {
        mpv_render_context_update(render);
        mpv_render_param params[] = {{0}};
        error = mpv_render_context_render(render, params);
        if (error < 0)
            fail("chroma render", error);
        if (!i)
            first = layer.lastDrawable;
    }
    id<MTLTexture> texture = first.texture;
    if (texture.pixelFormat != MTLPixelFormatBGRA8Unorm || texture.width < 512 || texture.height < 128 ||
        texture.width != layer.drawableSize.width || texture.height != layer.drawableSize.height)
        fail("chroma drawable", MPV_ERROR_GENERIC);
    enum { stride = 512 * 4, bytes = stride * 128 };
    id<MTLBuffer> buffer = [layer.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> command = [[layer.device newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(512, 128, 1) toBuffer:buffer destinationOffset:0
   destinationBytesPerRow:stride destinationBytesPerImage:bytes];
    [blit endEncoding];
    [command commit];
    [command waitUntilCompleted];
    if (command.status != MTLCommandBufferStatusCompleted)
        fail("chroma readback", MPV_ERROR_GENERIC);
    return [NSData dataWithBytes:buffer.contents length:bytes];
}

static void checkChroma(mpv_handle *mpv, mpv_render_context *render, ChromaLayer *layer,
                        int64_t width, int64_t height)
{
    const int sizes[] = {960, (int)width, 960};
    for (int i = 0; i < 3; i++) @autoreleasepool {
        layer.drawableSize = CGSizeMake(sizes[i], round((double)height * sizes[i] / width));
        NSData *automatic = sampleChroma(mpv, render, layer, "");
        NSData *bilinear = sampleChroma(mpv, render, layer, "bilinear");
        NSData *lanczos = sampleChroma(mpv, render, layer, "lanczos");
        bool reduced4K = (width == 3840 || width == 4096) && sizes[i] == 960;
        NSData *expected = reduced4K ? bilinear : lanczos;
        if ([bilinear isEqual:lanczos] || ![automatic isEqual:expected]) {
            fprintf(stderr, "Unexpected chroma for %lld → %d\n", width, sizes[i]);
            exit(1);
        }
    }
    printf("chroma ok: %lld × %lld, reduced → native → reduced\n", width, height);
}

int main(int argc, const char **argv)
{
    if (argc != 2 && argc != 3) {
        fprintf(stderr, "usage: %s <video> [expected-hwdec|--chroma]\n", argv[0]);
        return 2;
    }

    @autoreleasepool {
        bool chroma = argc == 3 && !strcmp(argv[2], "--chroma");
        CAMetalLayer *layer = chroma ? [ChromaLayer layer] : [CAMetalLayer layer];
        layer.device = MTLCreateSystemDefaultDevice();
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES;
        layer.drawableSize = CGSizeMake(320, 180);
        mpv_handle *mpv = mpv_create();
        if (!mpv)
            fail("mpv_create", MPV_ERROR_NOMEM);
        mpv_set_option_string(mpv, "vo", "libmpv");
        mpv_set_option_string(mpv, "ao", "null");
        mpv_set_option_string(mpv, "hwdec", "auto");
        mpv_set_option_string(mpv, "video-sync", "display-desync");
        mpv_set_option_string(mpv, "screenshot-sw", "yes");
        if (chroma) {
            mpv_set_option_string(mpv, "pause", "yes");
            mpv_set_option_string(mpv, "dither", "ordered");
        }
        int error = mpv_initialize(mpv);
        if (error < 0)
            fail("mpv_initialize", error);

        mpv_metal_init_params metal = {
            .layer = (__bridge void *)layer,
            .metal_device = (__bridge void *)layer.device,
        };
        const char *api = MPV_RENDER_API_TYPE_METAL;
        mpv_render_param create_params[] = {
            {MPV_RENDER_PARAM_API_TYPE, (void *)api},
            {MPV_RENDER_PARAM_METAL_INIT_PARAMS, &metal},
            {MPV_RENDER_PARAM_INVALID, NULL},
        };
        mpv_render_context *render = NULL;
        error = mpv_render_context_create(&render, mpv, create_params);
        if (error < 0)
            fail("mpv_render_context_create(metal)", error);
        if (chroma)
            layer.framebufferOnly = NO;

        const char *command[] = {"loadfile", argv[1], NULL};
        error = mpv_command(mpv, command);
        if (error < 0)
            fail("loadfile", error);

        bool configured = false, ready = false;
        int rendered = 0;
        for (int tick = 0; tick < 600 && (chroma ? !ready : rendered < 60); tick++) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.001, false);

            for (;;) {
                mpv_event *event = mpv_wait_event(mpv, 0);
                if (event->event_id == MPV_EVENT_NONE)
                    break;
                if (event->event_id == MPV_EVENT_VIDEO_RECONFIG)
                    configured = true;
                if (event->event_id == MPV_EVENT_PLAYBACK_RESTART)
                    ready = true;
                if (event->event_id == MPV_EVENT_SHUTDOWN)
                    fail("unexpected shutdown", MPV_ERROR_GENERIC);
            }

            if (mpv_render_context_update(render) & MPV_RENDER_UPDATE_FRAME) {
                int flip = 0;
                mpv_render_param frame_params[] = {
                    {MPV_RENDER_PARAM_FLIP_Y, &flip},
                    {MPV_RENDER_PARAM_INVALID, NULL},
                };
                error = mpv_render_context_render(render, frame_params);
                if (error < 0)
                    fail("mpv_render_context_render(metal)", error);
                rendered++;
            }
            usleep(10000);
        }

        int64_t width = 0;
        error = mpv_get_property(mpv, "video-params/w", MPV_FORMAT_INT64, &width);
        if (!configured || rendered == 0 || error < 0 || width <= 0) {
            fprintf(stderr, "smoke incomplete: configured=%d rendered=%d width=%lld error=%d\n",
                    configured, rendered, width, error);
            return 2;
        }

        if (chroma) {
            int64_t height = 0;
            error = mpv_get_property(mpv, "video-params/h", MPV_FORMAT_INT64, &height);
            if (!ready || error < 0 || height <= 0)
                fail("paused chroma fixture", MPV_ERROR_GENERIC);
            checkChroma(mpv, render, (ChromaLayer *)layer, width, height);
            mpv_render_context_free(render);
            mpv_terminate_destroy(mpv);
            return 0;
        }

        char *hwdec = mpv_get_property_string(mpv, "hwdec-current");
        if (argc == 3 && (!hwdec || strcmp(hwdec, argv[2]) != 0)) {
            fprintf(stderr, "Expected %s, got %s\n", argv[2], hwdec ?: "none");
            mpv_free(hwdec);
            return 3;
        }
        printf("Selected hardware decoder: %s\n", hwdec ?: "none");
        mpv_free(hwdec);

        NSString *screenshotPath = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"yina-metal-smoke.png"];
        unlink(screenshotPath.fileSystemRepresentation);
        const char *screenshotCommand[] = {
            "screenshot-to-file", screenshotPath.fileSystemRepresentation, getenv("YINA_TEST_WINDOW_SCREENSHOT") ? "window" : "subtitles", NULL
        };
        error = mpv_command_async(mpv, 1, screenshotCommand);
        if (error < 0)
            fail("screenshot-to-file", error);

        bool screenshotDone = false;
        for (int tick = 0; tick < 600 && !screenshotDone; tick++) {
            for (;;) {
                mpv_event *event = mpv_wait_event(mpv, 0);
                if (event->event_id == MPV_EVENT_NONE)
                    break;
                if (event->event_id == MPV_EVENT_COMMAND_REPLY && event->reply_userdata == 1) {
                    if (event->error < 0)
                        fail("screenshot command reply", event->error);
                    screenshotDone = true;
                }
                if (event->event_id == MPV_EVENT_SHUTDOWN)
                    fail("unexpected shutdown", MPV_ERROR_GENERIC);
            }

            if (mpv_render_context_update(render) & MPV_RENDER_UPDATE_FRAME) {
                int flip = 0;
                mpv_render_param frame_params[] = {
                    {MPV_RENDER_PARAM_FLIP_Y, &flip},
                    {MPV_RENDER_PARAM_INVALID, NULL},
                };
                error = mpv_render_context_render(render, frame_params);
                if (error < 0)
                    fail("mpv_render_context_render(screenshot)", error);
            }
            usleep(10000);
        }
        if (!screenshotDone || access(screenshotPath.fileSystemRepresentation, R_OK) != 0) {
            fprintf(stderr, "software screenshot smoke failed: reply=%d path=%s\n",
                    screenshotDone, screenshotPath.fileSystemRepresentation);
            return 2;
        }
        unlink(screenshotPath.fileSystemRepresentation);

        printf("metal smoke ok: configured=%d rendered=%d screenshot=1 width=%lld device=%s\n",
               configured, rendered, width, layer.device.name.UTF8String);
        mpv_render_context_free(render);
        mpv_terminate_destroy(mpv);
    }
    return 0;
}
