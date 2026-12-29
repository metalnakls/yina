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
    uint clear, paused, parts;
};
struct Meter {
    float4 white; // encoded level, filtered nits, target nits, sample weight
    float4 scene; // highlight, lower band, gray mix, change in signal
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

// Sample the current drawable only inside mpv's text quads. The histogram
// lives in a single threadgroup and is consumed before the glyphs are drawn.
kernel void settle(device Meter &meter [[buffer(0)]], constant Settings &s [[buffer(1)]],
                   constant Part *parts [[buffer(2)]], texture2d<half> atlas [[texture(0)]],
                   texture2d<float,access::read> frame [[texture(1)]],
                   uint i [[thread_index_in_threadgroup]]) {
    threadgroup atomic_uint bins[32];
    if (i < 32) atomic_store_explicit(&bins[i],0u,memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    bool pq = s.limit > 1;
    float3 weights = pq ? float3(.2627,.678,.0593) : float3(.2126,.7152,.0722);
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float spacing = max(2.f, s.target.y/430.f);
    for(uint k=0; k<s.parts; ++k) {
        Part part = parts[k];
        if (part.color.a <= 0) continue;
        float2 size = part.dst.zw-part.dst.xy;
        uint2 grid = uint2(max(float2(1),ceil(size/spacing)));
        for (uint j=i; j<grid.x*grid.y; j+=256) {
            float2 uv = (float2(j%grid.x,j/grid.x)+.5f)/float2(grid);
            float2 pos = part.dst.xy+uv*size;
            if (any(pos<0.f) || any(pos>=s.target)) continue;
            float alpha = float(atlas.sample(linear, mix(part.src.xy,part.src.zw,uv)).r) * part.color.a;
            if (alpha <= .12f) continue;
            float code = dot(frame.read(uint2(pos)).rgb,weights);
            uint bin = min(31u,uint(saturate(code)*32));
            atomic_fetch_add_explicit(&bins[bin],uint(255*alpha+.5f),memory_order_relaxed);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i>=32) return;
    float weight = float(atomic_load_explicit(&bins[i],memory_order_relaxed));
    float total = simd_sum(weight);
    float start = simd_prefix_exclusive_sum(weight) / max(total,1.f);
    float end = start + weight / max(total,1.f);
    float signal = (i+.5f)/32;
    float upper = band(signal,start,end,.65f,.87f);
    float lower = band(signal,start,end,.20f,.44f);
    if (i != 0) return;

    float limit = pq ? s.limit : 203.f;
    float high = nits(upper,pq);
    float base = nits(lower,pq);
    float white = min(limit,180.f + 1.9f*high);
    float gray = clamp(.34f*base,44.f,86.f);

    // No dwell or polarity switch. Start rolling off as bright detail spreads
    // across the caption. Interpolate in display code so the fade reads evenly.
    float pressure = smoothstep(.30f,.74f,high/limit);
    float spread = smoothstep(28.f,clamp(.31f*limit,80.f,128.f),base);
    float amount = pressure * spread;
    float target = mix(encode(white,pq),encode(gray,pq),amount);
    float value = target;
    bool fresh = s.clear || s.paused || meter.white.w == 0;
    if (!fresh) {
        float delta = target - meter.white.x;
        float maxStep = (pq ? 1.18f : 3.0f)*clamp(s.dt,.001f,1.f/24);
        float fraction = 1-exp(-s.dt/mix(.086f,.014f,smoothstep(.10f,.70f,abs(delta)/maxStep)));
        value = meter.white.x + maxStep*tanh(fraction*delta/maxStep);
    }
    value = min(value,encode(limit,pq));
    meter.scene = float4(high,base,amount,fresh ? 0 : abs(value-meter.white.x));
    meter.white = float4(value,nits(value,pq),nits(target,pq),total);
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
                           device const Meter &meter [[buffer(0)]]) {
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float alpha = float(atlas.sample(linear,in.uv).r) * in.alpha;
    if (alpha <= 0) discard_fragment();

    return float4(mix(image.rgb,float3(meter.white.x),alpha),image.a);
}
