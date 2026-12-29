#include <metal_stdlib>
using namespace metal;

// Use mpv's exact glyph coordinates and alpha, including the 0.42 blur.
// Each track gets a single neutral white level, uniform across every line.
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
    float4 white; // encoded level, filtered target, requested target, sample weight
};

inline float pqCode(float nits) {
    float p = pow(nits / 10000.f, 2610.f / 16384.f);
    return pow((3424.f + 77216.f*p) / (4096.f + 76544.f*p), 2523.f/32.f);
}

// One SIMD group per track. Sparse glints have little influence on the
// weighted distribution. A bright patch must cover enough ink to lift it.
kernel void settle(device Meter &meter [[buffer(0)]], constant Settings &s [[buffer(1)]],
                   uint i [[thread_index_in_simdgroup]]) {
    float weight = float(atomic_exchange_explicit(&meter.bins[i],0u,memory_order_relaxed));
    float signal = (i+.5f)/32;
    bool pq = s.limit > 1;
    float total = simd_sum(weight);
    float mid = simd_sum(weight*(pq ? smoothstep(.16f,.41f,signal) : smoothstep(.08f,.50f,signal)));
    float high = simd_sum(weight*smoothstep(.37f,.61f,signal));
    if (i != 0) return;

    if (s.clear || total == 0) {
        float start = pq ? 150.f : .90f;
        meter.white = float4(pq ? pqCode(start) : start,start,start,0);
        return;
    }
    float fill = smoothstep(.02f,.95f,mid/total);
    float lift = smoothstep(.055f,.79f,high/total);
    float target = pq ? mix(120.f,203.f,fill) + (s.limit-203.f)*lift : mix(.82f,1.f,fill);
    float previous = meter.white.y;
    // Brighten gently. Dim faster on a cut into darkness. A falling display
    // ceiling is always obeyed immediately, even during the easing curve.
    float tau = target > previous ? .33f : .115f;
    float value = s.paused ? target : mix(previous,target,1-exp(-s.dt/tau));
    value = min(value,s.limit);
    meter.white = float4(pq ? pqCode(value) : value,value,target,total);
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
    // picture pass, CPU readback, glow, shadow, outline or polarity change.
    uint2 pixel = uint2(in.position.xy);
    if (((pixel.x + 3*pixel.y) & 3u) == 0 && alpha > .12f) {
        float3 weights = s.limit > 1 ? float3(.2627,.678,.0593) : float3(.2126,.7152,.0722);
        uint bin = min(31u,uint(saturate(dot(image.rgb,weights))*32));
        atomic_fetch_add_explicit(&meter.bins[bin],uint(255*alpha+.5f),memory_order_relaxed);
    }
    return float4(mix(image.rgb,float3(meter.white.x),alpha),image.a);
}
