#include <metal_stdlib>
using namespace metal;

// Use mpv's exact glyph coordinates and alpha, including the 0.42 blur.
// Each track gets one neutral brightness, uniform across every line.
struct Part {
    float4 src, dst, color;
};
struct Settings {
    float2 target;
    float dt, limit;
    uint clear, paused;
};
struct Meter {
    atomic_uint bins[32];
    float4 white; // encoded level, filtered nits, target nits, sample weight
    float4 scene; // highlight, lower band, gray latch, time near clipping
};

inline float pqCode(float nits) {
    float p = pow(nits / 10000.f, 2610.f / 16384.f);
    return pow((3424.f + 77216.f*p) / (4096.f + 76544.f*p), 2523.f/32.f);
}

inline float nits(float code, bool pq) {
    if (!pq) return 203 * (code <= .04045f ? code/12.92f : pow((code+.055f)/1.055f,2.4f));
    float p = pow(code,32.f/2523.f);
    return 10000 * pow(max(4096*p-3424,0.f)/(77216-76544*p),16384.f/2610.f);
}

inline float encode(float light, bool pq) {
    return pq ? pqCode(light) : 1.055f * pow(light/203.f,1.f/2.4f) - .055f;
}

// Average only the fraction of this bin in the requested percentile range.
// One SIMD group handles the entire histogram. Tiny specular glints never
// set the target, and a single passing reflection cannot invert half a word.
inline float band(float signal, float start, float end, float low, float high) {
    float mass = max(0.f,min(end,high)-max(start,low));
    return simd_sum(mass * signal) / (high-low);
}

kernel void settle(device Meter &meter [[buffer(0)]], constant Settings &s [[buffer(1)]],
                   uint i [[thread_index_in_simdgroup]]) {
    float weight = float(atomic_exchange_explicit(&meter.bins[i],0u,memory_order_relaxed));
    float total = simd_sum(weight);
    float start = simd_prefix_exclusive_sum(weight) / max(total,1.f);
    float end = start + weight / max(total,1.f);
    float signal = (i+.5f)/32;
    float upper = band(signal,start,end,.65f,.87f);
    float lower = band(signal,start,end,.20f,.44f);
    if (i != 0) return;

    bool pq = s.limit > 1;
    float limit = pq ? s.limit : 203.f;
    if (s.clear || total == 0) {
        meter.white = float4(encode(180,pq),180,180,0);
        meter.scene = 0;
        return;
    }
    float high = nits(upper,pq);
    float base = nits(lower,pq);
    float4 last = meter.scene;
    bool fresh = meter.white.w == 0 || s.paused;

    // Aim above the brighter strokes. When the display runs out of separation,
    // use neutral gray only if the darker portion of the line supports it too.
    bool glare = high * 1.55f > limit && base > min(76.f,.30f*limit);
    bool hold = high * 1.90f > limit && base > min(49.f,.20f*limit);
    float dwell = glare ? min(.1f,last.w+s.dt) : 0;
    bool gray = fresh ? glare : (last.z > 0 ? hold : dwell >= .055f);
    float target = gray ? clamp(.34f * base,44.f,86.f) : min(limit,180.f+1.9f*high);

    // Stay ahead of a rising highlight, then release slowly. Move through
    // equal luminance quickly when crossing over to the gray fallback.
    float previous = meter.white.y;
    bool crossing = gray != (last.z > 0);
    float tau = crossing ? .027f : (target > previous ? .068f : .115f);
    float light = fresh ? target : mix(previous,target,1-exp(-s.dt/tau));
    if (gray) light = min(light,max(target,.65f*base));
    else light = max(light,1.30f*high+32.f);
    if (!gray && high < 35.f) light = min(light,280.f);
    light = min(light,limit);

    meter.white = float4(encode(light,pq),light,target,total);
    meter.scene = float4(high,base,gray ? 1.f : 0.f,dwell);
}

struct Vertex {
    float4 position [[position]];
    float2 uv;
    float alpha [[flat]];
};

vertex Vertex shape(uint v [[vertex_id]], uint i [[instance_id]],
                    constant Part *parts [[buffer(0)]], constant Settings &s [[buffer(1)]]) {
    Part part = parts[i];
    float2 u = float2(v & 1, v >> 1);
    float2 pos = mix(part.dst.xy,part.dst.zw,u);
    Vertex o;
    o.position = float4(pos/s.target * float2(2,-2) + float2(-1,1), 0, 1);
    o.uv = mix(part.src.xy,part.src.zw,u);
    o.alpha = part.color.a;
    return o;
}

fragment float4 illuminate(Vertex in [[stage_in]], float4 image [[color(0)]],
                           texture2d<half> atlas [[texture(0)]],
                           device Meter &meter [[buffer(0)]], constant Settings &s [[buffer(1)]]) {
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float alpha = float(atlas.sample(linear,in.uv).r) * in.alpha;
    if (alpha <= 0) discard_fragment();

    // Read the picture through the lettering before blending. No extra
    // picture pass, CPU readback, glow, shadow or outline.
    uint2 pixel = uint2(in.position.xy);
    if (((pixel.x + 3*pixel.y) & 3u) == 0 && alpha > .12f) {
        float3 weights = s.limit > 1 ? float3(.2627,.678,.0593) : float3(.2126,.7152,.0722);
        uint bin = min(31u,uint(saturate(dot(image.rgb,weights))*32));
        atomic_fetch_add_explicit(&meter.bins[bin],uint(255*alpha+.5f),memory_order_relaxed);
    }
    return float4(mix(image.rgb,float3(meter.white.x),alpha),image.a);
}
