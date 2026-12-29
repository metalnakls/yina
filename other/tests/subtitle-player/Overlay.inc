// Compiled only into the preview's private libplacebo. Each draw remains on
// libplacebo's render thread and in its command buffer, before presentation.
#include <libplacebo/renderer.h>
@protocol CaptionPreview
- (BOOL)drawCaption:(id<MTLCommandBuffer>)cmd destination:(id<MTLTexture>)target
           coverage:(id<MTLTexture>)mask parts:(const void *)parts count:(int)count;
- (void)willPresent:(id<MTLCommandBuffer>)cmd texture:(id<MTLTexture>)target;
@end

static _Thread_local pl_swapchain caption_frame;

bool caption_draw(pl_tex fbo, const struct pl_overlay *ol)
{
    if (!caption_frame || !ol->num_parts || ol->num_parts > 80 ||
        ol->mode != PL_OVERLAY_MONOCHROME || ol->coords != PL_OVERLAY_COORDS_DST_FRAME)
        return false;
    struct metal_sw *p = PL_PRIV(caption_frame);
    if (fbo != p->backbuffer)
        return false;

    id layer = (__bridge id)p->params.layer;
    if (![layer respondsToSelector:@selector(drawCaption:destination:coverage:parts:count:)])
        return false;

    // Styled, coloured and image overlays take the unmodified renderer path.
    bool visible = false;
    for (int i = 0; i < ol->num_parts; ++i) {
        const float *c = ol->parts[i].color;
        if (c[3] <= 0.0f) continue;
        if (c[0] < .999f || c[1] < .999f || c[2] < .999f) return false;
        visible = true;
    }
    if (!visible) return false;

    _Static_assert(sizeof(struct pl_overlay_part) == 12 * sizeof(float), "Unexpected overlay layout");
    pl_gpu gpu = caption_frame->gpu;
    id<MTLTexture> mask = (__bridge id<MTLTexture>)pl_metal_unwrap(gpu, ol->tex);
    id<MTLTexture> target = (__bridge id<MTLTexture>)pl_metal_unwrap(gpu, fbo);
    struct pl_gpu_metal *gp = PL_PRIV(gpu);
    return [layer drawCaption:metal_cmd_get(gp) destination:target coverage:mask
                       parts:ol->parts count:ol->num_parts];
}

__attribute__((visibility("default"))) int subtitle_preview_abi(void) { return 1; }
