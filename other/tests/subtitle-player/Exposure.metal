#include <metal_stdlib>
using namespace metal;

// Use mpv's exact glyph coordinates and alpha, including the 0.42 blur.
struct Part {
    float4 src, dst, color;
};
struct Settings {
    float2 target;
    float dt, limit;
    uint clear, paused, parts;
    float2 origin, scale;
};

inline float encode(float light, bool pq) {
    if (!pq) return 1.055f * pow(light/203.f,1.f/2.4f) - .055f;
    float p = pow(light / 10000.f, 2610.f / 16384.f);
    return pow((3424.f + 77216.f*p) / (4096.f + 76544.f*p), 2523.f/32.f);
}

// One threadgroup samples the picture through the actual letterforms.
// Keep highlights local to a few letters. Never darken the picture or invert
// the words when a reflection covers the entire caption.
kernel void settle(device float4 *field [[buffer(0)]], constant Settings &s [[buffer(1)]],
                   constant Part *parts [[buffer(2)]], texture2d<half> atlas [[texture(0)]],
                   texture2d<float,access::read> frame [[texture(1)]],
                   uint i [[thread_index_in_threadgroup]]) {
    constexpr uint count = COLUMNS * ROWS;
    threadgroup atomic_uint energy[count], coverage[count];
    threadgroup float2 samples[count];
    if (i < count) {
        atomic_store_explicit(&energy[i],0u,memory_order_relaxed);
        atomic_store_explicit(&coverage[i],0u,memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    bool pq = s.limit > 1;
    float3 weights = pq ? float3(.2627,.678,.0593) : float3(.2126,.7152,.0722);
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float spacing = max(2.f, s.target.y/430.f);
    for (uint k=0; k<s.parts; ++k) {
        Part part = parts[k];
        if (part.color.a <= 0) continue;
        float2 size = part.dst.zw-part.dst.xy;
        uint2 grid = uint2(max(float2(1),ceil(size/spacing)));
        for (uint j=i; j<grid.x*grid.y; j+=256) {
            float2 uv = (float2(j%grid.x,j/grid.x)+.5f)/float2(grid);
            float2 pos = part.dst.xy+uv*size;
            if (any(pos<0.f) || any(pos>=s.target)) continue;
            float alpha = float(atlas.sample(linear,mix(part.src.xy,part.src.zw,uv)).r);
            if (alpha <= .12f) continue;
            float code = dot(frame.read(uint2(pos)).rgb,weights);
            // Give ordinary water paper white. Spend extended range on the glints.
            float light = pq ? 180 + 23*smoothstep(.15f,.48f,code)
                                    + (s.limit-203)*smoothstep(.275f,.75f,code)
                             : 180 + 23*smoothstep(.12f,.85f,code);
            uint2 cell = min(uint2((pos-s.origin)*s.scale),uint2(COLUMNS-1,ROWS-1));
            uint index = cell.y*COLUMNS+cell.x;
            uint weight = uint(63*alpha+.5f);
            atomic_fetch_add_explicit(&energy[index],uint(weight*light+.5f),memory_order_relaxed);
            atomic_fetch_add_explicit(&coverage[index],weight,memory_order_relaxed);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i < count) {
        samples[i] = float2(atomic_load_explicit(&energy[i],memory_order_relaxed),
                            atomic_load_explicit(&coverage[i],memory_order_relaxed));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i >= count) return;

    // Filter across letter gaps with less spill between lines.
    int2 cell = int2(i%COLUMNS,i/COLUMNS);
    float2 sum = 0;
    for (int dy=-1; dy<=1; ++dy) {
        for (int dx=-1; dx<=1; ++dx) {
            int2 near = cell + int2(dx,dy);
            if (any(near<0) || near.x>=COLUMNS || near.y>=ROWS) continue;
            sum += samples[near.y*COLUMNS+near.x] * (dx==0 ? 2 : 1) * (dy==0 ? 4 : 1);
        }
    }
    float target = encode(sum.y>0 ? sum.x/sum.y : 180.f,pq);
    float value = target, velocity = 0;
    // Critically damped in perceptual space. A step settles 95% in 0.5 s
    // at any frame rate. A paused seek gets the destination immediately.
    if (!s.clear && !s.paused) {
        float2 prev = field[i].xy;
        constexpr float rate = 9.5f;
        float gap = prev.x-target, slope = prev.y+rate*gap;
        float decay = exp(-rate*s.dt);
        value = target + (gap+slope*s.dt)*decay;
        velocity = (prev.y-rate*slope*s.dt)*decay;
    }
    float ceiling = encode(pq ? s.limit : 203.f,pq);
    if (value > ceiling) { value = ceiling; velocity = min(velocity,0.f); }
    field[i] = float4(value,velocity,target,samples[i].y);
}

struct Vertex {
    float4 position [[position]];
    float2 uv;
    float2 cell;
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
    o.cell = (pos-s.origin)*s.scale-.5f;
    o.alpha = part.color.a;
    return o;
}

fragment float4 illuminate(Vertex in [[stage_in]], float4 image [[color(0)]],
                           texture2d<half> atlas [[texture(0)]],
                           device const float4 *field [[buffer(0)]]) {
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    float alpha = float(atlas.sample(linear,in.uv).r) * in.alpha;
    if (alpha <= 0) discard_fragment();

    // A continuous surface across the text, including inside each stroke.
    float2 p = clamp(in.cell,float2(0),float2(COLUMNS-1,ROWS-1));
    uint2 lo = uint2(p), hi = min(lo+1,uint2(COLUMNS-1,ROWS-1));
    float2 f = fract(p);
    float top = mix(field[lo.y*COLUMNS+lo.x].x,field[lo.y*COLUMNS+hi.x].x,f.x);
    float bottom = mix(field[hi.y*COLUMNS+lo.x].x,field[hi.y*COLUMNS+hi.x].x,f.x);
    return float4(mix(image.rgb,float3(mix(top,bottom,f.y)),alpha),image.a);
}
