#include <metal_stdlib>
using namespace metal;

// All geometry and coverage, including Garamond's 0.42 softness, are mpv's.
// Nothing outside the original visible ink is drawn.
struct Part {
    float4 src, dst, color;
};
struct Settings {
    float2 target;
    float left, width, dt, boost;
    uint clear;
};
struct Field {
    atomic_uint weight[32], light[32];
    float local[32];
    float4 response;
};

// The GPU reads the previous frame's light through the lettering. A single SIMD
// group combines neighbouring patches so specular noise cannot speckle a serif.
kernel void settle(device Field &state [[buffer(0)]], constant Settings &s [[buffer(1)]],
                   uint i [[thread_index_in_simdgroup]]) {
    uint n = atomic_exchange_explicit(&state.weight[i], 0, memory_order_relaxed);
    uint sum = atomic_exchange_explicit(&state.light[i], 0, memory_order_relaxed);
    float samples = float(simd_sum(n));
    float mean = float(simd_sum(sum)) / (255 * max(1.f,samples));
    float value = n ? float(sum) / (255*n) : mean;
    float a = simd_shuffle(value, max(int(i)-1, 0));
    float b = simd_shuffle(value, min(i+1, 31u));
    float c = simd_shuffle(value, max(int(i)-2, 0));
    float d = simd_shuffle(value, min(i+2, 31u));
    float current = (c + 4*a + 6*value + 4*b + d) / 16;
    float prior = state.local[i];
    float4 prev = state.response;
    bool reset = s.clear || samples == 0;
    bool cut = abs(mean-prev.y) > .35f || prev.z == 0;
    float rate = mix(.104f,.029f,smoothstep(.04f,.46f,abs(current-prior)));
    state.local[i] = reset ? 0.f : cut ? current : mix(prior,current,1-exp(-s.dt/rate));
    if (i == 0) {
        float level = mix(prev.x,mean,1-exp(-s.dt/.25f));
        state.response = reset ? float4(.35f,0,0,0) : float4(cut ? mean : level,mean,1,0);
    }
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
                           device Field &state [[buffer(0)]], constant Settings &s [[buffer(1)]]) {
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float alpha = float(atlas.sample(linear,in.uv).r) * in.alpha;
    if (alpha <= 0) discard_fragment();

    bool pq = s.boost >= 0;
    float y = dot(image.rgb, pq ? float3(.2627,.678,.0593) : float3(.2126,.7152,.0722));
    float level = saturate(pq ? (y-.275f)*3.2f : (y-.16f)*1.27f);
    float position = clamp((in.position.x-s.left)*32/s.width-.5f,0.f,31.f);
    uint cell = uint(position);
    uint2 p = uint2(in.position.xy);
    if (((p.x^p.y)&1u)==0 && alpha>.18f) {
        atomic_fetch_add_explicit(&state.weight[cell],1u,memory_order_relaxed);
        atomic_fetch_add_explicit(&state.light[cell],uint(level*255+.5f),memory_order_relaxed);
    }

    float metered = mix(state.local[cell],state.local[min(31u,cell+1)],fract(position));
    // Instant response for a cut or a paused seek. In motion, let broad
    // reflections travel across the ink, not every glint in the water.
    float field = state.response.z == 0 ? level : mix(metered,level,.10f);
    float ink = smoothstep(.49f,.65f,field);
    float brightness = state.response.x;
    float paper = pq ? mix(.557f,.58069f,smoothstep(.04f,.50f,brightness))
                         + s.boost*smoothstep(.4f,.77f,brightness)
                     : mix(.955f,1.f,smoothstep(.04f,.5f,brightness));
    // A trace of cool ink against warm reflected light. Blend in the same
    // display code space as the original subtitles to preserve their weight.
    float3 dark = pq ? float3(.218f,.236f,.263f) : float3(.114f,.151f,.195f);
    float3 tint = mix(float3(paper),dark,ink);
    return float4(mix(image.rgb,tint,alpha),image.a);
}
