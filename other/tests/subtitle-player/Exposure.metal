#include <metal_stdlib>
using namespace metal;

// The inputs are mpv's own positioned libass parts. No copies or CPU sampling
// of the movie. All light measurements come from the covered pixels.
struct Part {
    float4 src, dst, color;
};
struct Settings {
    float2 target;
    float left, width;
    float dt, radius, boost;
    uint clear;
};
struct Field {
    atomic_uint count[32], total[32], light[32];
    float local[32];
    float4 response;
};

// A single SIMD group consumes the previous frame's samples. The fragment
// applies immediate local protection even on the first frame of a hard cut.
kernel void settle(device Field &state [[buffer(0)]],
                   constant Settings &s [[buffer(1)]],
                   uint i [[thread_index_in_simdgroup]]) {
    uint n = atomic_exchange_explicit(&state.count[i], 0, memory_order_relaxed);
    uint sum = atomic_exchange_explicit(&state.total[i], 0, memory_order_relaxed);
    uint hot = atomic_exchange_explicit(&state.light[i], 0, memory_order_relaxed);
    float samples = float(simd_sum(n));
    float mean = float(simd_sum(sum)) / (255 * max(1.f, samples));
    float glare = float(simd_sum(hot)) / max(1.f, samples);
    float value = n ? float(sum) / (255 * n) : mean;
    float a = simd_shuffle(value, max(int(i)-1, 0));
    float b = simd_shuffle(value, min(i+1, 31u));
    float current = (a + 2*value + b) * .25f;
    float prior = state.local[i];
    float4 prev = state.response;
    bool reset = s.clear || samples == 0;
    bool cut = abs(mean - prev.y) > .50f;
    float alpha = 1-exp(-s.dt / (current > prior ? .055f : .27f));
    state.local[i] = reset ? 0.f : cut ? current : mix(prior, current, alpha);
    if (i == 0) {
        // Change polarity only as a whole, after sustained near-white across
        // the cue. A moving glint can never split a word into two colors.
        float dwell = glare > .93f ? min(prev.z + s.dt, .5f) : glare < .78f ? 0.f : prev.z;
        float ink = smoothstep(.25f, .45f, dwell);
        float level = mix(prev.x, mean, 1-exp(-s.dt/.22f));
        state.response = reset ? float4(.32f,0,0,0) : float4(cut ? mean : level,mean,dwell,ink);
    }
}

struct Vertex {
    float4 position [[position]];
    float2 uv;
    float4 rect [[flat]];
    float alpha [[flat]];
    float2 texScale [[flat]];
};

vertex Vertex shape(uint v [[vertex_id]], uint i [[instance_id]],
                    constant Part *parts [[buffer(0)]],
                    constant Settings &s [[buffer(1)]]) {
    Part part = parts[i];
    float2 u = float2(v & 1, v >> 1);
    float2 size = max(part.dst.zw - part.dst.xy, 1.f);
    float2 scale = (part.src.zw - part.src.xy) / size;
    float extent = ceil(2.4f * s.radius);
    float2 d = u * (size + 2 * extent) - extent;
    float2 pos = (part.dst.xy + d) / s.target;
    Vertex o;
    o.position = float4(pos * float2(2,-2) + float2(-1,1), 0, 1);
    if (part.color.a == 0) o.position = float4(2,2,0,1);
    o.uv = part.src.xy + d * scale;
    o.texScale = scale;
    o.rect = part.src;
    o.alpha = part.color.a;
    return o;
}

// The atlas can contain adjacent lines. Sampling past a part would pick up
// the next line's pixels. Clamp the tap inside and fade the outer half texel.
inline float coverage(texture2d<half> atlas, float2 uv, float4 bounds) {
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float2 p = clamp(uv,bounds.xy+.5f,bounds.zw-.5f);
    float2 weight = saturate(1-abs(uv-p));
    return float(atlas.sample(linear,p).r)*weight.x*weight.y;
}

fragment float4 illuminate(Vertex in [[stage_in]], float4 image [[color(0)]],
                           texture2d<half> atlas [[texture(0)]],
                           device Field &state [[buffer(0)]],
                           constant Settings &s [[buffer(1)]]) {
    // BGRA10_XR here contains the PQ result after mpv's color conversion.
    // Blend coverage in the same code space as the original soft subtitles.
    bool pq = s.boost >= 0;
    float y = dot(image.rgb, pq ? float3(.2627,.678,.0593) : float3(.2126,.7152,.0722));
    float level = saturate(pq ? (y-.245f)*2.94f : (y-.10f)*1.11f);
    float position = clamp((in.position.x-s.left)*32/s.width-.5f,0.f,31.f);
    uint cell = uint(position);
    float body = coverage(atlas,in.uv,in.rect);
    uint2 p = uint2(in.position.xy);
    if ((p.x & 3u)==(p.y & 3u) && (p.y & 2u)==0 && body>.09f) {
        atomic_fetch_add_explicit(&state.count[cell],1u,memory_order_relaxed);
        atomic_fetch_add_explicit(&state.total[cell],uint(level*255+.5f),memory_order_relaxed);
        if (level>.86f) atomic_fetch_add_explicit(&state.light[cell],1u,memory_order_relaxed);
    }
    float local = mix(state.local[cell],state.local[min(31u,cell+1)],fract(position));
    float ink = state.response.w;
    float exposure = smoothstep(.17f,.93f,max(local*.95f,level));
    // The same stroke throws a little more light downwards. No separate
    // outline, solid plate or full-frame blur pass.
    float2 r = s.radius * in.texScale;
    float near = 0, far = 0;
    if (exposure > .002f || ink>0) {
        for (int i=0; i<4; i++) {
            float2 k = (i==0 ? float2(-1,0) : i==1 ? float2(1,0) :
                        i==2 ? float2(0,-1) : float2(0,1));
            near += coverage(atlas, in.uv+r*k, in.rect);
            far += coverage(atlas, in.uv+r*(float2(k.x-k.y,k.x+k.y)*1.15f-float2(0,.29f)),in.rect);
        }
    }
    float contact = 1-exp2(-1.8f*near-.88f*far);
    if (body==0 && contact==0) return image;

    float low = pq ? .274f : .21f;
    float excess = max(0.f, y-low);
    float roll = excess*excess / (excess+(pq ? .081f:.139f));
    float protection = contact * exposure * in.alpha;
    float3 under = image.rgb * (1 - protection*roll/max(y,.0001f));
    float levelCue = state.response.x;
    // Up to 18% above diffuse white, bounded by the screen's available
    // headroom. About 160 nits in the dark and 203 nits in mixed light.
    float paper = pq ? mix(.557f,.58069f,smoothstep(.04f,.50f,levelCue))
                         + s.boost*smoothstep(.48f,.86f,levelCue)
                     : mix(.955f,1.f,smoothstep(.04f,.5f,levelCue));
    float dark = pq ? .281f : .267f;
    float3 text = mix(float3(paper), float3(dark)*float3(.975f,.986f,1), ink);
    float3 base = mix(under,image.rgb,ink);
    return float4(mix(base,text,body*in.alpha), image.a);
}
