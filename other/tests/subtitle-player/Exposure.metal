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
    float2 origin, extent;
    uint parts;
};
struct Field {
    atomic_uint count[32], total[32], light[32];
    float local[32];
    float4 response;
};

// A single SIMD group consumes the previous frame's samples. The fragment
// applies immediate local protection even on the first frame of a hard cut.
inline void settle(device Field &state, constant Settings &s, uint i) {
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
        float dwell = glare > .93f ? min(prev.z + s.dt, .5f) : glare < .78f ? max(0.f, prev.z-2*s.dt) : prev.z;
    if (cut && mean<.7f) dwell = 0;
        float ink = smoothstep(.25f, .45f, dwell);
        float level = mix(prev.x, mean, 1-exp(-s.dt/.22f));
        state.response = reset ? float4(.32f,0,0,0) : float4(cut ? mean : level,mean,dwell,ink);
    }
}

// The atlas can contain adjacent lines. Sampling past a part would pick up
// the next line's pixels. Clamp the tap inside and fade the outer half texel.
inline float coverage(texture2d<half> atlas, float2 uv, float4 bounds) {
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float2 p = clamp(uv,bounds.xy+.5f,bounds.zw-.5f);
    float2 weight = saturate(1-abs(uv-p));
    return float(atlas.sample(linear,p).r)*weight.x*weight.y;
}


// One SIMD group updates the meter. The others integrate coverage into a
// small light field. This is a mask of the letters, never a copy of the video.
kernel void prepare(device Field &state [[buffer(0)]], constant Settings &s [[buffer(1)]],
                    constant Part *parts [[buffer(2)]], texture2d<half> atlas [[texture(0)]],
                    texture2d<half,access::write> wash [[texture(1)]],
                    uint2 tid [[thread_position_in_grid]]) {
    if (tid.y == 0) {
        if (tid.x < 32) settle(state,s,tid.x);
        return;
    }
    tid.y -= 1;
    float2 center = s.origin + (float2(tid) + .5f)*s.radius;
    float alpha = 0;
    for(uint i=0; i<s.parts; i++) {
        Part part = parts[i];
        float2 point = center-part.dst.xy;
        float2 size = part.dst.zw-part.dst.xy;
        if(part.color.a==0 || any(point < -s.radius) || any(point > size+s.radius)) continue;
        float2 scale = (part.src.zw-part.src.xy)/max(size,1.f);
        float2 middle = part.src.xy+point*scale;
        float coverageSum = 0;
        for(int y=-1;y<=1;y++)
            for(int x=-1;x<=1;x++)
                coverageSum += coverage(atlas,middle+float2(x,y)*s.radius*scale/3,part.src);
        alpha += (1-alpha)*part.color.a*coverageSum/9;
    }
    wash.write(half4(alpha),tid);
}

struct Vertex {
    float4 position [[position]];
    float2 uv;
    float4 rect [[flat]];
    float alpha [[flat]];
};

// The first quad lays light under the whole cue. The rest use mpv's exact
// coordinates. Keeping these in one render encoder preserves on-chip blending.
vertex Vertex shape(uint v [[vertex_id]], uint i [[instance_id]],
                    constant Part *parts [[buffer(0)]], constant Settings &s [[buffer(1)]]) {
    float2 u = float2(v & 1, v >> 1);
    float2 pos;
    Vertex o;
    if (i == 0) {
        pos = s.origin + s.extent*u;
        o.uv = u*s.extent/s.radius;
        o.rect = 0;
        o.alpha = -1;
    } else {
        Part part = parts[i-1];
        pos = mix(part.dst.xy,part.dst.zw,u);
        o.uv = mix(part.src.xy,part.src.zw,u);
        o.rect = part.src;
        o.alpha = part.color.a;
        if (o.alpha == 0) pos = -1;
    }
    o.position = float4(pos/s.target * float2(2,-2) + float2(-1,1), 0, 1);
    return o;
}

fragment float4 illuminate(Vertex in [[stage_in]], float4 image [[color(0)]],
                           texture2d<half> atlas [[texture(0)]], texture2d<half> wash [[texture(1)]],
                           device Field &state [[buffer(0)]], constant Settings &s [[buffer(1)]]) {
    bool pq = s.boost >= 0;
    float ink = state.response.w;
    if (in.alpha >= 0) {
        // Keep the coverage curve in the same code space as mpv. Paper white
        // rises only with sustained exposure and available display headroom.
        float body = coverage(atlas,in.uv,in.rect)*in.alpha;
        float levelCue = state.response.x;
        float paper = pq ? mix(.557f,.58069f,smoothstep(.04f,.50f,levelCue))
                             + s.boost*smoothstep(.48f,.86f,levelCue)
                         : mix(.955f,1.f,smoothstep(.04f,.5f,levelCue));
        float dark = pq ? .281f : .267f;
        float3 text = mix(float3(paper), float3(dark)*float3(.975f,.986f,1), ink);
        return float4(mix(image.rgb,text,body), image.a);
    }

    // Meter a sparse subset of the real pixels before applying the correction.
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_zero);
    if (any(in.uv < 2.6f) || any(in.uv > s.extent/s.radius-2.6f)) return image;
    float density = wash.sample(linear,in.uv).r;
    float y = dot(image.rgb, pq ? float3(.2627,.678,.0593) : float3(.2126,.7152,.0722));
    float level = saturate(pq ? (y-.245f)*2.94f : (y-.10f)*1.11f);
    float position = clamp((in.position.x-s.left)*32/s.width-.5f,0.f,31.f);
    uint cell = uint(position);
    uint2 p = uint2(in.position.xy);
    if ((p.x & 3u)==(p.y & 3u) && (p.y & 2u)==0 && density>.09f) {
        atomic_fetch_add_explicit(&state.count[cell],1u,memory_order_relaxed);
        atomic_fetch_add_explicit(&state.total[cell],uint(level*255+.5f),memory_order_relaxed);
        if (level>.86f) atomic_fetch_add_explicit(&state.light[cell],1u,memory_order_relaxed);
    }

    float local = mix(state.local[cell],state.local[min(31u,cell+1)],fract(position));
    float risk = smoothstep(.22f,.88f,max(local*.95f,level));
    if (risk == 0 && ink == 0) return image;
    float core = 0, fringe = 0;
    for (int i=0; i<4; ++i) {
        float2 d = (i==0 ? float2(-1,0) : i==1 ? float2(1,0) :
                    i==2 ? float2(0,-1) : float2(0,1));
        core += wash.sample(linear,in.uv+float2(d.x-d.y,d.y+d.x)*.68f).r;
        fringe += wash.sample(linear,in.uv+d*1.82f-float2(0,.22f)).r;
    }
    float falloff = 1-exp2(-1.82f*core-.55f*fringe-1.4f*density);
    // Soft shoulder retains the water's texture and hue. The datum for
    // a local change is always the current pixel, including after a cut.
    float excess = max(0.f, y-(pq ? .277f : .22f));
    float roll = excess*excess / (excess+(pq ? .064f:.13f));
    float3 under = image.rgb * (1 - falloff*risk*roll/max(y,.0001f));
    float3 reflection = max(image.rgb,float3(pq ? .52f : .8f)*falloff);
    return float4(mix(under,reflection,ink),image.a);
}
