// Offscreen subtitle study. RGB is linear display light in nits throughout.
// The cue coverage is immutable. Only its immediate surroundings need metering.
#include <metal_stdlib>
using namespace metal;

struct Exposure {
    uint2 origin;
    float frameDuration;
    float paperWhite;
    float peak;
    uint reset;
};

constexpr sampler bilinear(coord::pixel, address::clamp_to_edge, filter::linear);
constexpr sampler transparent(coord::pixel, address::clamp_to_zero, filter::linear);
constant float3 rec709 = float3(.2126, .7152, .0722);

// Match the soft edge of the PQ comparison. Mixing the mask in linear light
// instead gives dark scenes a much heavier apparent font weight.
inline float3 pqCode(float3 nits) {
    float3 y = pow(saturate(nits / 10000), float3(2610.f / 16384.f));
    return pow((3424 + 77216 * y) / (4096 + 76544 * y), float3(2523.f / 32.f));
}
inline float3 compositeInk(float3 bg, float3 ink, float coverage) {
    if (coverage == 0) return bg;
    float3 y = pow(mix(pqCode(bg), pqCode(ink), coverage), float3(32.f / 2523.f));
    return 10000 * pow(max(4096 * y - 3424, 0.f) / (77216 - 76544 * y), float3(16384.f / 2610.f));
}

// One 16 px cell covers a few strokes. Broad overlapping samples keep a single
// specular pixel from toggling a letter. Reset the meter on cuts and seeks.
kernel void meterCaption(texture2d<float, access::sample> frame [[texture(0)]],
                         texture2d<float, access::read_write> history [[texture(1)]],
                         constant Exposure &settings [[buffer(0)]], uint2 cell [[thread_position_in_grid]]) {
    if (cell.x >= history.get_width() || cell.y >= history.get_height()) return;
    float2 center = float2(settings.origin) + 16 * float2(cell) + 8;
    float mean = 0, hot = 0, weight = 0;
    for (int y = -4; y <= 4; ++y) {
        for (int x = -4; x <= 4; ++x) {
            float2 d = float2(x, y);
            float luminance = dot(frame.sample(bilinear, center + d * 7).rgb, rec709) / settings.paperWhite;
            float w = exp2(-.14 * dot(d, d));
            mean += min(luminance, 2.4f) * w;
            hot += smoothstep(.45f, 1.2f, luminance) * w;
            weight += w;
        }
    }
    float2 current = float2(mean, hot) / weight;
    float2 prior = history.read(cell).rg;
    float2 seconds = select(float2(.26), float2(.042), current > prior);
    float2 filtered = settings.reset ? current : mix(prior, current, 1 - exp(-settings.frameDuration / seconds));
    history.write(float4(filtered, 0, 1), cell);
}

// Channels encode the softened Core Text mask and two wider penumbras computed once per cue.
// The same function accepts a coverage texture from libass.
inline float3 subtitleLight(float3 bg, float2 p, uint look, texture2d<float> ink,
                            texture2d<float> meter, constant Exposure &s) {
    float3 a = ink.sample(transparent, p).rgb;
    if (max(a.r, max(a.g, a.b)) < .0001f) return bg;
    float3 white = float3(s.paperWhite);
    if (look == 0) return compositeInk(bg, white, a.r);

    float2 uv = p * (1.0f / 16);
    float2 level = meter.sample(bilinear, uv).rg;
    float local = dot(bg, rec709) / s.paperWhite;
    float exposure = smoothstep(.075f, .8f, level.x + .6f * level.y);
    float need = max(exposure, smoothstep(.16f, .95f, local));
    float contact = saturate(a.g * 2.1);
    float veil = 1 - exp(-5.0f * a.b);
    float headroom = max(0.0f, s.peak / s.paperWhite - 1.0f);
    if (look == 1) {
        // Throw the soft shadow away from the nearest bright area.
        float direction = meter.sample(bilinear, uv + float2(2, 0)).r
                        - meter.sample(bilinear, uv - float2(2, 0)).r;
        float penumbra = ink.sample(transparent, p + float2(4 * tanh(direction), -3)).g;
        float stop = need * smoothstep(.025f, .31f, local) *
                     (2.8f * saturate(2.4f * penumbra) + 1.55f * veil + 1.75f * contact);
        bg *= exp2(-stop);
    } else if (look == 2) {
        // Dark ink in a sustained patch of white. Brief glints keep the original polarity.
        float negative = smoothstep(.61f, .76f, level.x + .28f * level.y);
        float3 shade = bg * exp2(-3.9f * need * contact);
        float3 bounce = max(bg, float3(.86f, .76f, .64f) * s.paperWhite * contact);
        bg = mix(shade, bounce, negative);
        white = compositeInk(white, float3(6.f, 5.f, 4.f), negative);
    } else if (look == 3) {
        // A deliberately emissive option. No shadow or darkening of the picture.
        float gain = min(headroom, 1.8f) * exposure;
        white *= 1 + gain;
        bg = min(float3(s.peak), bg + s.paperWhite * gain * float3(.079, .060, .038) * veil);
    } else {
        // Feather the exposure of the picture through the shapes of the letters.
        // Compress just the excess light while preserving the hue of reflections.
        float amount = 1 - exp(-3.35f * (.92f * contact + 1.13f * veil));
        float floor = .031f;
        float knee = mix(.19f, .027f, exposure);
        float excess = max(0.f, local - floor);
        float remove = excess * excess / (knee + excess);
        bg *= 1 - amount * remove / max(local, .0001f);
        white *= 1 + min(.40f, headroom) * exposure;
    }
    return compositeInk(bg, white, a.r);
}
