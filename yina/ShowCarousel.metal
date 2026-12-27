//
// ShowCarousel.metal
// One premultiplied, perspective-correct plane per show, back to front.
//
#include <metal_stdlib>
using namespace metal;

// Keep the layout in sync with ShowCarouselRenderer.Uniforms.
struct Card {
  float3x3 projection;
  float4 viewport;       // width, height, opacity, blur in card points
  float4 layers;         // artwork/label parallax, glass highlight position
  float4 progress;       // tip position, outward normal. Negative x means hidden.
  float4 lighting;       // projected light offset, brightness, reflection
  float4 surface;        // preview blend, episode width, subtitle top, hover or scroll
  float4 tint;           // artwork accent, native desktop material available
  float4 geometry;       // face width, height, cubic corner radius, text inset
  float4 display;        // linear headroom, HDR flags on both frames, expand highlights
  float4 light;          // intensity, drift, dispersion, phase of the traveling reflection
  float3x4 topGlass;    // local light at left, center and right, in texture order
  float3x4 middleGlass;
  float3x4 bottomGlass;
  float4 playLens;       // orbit center in card coordinates, radius, phase
  float4 developing;     // time, phase offset, image reveal, waiting for a frame
  float2 playBend;       // displacement of the soft tip inside the rigid sphere
  uint exposure;         // ShowCarouselRenderer.Exposure
};

struct Vertex {
  float4 position [[position]];
  float2 point;
};

vertex Vertex carouselVertex(uint index [[vertex_id]], constant Card &card [[buffer(0)]]) {
  // Leave room for the light, contact shadow and reflected color.
  float2 halfSize = card.geometry.xy * 0.5f;
  float2 p = float2((index & 1) ? halfSize.x + 50 : -halfSize.x - 50,
                    (index & 2) ? halfSize.y + 52 : -halfSize.y - 50);
  float3 q = card.projection * float3(p, 1);
  float2 clip = q.xy * float2(2, -2) / card.viewport.xy + float2(-1, 1) * q.z;
  return {float4(clip, 0, q.z), p + halfSize};
}

vertex Vertex groupShadowVertex(uint index [[vertex_id]], constant float4 &bounds [[buffer(0)]]) {
  float2 uv = float2(index & 1, index >> 1);
  float2 position = mix(bounds.xy, bounds.zw, uv);
  return {float4(position * float2(2,-2) + float2(-1,1), 0, 1), 2 * uv - 1};
}

// A broad penumbra under the whole orbit. The cross term rounds the corners
// while keeping a little more coverage under the two outer cards.
fragment float4 groupShadowFragment(Vertex in [[stage_in]], constant float &opacity [[buffer(0)]]) {
  float2 q = in.point * in.point;
  float r2 = q.x + q.y - 0.52f * q.x * q.y;
  float density = (1 - smoothstep(0.f, 1.f, r2)) * (1 - 0.42f * r2);
  return float4(0, 0, 0, 0.245f * opacity * density);
}

constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge,
                                filter::linear, mip_filter::linear);

static float roundedBox(float2 p, float2 extent, float radius) {
  float2 d = abs(p) - extent + radius;
  return min(max(d.x, d.y), 0.f) + length(max(d, 0.f)) - radius;
}

static float spot(float2 delta, float2 radius) {
  float2 d = delta / radius;
  return exp2(-1.443f * dot(d, d));
}

static float4 over(float4 behind, float3 color, float alpha) {
  return mix(behind, float4(color, 1), saturate(alpha));
}

// Keep the authored glass and type in their original perceptual space. Signed
// transfer functions retain wide-gamut colors outside the sRGB triangle.
static float3 toLinear(float3 color) {
  float3 v = abs(color);
  return sign(color) * select(v / 12.92f, powr((v + 0.055f) / 1.055f, float3(2.4f)), v > 0.04045f);
}

static float3 toPerceptual(float3 color) {
  float3 v = abs(color);
  return sign(color) * select(12.92f * v, 1.055f * powr(v, float3(1.f / 2.4f)) - 0.055f, v > 0.0031308f);
}

static float3 picture(float3 rgb, float hdr, float4 display) {
  float limit = max(1.f, display.x);
  bool expand = display.w > 0 && limit > 1;
  if (hdr > 0) {
    // Expose the frame in linear light, protecting deep shadows and rolling
    // brighter colors into the available range without shifting their hue.
    float peak = max(rgb.r, max(rgb.g, rgb.b));
    float gain = expand ? mix(1.f, powr(min(6.f, limit), 0.37f), smoothstep(0.f, 0.20f, peak)) : 1;
    float knee = (expand ? 0.55f : 0.68f) * limit;
    float span = limit - knee;
    float exposed = peak * gain;
    if (exposed > knee) gain = (knee + span * (1 - exp((knee - exposed) / span))) / peak;
    return toPerceptual(rgb * gain);
  }
  if (expand) {
    float3 scene = toLinear(rgb);
    float peak = max(scene.r, max(scene.g, scene.b));
    float response = 0.40f * smoothstep(0.006f, 0.19f, peak) + 0.56f * smoothstep(0.11f, 0.95f, peak);
    return toPerceptual(scene * powr(min(6.f, limit), response));
  }
  return rgb;
}

static float3 frameAt(texture2d<float> frame, texture2d<float> previous,
                      float2 uv, float lod, float blend, float4 display) {
  float3 rgb = picture(frame.sample(linearSampler, uv, level(lod)).rgb, display.y, display);
  if (blend < 1) {
    float3 old = picture(previous.sample(linearSampler, uv, level(lod)).rgb, display.z, display);
    rgb = mix(old, rgb, blend);
  }
  return rgb;
}

static float ink(texture2d<float> labels, float2 p, float lod) {
  float2 extent = float2(labels.get_width(), labels.get_height()) * 0.25f;
  return labels.sample(linearSampler, p / extent, level(lod)).r;
}

// Normalize the cubic's gradient so the bevel has constant thickness.
static float cardDistance(float2 p, float2 extent, float radius) {
  float2 q = max(abs(p) - extent + radius, 0.f);
  float r = powr(dot(q*q, q), 1.f/3.f);
  return (r - radius) * max(1.f, r*r / max(length(q*q), 0.001f));
}

static float edgeTravel(float2 p, float2 size, float radius) {
  float x = p.x - size.x * 0.5f, flat = size.x * 0.5f - radius;
  return flat + 2 * (radius - 1.5f) + x + clamp(x / flat, -1.f, 1.f) * (size.y - 1.5f - p.y);
}

// Project the fragment to the curved progress path before measuring distance.
// The source and every reflection share this coordinate around both bends.
static float gauss(float x, float radius) {
  float z = x / radius;
  return exp(-z * z);
}
static float filament(float distance, float radius, float aa) {
  float variance = max(0.0001f, radius * radius + 0.84f * aa * aa);
  return radius * rsqrt(variance) * exp(-distance * distance / variance);
}
static float2 edgeSpace(float2 p, float2 size, float r, float sd) {
  float2 local = p - 0.5f * size;
  float2 q = max(abs(local) - size * 0.5f + r, 0.f);
  float2 n = sign(local) * q * q;
  n *= rsqrt(max(dot(n,n), 0.000001f));
  float2 foot = p - (sd + 1.5f) * n;
  return float2(edgeTravel(foot, size, r), sd + 1.5f);
}

// Soften the boundaries between samples without carrying the opposite
// side's color into a dark or neutral edge.
static float4 glassRow(float3x4 row, float2 t) {
  return mix(mix(row[0], row[1], t.x), row[2], t.y);
}

static float4 glassLight(constant Card &card, float2 uv) {
  float2 a = smoothstep(0.10f, 0.50f, uv);
  float2 b = smoothstep(0.50f, 0.90f, uv);
  float2 x = float2(a.x, b.x);
  return mix(mix(glassRow(card.topGlass, x), glassRow(card.middleGlass, x), a.y),
             glassRow(card.bottomGlass, x), b.y);
}

// Each instance projects a tapered stem or a leaf. Their roots follow
// the same bending branch, with a second, faster motion at the petiole.
struct Leaf {
  float4 position [[position]];
  float2 local;
  float4 shape; // length, radius, penumbra, blade curl
  float2 strength;
  uint blade [[flat]];
};

static float2 perpendicular(float2 v) { return float2(-v.y, v.x); }

static float2 boughPoint(float2 root, float2 end, float2 sway, float u) {
  return mix(root, end, u) + sway * (u * u) + perpendicular(end - root) * (0.22f * u * (1 - u));
}

vertex Leaf leafVertex(uint index [[vertex_id]], uint instance [[instance_id]],
                       constant float4 &light [[buffer(0)]]) {
  constexpr float4 boughs[] = {
    {-0.12f,0.79f,0.33f,0.19f}, {0.13f,-0.12f,0.54f,0.19f},
    {0.83f,-0.16f,0.61f,0.26f}, {-0.16f,0.26f,0.24f,0.73f},
    {0.51f,-0.19f,0.27f,0.34f}, {-0.10f,1.12f,0.26f,0.62f},
    {-0.15f,0.96f,0.43f,0.75f}, {1.16f,-0.1f,0.86f,0.28f}
  };
  uint branch = instance / 60, node = instance / 10 % 6, part = instance % 10;
  float time = light.x, phase = light.y + 2.4f * float(branch);
  // A gust catches the tips first. Rotate the limb about its fixed root
  // so leaves travel out of the window with their stem still attached.
  bool close = branch < 4;
  float delay = (close ? 0.22f : 0.11f) + 0.09f * sin(phase);
  float gust = smoothstep(delay, delay + 0.69f, light.z);
  float2 aspect = float2(light.w,1);
  float4 limb = boughs[branch];
  float2 root = limb.xy * aspect, end = limb.zw * aspect;
  bool left = limb.x < 0;
  float2 arm = end - root;
  float turnAngle = (left ? 1.66f * sign(arm.y) : -1.18f * sign(arm.x)) * gust;
  end = root + cos(turnAngle) * arm + sin(turnAngle) * perpendicular(arm);
  float wind = 0.094f * sin(1.52f * time + phase) + 0.046f * sin(2.67f * time + 0.4f * phase);
  float2 sway = float2(wind, 0.084f * cos(1.72f * time - phase)) * (1 - 0.8f * gust);
  float u = float(node + 1) / 6;
  float2 a = boughPoint(root, end, sway, u - 1.f/6);
  float2 b = boughPoint(root, end, sway, u);
  float width = 0.003f + (1 - u) * 0.014f;
  float blur = close ? 0.029f : 0.074f;
  float curl = 0.f;
  if (part > 0) {
    float angle = phase + 13.12f * float(node);
    float r = fract(sin(17.f * angle) * 97.15f);
    float2 axis = normalize(b - a);
    float side = node % 2 ? -1.f : 1.f;
    a = mix(a,b,0.61f + 0.38f * r);
    float flex = sin(3.07f * time + angle) * 0.14f + 0.55f * gust;
    float2 dir = normalize(axis * (0.62f + flex) + perpendicular(axis) * side);
    b = a + dir * (0.15f + 0.19f * r);
    width = 0.0046f;
    if (part > 1) {
      float leaf = float(part - 2);
      float seed = angle + leaf * 2.39996f;
      float scale = fract(sin(seed * 4.023f) * 127.8f);
      float flutter = sin(5.03f * time + 5.31f * seed + 1.43f * wind) + 0.43f * sin(time * 8.32f - seed);
      float turn = (part % 2 ? 1.f : -1.f) * (0.78f + 0.48f * scale - 0.056f * leaf) + 0.27f * flutter;
      a = mix(a,b,0.09f + leaf * 0.129f);
      float2 blade = dir * cos(turn) + perpendicular(dir) * sin(turn);
      float length = (close ? 0.108f : 0.157f) * (0.64f + 0.89f * scale);
      b = a + blade * length;
      width = length * (0.208f + 0.037f * sin(seed) + 0.061f * flutter);
      curl = 0.154f * length * cos(seed + 0.83f * time);
      blur *= 1 + 0.27f * sin(seed) + 0.13f * cos(phase - time);
    }
  }
  float length = distance(b,a);
  float2 axis = (b - a) / max(length,0.0001f);
  float pad = width + 1.45f * blur + abs(curl);
  float2 local = float2(index & 1 ? length + pad : -pad, index & 2 ? pad : -pad);
  float2 uv = (a + axis * local.x + perpendicular(axis) * local.y) / aspect;
  float2 strength = close ? float2(0.86f,0) : float2(0,0.72f);
  strength *= 1 - smoothstep(0.60f,1.f,gust);
  return {float4(uv * float2(2,-2) + float2(-1,1),0,1),local,float4(length,width,blur,curl),strength,uint(part > 1)};
}

// Integrate the blade across a finite light source. Narrow tips cast
// less shadow than broad centers, even when the whole leaf is in focus.
static float bladeShadow(float3 u, float y, float4 shape) {
  float3 belly = 4 * u * (1 - u);
  float3 arch = shape.w * belly * (0.73f + 0.56f * u);
  float3 width = shape.y * belly * (1.41f - 0.83f * u);
  float3 v = y - arch;
  float3 density = smoothstep(-shape.z,shape.z,v + width) - smoothstep(-shape.z,shape.z,v - width);
  return dot(density,float3(0.25f,0.5f,0.25f));
}

fragment float4 leafShadow(Leaf in [[stage_in]]) {
  float4 s = in.shape;
  float3 u = saturate((in.local.x + float3(-0.58f,0,0.58f) * s.z) / max(0.0001f,s.x));
  float shadow;
  if (in.blade != 0) {
    shadow = bladeShadow(u,in.local.y,s);
  } else {
    float r = length(in.local - float2(u.y * s.x,0));
    shadow = smoothstep(-s.z,s.z,r + s.y) - smoothstep(-s.z,s.z,r - s.y);
  }
  return float4(shadow * in.strength,0,1);
}

// Two bands of filtered motion displace the individual materials.
// Neither channel is added to the surface of the glass.
static float2 lightField(texture2d<float> flow, float2 p) {
  constexpr sampler repeatLinear(address::repeat, filter::linear);
  float2 f = fract(p);
  float2 at = floor(p) + f * f * (3 - 2 * f) + 0.5f;
  return flow.sample(repeatLinear, at / float(flow.get_width()), level(0)).rg - 0.5f;
}

struct Exposure {
  float3 color;        // reflected light and pigment
  float opacity;       // independent transmission to the native backdrop
  float cover;         // material still in front of the picture
  float2 bend;         // refraction of the picture at this point
  float scatter;       // extent of the local penumbra
  float3 illumination; // light reaching the picture through the material
};

struct Pane {
  float2 p;
  float time;
  float progress;
  float2 current;
  float2 eddy;
  float fiber;
  float value;
  float aspect;
};

static float3 develop(float3 film, Exposure e) {
  return mix(film * e.illumination, e.color, e.cover);
}

// Two overlapping sheets of rising gas. The broad folds drive the
// smaller ones, so a flame can narrow, fork, roll and detach at its tip.
static Exposure firelight(Pane s, texture2d<float> flow) {
  float z = s.progress;
  float lift = smoothstep(0.04f,0.97f,z);
  float t = s.time + 0.49f * lift;
  float x = s.p.x, h = 1 - s.p.y;
  float2 gas = float2((x - 0.5f) * s.aspect * 2.71f,2.57f * h - 2.06f * t);
  float2 curl = lightField(flow,gas + 27.14f);
  float2 roll = lightField(flow,gas * float2(1.91f,1.33f) + 1.76f * curl + float2(0,-0.63f * t));
  float2 shear = 1.19f * curl + 0.58f * roll;
  float2 fold = lightField(flow,gas * float2(4.38f,2.59f) + 2.68f * shear);
  float2 lick = lightField(flow,gas * float2(8.63f,5.14f) + 4.53f * shear + 1.27f * fold - 0.46f * t);
  float2 detail = lightField(flow,gas * float2(15.9f,11.7f) + 7.91f * shear + 2.8f * fold + 0.71f * lick);
  float2 turbulence = shear + 0.29f * fold + 0.143f * lick + 0.061f * detail;
  float u = gas.x + (0.63f + 0.79f * h) * turbulence.x - 0.26f * h * sin(1.8f * t);
  float v = h + 0.29f * turbulence.y;
  float flame = 0.5f + 0.5f * sin(u * 5.1f + 0.79f * sin(u * 8.31f + t) + 1.33f * roll.y);
  float body = 0.36f + 0.54f * x + 0.14f * sin(9.1f * x - t) + 0.19f * turbulence.y;
  float fuel = body + 0.51f * flame + 0.16f * fold.y - 1.31f * v;
  float2 plume = lightField(flow,float2(3.4f * u,1.34f * gas.y) + 0.71f * roll + 0.58f * lick);
  float back = 0.32f + 0.63f * x - 0.66f * h + 0.54f * curl.y + 0.34f * fold.x;
  float core = smoothstep(0.017f,1.18f,fuel);
  float film = fuel + 0.33f * plume.x - 0.095f * detail.y;
  float sheet = gauss(film - 0.39f,0.125f) * (0.29f + 0.71f * flame);
  float halo = saturate(0.37f * core + 0.69f * back + 0.18f * turbulence.x);
  // Cut the fuel at the foot. The picture is exposed in the cool folds
  // first while the bright tongues and their glow convect out of frame.
  float air = h + 0.32f * turbulence.y - 0.13f * s.value + 0.39f * (core - 0.62f);
  float inlet = (1.63f * lift - 0.21f) - mix(h,air,4 * lift * (1 - lift));
  float hot = core * (1 - smoothstep(-0.18f,0.23f,inlet));
  float cover = 1 - smoothstep(-0.18f,0.3f,inlet);
  float vein = smoothstep(0.24f,0.95f,film + 0.21f * plume.y);
  float heat = saturate(0.46f * hot + 0.25f * vein + 0.25f * sheet + 0.45f * halo - 0.085f);
  float3 smoke = mix(float3(0.114f,0.037f,0.031f),float3(0.53f,0.078f,0.019f),halo);
  float3 rgb = mix(smoke,float3(0.949f,0.146f,0.014f),smoothstep(0.04f,0.52f,heat));
  rgb = mix(rgb,float3(1.14f,0.57f,0.071f),smoothstep(0.43f,0.87f,heat));
  rgb += float3(0.12f,0.462f,0.84f) * smoothstep(0.72f,1.03f,heat);
  rgb += float3(0.078f,0.17f,0.096f) * sheet;
  rgb *= 1 - 0.45f * smoothstep(0.41f,0.91f,s.p.y) * (1 - smoothstep(0.1f,0.74f,x));
  float afterglow = gauss(inlet - 0.16f,0.29f) * (0.48f + 0.59f * halo) * (1 - lift);
  float2 shimmer = float2(0.019f,0.057f) * turbulence * afterglow;
  float3 lamp = 1 + float3(1.31f,0.29f,-0.38f) * afterglow;
  return {rgb,0.94f + 0.06f * heat,cover,shimmer,0.64f * cover + 0.24f * afterglow,lamp};
}

// Across the dune the ground moves slowly. Above the ridge a much
// faster crosswind carries thin, sunlit sheets of sand out of the glass.
static Exposure windblownSand(Pane s, texture2d<float> flow) {
  float z = s.progress, t = s.time;
  float2 p = s.p;
  float gust = smoothstep(0.07f,0.97f,z);
  float wind = 0.46f * t + 3.38f * gust;
  float x = p.x - 0.09f * sin(t);
  float crest = 0.32f + 0.31f * x - 0.117f * sin(4.83f * x + 0.46f * t);
  float ridge = p.y - crest + 0.062f * s.current.x;
  float lee = p.y - 0.87f + 0.32f * x + 0.079f * cos(5.71f * x + 0.75f * t);
  float light = 0.51f + 0.48f * sin(1.29f * t + 2.84f * p.x);
  float2 along = float2(2.5f * p.x + wind,8.f * ridge + 0.53f * cos(5.f * x) + 1.2f * gust);
  float2 drift = lightField(flow,along);
  float2 rake = lightField(flow,along * float2(1.82f,4.6f) + drift * 1.28f + wind);
  float2 wisp = lightField(flow,along * float2(5.7f,10.4f) + drift * 2.41f + 1.35f * rake + 2.3f * wind);
  float airborne = 0.41f * drift.x + 0.27f * rake.y + 0.145f * wisp.x;
  float ripple = 97.f * ridge + 2.3f * s.current.y + 1.72f * sin(9.6f * x - 0.39f * t) + wind;
  float backslope = 0.66f * sin(ripple) - 0.31f * sin(2 * ripple) + 0.19f * sin(3 * ripple);
  float slope = smoothstep(-0.027f,0.024f,ridge + 0.011f * s.fiber);
  float3 earth = mix(float3(0.145f,0.132f,0.108f),float3(0.63f,0.492f,0.318f),
                     saturate(0.76f * p.x + 0.23f * light + 0.17f * s.current.x));
  earth += 0.062f * s.fiber + 0.017f * backslope;
  float3 sun = mix(float3(0.72f,0.48f,0.26f),float3(1.04f,0.842f,0.56f),light);
  float3 sand = mix(float3(0.34f,0.244f,0.166f),sun,gauss(ridge,0.187f + 0.18f * light));
  float3 dune = mix(earth,sand,slope);
  dune += float3(0.32f,0.32f,0.25f) * gauss(ridge - 0.026f,0.035f + 0.032f * light);
  dune += (0.063f * backslope * smoothstep(0.023f,0.15f,ridge) + 0.132f * s.fiber) * slope;
  float bank = smoothstep(-0.043f,0.024f,lee + 0.016f * s.fiber);
  float3 bankColor = mix(float3(0.136f,0.136f,0.118f),sun,0.21f * p.x + 0.45f * gauss(lee,0.19f));
  bankColor += s.fiber * 0.098f;
  // Wind scours the sunward face first. The exposed film catches light
  // where the lifted grains turn. The near bank keeps moving after that.
  float lift = smoothstep(0.f,0.83f,z);
  float pockets = 0.35f * s.value + 0.24f * s.current.y + 0.132f * s.eddy.x;
  float suspended = (airborne + 0.11f * s.fiber) * (1 - lift);
  float erosion = 1.61f * lift + (pockets + suspended) * (4 * lift * (1 - lift));
  float top = 1 - smoothstep(0.02f,0.41f,erosion - 0.71f * abs(ridge));
  float bed = 1 - smoothstep(0.26f,0.58f,1.44f * gust + suspended * gust - 0.91f * max(lee,0.f));
  float spill = gauss(ridge + 0.086f + 0.23f * gust + airborne * 0.23f,0.093f + 0.075f * light);
  float veil = saturate(spill * (0.57f + 0.44f * light + airborne + 0.49f * gust * wisp.y));
  veil *= 1 - smoothstep(0.49f,0.98f,z);
  float3 rgb = mix(dune,bankColor,bank * bed);
  rgb = mix(rgb,float3(1.06f,0.927f,0.714f),veil);
  float cover = max(max(top,bank * bed),veil);
  float3 transmitted = 1 + float3(0.52f,0.25f,-0.27f) * veil;
  float2 shear = float2(0.031f,0.008f) * (rake.y + drift.x) * veil;
  return {rgb,saturate(0.946f + 0.05f * max(bank,slope) + 0.12f * veil),cover,shear,
          saturate(0.68f * top + 0.48f * veil),transmitted};
}

static Exposure summerLight(Pane s, texture2d<float> canopy) {
  // The two moving shadow planes modulate sunlight independently.
  float t = s.time;
  float2 p = s.p + s.current * 0.023f;
  float2 shade = canopy.sample(linearSampler,p,level(0)).rg;
  float2 sun = float2(0.162f,0.146f) + float2(0.145f * sin(t),0.118f * cos(1.29f * t));
  float shaft = gauss(p.y - 0.79f * p.x + 0.142f * cos(t) + 0.204f * s.current.x,0.27f);
  float clearing = spot(p - float2(0.624f,0.536f) - 0.155f * s.current, float2(0.234f,0.235f));
  float yellow = 1 - smoothstep(0.061f,0.459f,length((p - sun) * float2(1.49f,1)) + 0.127f * s.current.y);
  float haze = smoothstep(0.18f,0.97f,p.x + 0.24f * s.current.x);
  float sky = saturate(0.58f * shaft + 0.67f * clearing + 0.58f * s.current.y - 0.063f * p.y);
  float far = 1 - 0.54f * shade.g;
  float near = 1 - 0.76f * shade.r;
  float3 dark = mix(float3(0.044f,0.14f,0.075f),float3(0.33f,0.365f,0.178f),
                    saturate(0.86f - p.y + 0.49f * s.current.x));
  float3 rgb = mix(dark,float3(0.59f,0.54f,0.468f),haze);
  rgb = mix(rgb,float3(1.04f,0.856f,0.022f),yellow);
  rgb = mix(rgb,float3(1.066f,0.977f,0.84f),sky * (1 - 0.73f * yellow));
  float3 leaf = mix(dark,float3(0.189f,0.287f,0.048f),0.59f * yellow);
  rgb = mix(leaf * 0.91f,rgb,far);
  rgb = mix(leaf * 0.69f,rgb,near);
  // Sunlit holes bring the film into focus at different depths. The far
  // leaves soften first. The nearer ones still shade the exposed picture
  // until the branch actually swings out of the way.
  float z = s.progress;
  float shadow = 1 - near * far;
  float sunlit = (0.43f * sky + 0.46f * yellow + 0.29f * haze + 0.39f * s.value) * near * far;
  float opening = z * (0.94f + 1.95f * sunlit + 0.34f * s.current.y - 0.39f * shadow);
  float reveal = smoothstep(0.124f,0.617f,opening);
  float cover = mix(1.f,0.82f * shadow,reveal);
  float scatter = (1 - smoothstep(0.19f,0.69f,opening)) * (1 - 0.31f * shadow);
  float backlight = (1 - smoothstep(0.15f,0.8f,z)) * (sky + yellow) * near * far;
  float3 transmitted = (1 - 0.68f * shadow) * (1 + float3(0.56f,0.51f,0.14f) * backlight);
  float opacity = saturate(0.74f - 0.49f * haze + 0.32f * shadow + 0.40f * yellow + 0.23f * sky);
  return {rgb,opacity,cover,float2(0),scatter,transmitted};
}

// Height and its two spatial derivatives. Long swells carry the short
// waves. Their crests travel more slowly than their reflected light.
static float3 swell(float2 x, float2 k, float steepness, float t) {
  float frequency = length(k);
  float phase = dot(x,k) - sqrt(1.17f * frequency) * t;
  float s = sin(phase), c = cos(phase);
  float a = steepness / frequency;
  return a * float3(s + 0.21f * s * s, k * c * (1 + 0.42f * s));
}

static Exposure sea(Pane s, texture2d<float> flow) {
  float z = s.progress;
  float tide = smoothstep(0.f,0.96f,z);
  float t = s.time + 0.64f * tide;
  // Intersect an oblique camera ray with the sea, then correct for the
  // height of the long waves before evaluating the smaller ones.
  float2 ray = float2((s.p.x - 0.51f) * s.aspect * 0.77f,-1.f);
  float down = 0.39f + 0.81f * s.p.y;
  float2 q = ray / down;
  float3 wave = swell(q,float2(2.63f,5.82f),0.18f,t)
              + swell(q,float2(-3.36f,8.31f),0.12f,t)
              + swell(q,float2(6.75f,13.74f),0.071f,t);
  float2 p = q * (1 - wave.x) + 0.093f * wave.yz;
  float2 crosswind = lightField(flow,p * float2(3.8f,5.3f) - float2(0.34f,0.91f) * t);
  p += 0.066f * crosswind;
  wave += swell(p,float2(1.32f,23.8f),0.063f,t) + swell(p,float2(-11.72f,27.61f),0.049f,t)
        + swell(p,float2(15.1f,43.23f),0.041f,t);
  float2 ripples = lightField(flow,p * float2(9.1f,21.f) + 1.72f * crosswind - float2(0,1.36f * t));
  float2 capillary = lightField(flow,p * float2(18.1f,47.f) + 0.8f * ripples - float2(0.31f,2.1f * t));
  float2 slope = wave.yz + 0.123f * crosswind + 0.103f * ripples + 0.055f * capillary;
  float3 normal = normalize(float3(-slope,1));
  float3 incident = normalize(float3(ray,-down));
  float3 sky = reflect(incident,normal);
  float grazing = 1 - saturate(-dot(incident,normal));
  float3 sun = normalize(float3(-0.24f,-1,0.42f));
  float angle = max(0.f,1 - dot(sky,sun));
  float warm = exp(-4.5f * angle);
  float near = smoothstep(0.27f,0.78f,s.p.y);
  float glitter = (exp(-39.f * angle) + 0.31f * exp(-213.f * angle)) * (1 - 0.93f * near);
  float light = saturate(0.72f * grazing + 0.57f * warm + 0.11f * s.current.y - 0.42f * near);
  float3 deep = mix(float3(0.017f,0.069f,0.195f),float3(0.027f,0.254f,0.582f),
                    saturate(0.56f + 5.2f * wave.x - 0.41f * s.p.y + 0.36f * slope.y));
  float3 surface = mix(float3(0.25f,0.491f,0.75f),float3(1.f,0.887f,0.732f),warm);
  float3 water = mix(deep,surface,smoothstep(0.18f,1.f,light));
  water += float3(0.56f,0.484f,0.391f) * glitter;
  // The surface turns transparent in the troughs. Refract the picture
  // through its actual normal until the last rolling reflection settles.
  float depth = 1 - smoothstep(0.02f,0.99f,z);
  float transmission = tide * (1.37f + (0.94f - 1.54f * light + 0.49f * s.value) * depth);
  float cover = 1 - smoothstep(0.098f,1.01f,transmission);
  cover = max(cover,saturate(0.76f * glitter + 0.52f * grazing) * depth);
  float3 rayInWater = refract(incident,normal,0.75188f);
  float3 flat = refract(incident,float3(0,0,1),0.75188f);
  float2 bend = (rayInWater.xy / rayInWater.z - flat.xy / flat.z) * float2(0.32f / s.aspect,0.32f) * depth;
  float3 color = mix(float3(1),float3(0.41f,0.76f,1.05f),depth);
  color += float3(0.77f,0.89f,1.05f) * (glitter + max(0.f,5.f * wave.x)) * depth;
  return {water,0.96f,cover,bend,saturate(0.42f * cover + 0.28f * depth),color};
}

static Exposure developingLight(float2 uv, float2 size, float2 view, float value, constant Card &card,
                                texture2d<float> flow, texture2d<float> canopy) {
  float4 reveal = card.developing;
  float seed = reveal.y;
  float2 phase = 113.f * fract(float2(14.901f,51.447f) * seed);
  float strength = fract(7.1f * seed);
  float t = seed + reveal.x * (0.92f + 0.18f * strength);
  float2 p = uv + 0.045f * view * (4.f * uv * (1 - uv));
  float2 plane = p * size / min(size.x,size.y);
  float2 drift = float2(cos(0.71f * t + phase.x),sin(0.68f * t - phase.y));
  float2 advection = card.exposure == 0 ? float2(0.36f * sin(t),0.86f * t) : 1.47f * drift;
  float2 current = lightField(flow,plane * 2.9f + phase + advection);
  float2 eddy = lightField(flow,plane * 9.6f - phase + 1.09f * current + 1.42f * advection);
  float fiber = 0;
  if (card.exposure == 1) {
    fiber = lightField(flow,plane * 147.f + phase + current + 0.44f * eddy).x;
    fiber += 0.59f * lightField(flow,plane * 253.f - phase + 1.34f * eddy).y;
  }
  Pane pane = {p,t,reveal.z,current,eddy,fiber,value,size.x / size.y};
  Exposure light;
  if (card.exposure == 0) light = firelight(pane,flow);
  else if (card.exposure == 1) light = windblownSand(pane,flow);
  else if (card.exposure == 2) light = summerLight(pane,canopy);
  else light = sea(pane,flow);
  light.color *= 0.96f + 0.07f * strength;
  light.color *= float3(1 + 0.04f * sin(seed),1,1 - 0.08f * sin(seed));
  float peak = max(light.color.r,max(light.color.g,light.color.b));
  light.color *= 1 + 0.073f * smoothstep(0.9f,1.07f,peak) * clamp(card.display.x - 1,0.f,2.f);
  light.color = max(float3(0),light.color);
  return light;
}

// Signed distance and normal of the triangular core. Sweeping an ellipsoid
// over it gives the play piece one continuous curved surface on both sides.
static float3 playProfile(float2 point) {
  float2 p = float2(point.x, abs(point.y));
  const float2 a = float2(-0.146f, 0.237f), edge = float2(0.411f, -0.237f);
  float2 base = p - float2(a.x, min(a.y, p.y));
  float2 side = p - a - edge * saturate(dot(p - a, edge) / dot(edge, edge));
  float2 nearest = dot(base, base) < dot(side, side) ? base : side;
  float sign = (p.x > a.x && dot(p - a, float2(-edge.y, edge.x)) < 0) ? -1.f : 1.f;
  float distance = length(nearest);
  float2 normal = sign * nearest / max(distance, 0.00001f);
  return float3(normal.x, point.y < 0 ? -normal.y : normal.y, sign * distance);
}

// Invert the tip's motion in object space. The root stays anchored and the
// cross section narrows as the tip stretches, preserving the volume.
static float3 playRestPoint(float3 p, float2 bend) {
  p.xy -= bend * smoothstep(-0.27f, 0.41f, p.x);
  p.yz *= 1.f + 0.72f * bend.x;
  return p;
}

static float4 playSolid(float3 point, float2 bend) {
  float3 p = playRestPoint(point, bend);
  float radial = dot(p.xy, p.xy);
  float bow = 1.f + 0.38f * radial;
  float3 core = playProfile(p.xy * bow);
  float2 slope = core.xy * bow + 0.76f * dot(core.xy,p.xy) * p.xy;
  float taper = 0.88f + 1.95f * radial;
  float2 q = float2(max(core.z, 0.f), p.z * taper);
  float3 gradient = float3(slope * q.x + 3.9f * p.z * p.xy * q.y, taper * q.y);
  // Transform the surface normal with the same deformation as the shape.
  float t = saturate((point.x + 0.27f) / 0.68f);
  gradient.yz *= 1.f + 0.72f * bend.x;
  gradient.x -= dot(gradient.xy,bend) * (6.f * t * (1 - t) / 0.68f);
  return float4(gradient, (length(q) - 0.176f) * 0.78f);
}

// Intersect only rays crossing the small region occupied by the suspended
// piece. The glass, the water and the piece each have their own normal.
static float4 playJelly(float3 water, float3 innerPoint, float2 view, float phase, float3 transmitted,
                        float2 bend, float seed, float footprint, thread float &shadow, thread float &white) {
  float3 front = normalize(float3(-0.15f + view.x * 0.36f - (1 - phase) * 0.56f,
                                 -0.11f + 0.28f * view.y, 1.f));
  float3 u = normalize(float3(front.z, 0, -front.x));
  float3 v = cross(front, u);
  // The base rests behind the equator. Moving the eye shifts it through
  // the curved glass and water.
  float3 start = innerPoint - float3(-0.029f, -0.019f, -0.12f);
  float3 origin = float3(dot(start,u), dot(start,v), dot(start,front)) / 0.79f;
  float3 ray = float3(dot(water,u), dot(water,v), dot(water,front));
  float slope = max(0.12f, -ray.z);
  float3 plane = origin + ray * (origin.z / slope);
  float contact = playProfile(playRestPoint(plane,bend).xy - float2(0.066f,0.13f) + view * 0.074f).z - 0.176f;
  shadow = 0.34f * (1 - smoothstep(-0.12f, 0.18f, contact));
  float3 p = origin + ray * max(0.f, (origin.z - 0.21f) / slope);
  float4 nearest = float4(0, 0, 1, 1);
  float3 surface = p;
  for (int j = 0; j < 12; ++j) {
    float4 hit = playSolid(p, bend);
    if (hit.w < nearest.w) {
      nearest = hit;
      surface = p;
    }
    if (hit.w < 0.001f || hit.w > 0.48f || p.z < -0.21f - footprint) break;
    p += ray * hit.w;
  }
  float coverage = 1 - smoothstep(0.001f, 0.78f * footprint, nearest.w);
  if (coverage <= 0) return 0;
  float3 normal = normalize(u * nearest.x + v * nearest.y + front * nearest.z);
  float3 key = normalize(float3(-0.52f, -0.68f, 0.56f) + float3(view * 0.19f, 0));
  float3 reflection = reflect(water, normal);
  float facing = saturate(-dot(water, normal));
  // The two suspended layers scatter neutral light at different depths.
  // Their forms move under the wet surface as it flexes.
  float3 inside = refract(ray, normalize(nearest.xyz), 1.333f / 1.43f);
  float2 near = playRestPoint(surface + inside * (0.065f * facing), bend).xy;
  float2 far = playRestPoint(surface + inside * (0.23f * facing), bend).xy + 0.4f * bend;
  far.y += 0.034f * sin(11.f * far.x + 5.f * far.y + seed);
  float cloud = spot(far - float2(0.15f,0.006f), float2(0.27f,0.156f));
  float fold = near.y + 0.56f * near.x + 0.039f * sin(13.f * near.x - seed);
  float plume = gauss(fold - 0.018f,0.066f) * gauss(near.x + 0.14f,0.19f);
  float diffuse = saturate(0.46f + 0.54f * dot(key,normal));
  float glimmer = powr(saturate(dot(reflection,key)), 4.f);
  float density = smoothstep(0.18f,0.94f,facing);
  float milk = (0.965f - 0.105f * cloud + 0.079f * plume) * (0.80f + 0.21f * diffuse);
  // Let the film carry through thin areas without drawing an outline.
  float transmission = (0.20f - 0.1f * diffuse) * (1 - density);
  float3 solid = mix(float3(milk), transmitted, transmission) + 0.15f * glimmer;
  white = 0.04f * density * (1 - 0.42f * cloud) + 0.082f * glimmer + 0.033f * plume;
  return float4(solid, coverage);
}

fragment float4 carouselFragment(Vertex in [[stage_in]], constant Card &card [[buffer(0)]],
                                 texture2d<float> frame [[texture(0)]],
                                 texture2d<float> previous [[texture(1)]],
                                 texture2d<float> labels [[texture(2)]],
                                 texture2d<float> flow [[texture(3)]],
                                 texture2d<float> canopy [[texture(4)]]) {
  float2 size = card.geometry.xy;
  float radius = card.geometry.z, inset = card.geometry.w;
  float2 p = in.point, centered = p - size * 0.5f;
  float2 uv = p / size;
  float2 dx = dfdx(p), dy = dfdy(p);
  float pixel = max(length(dx), length(dy));
  float activity = card.surface.w;
  float sd = cardDistance(centered, size * 0.5f, radius);
  float blur = card.viewport.w;
  float defocus = smoothstep(0.f, 4.f, blur);
  float aa = max(0.38f, 0.72f * fwidth(sd));
  // Preserve glyph coverage until the projected card has been composited.
  // Filtering the finished card softens the artwork, labels and glass together.
  float feather = aa;
  // The bevel's gradient varies across the picture, even over a stationary
  // line of credits. Filter a receding picture at its projected texel size
  // before the nonlinear display curve and the two blur passes.
  float retreat = smoothstep(0.f, 1.7f, blur);
  float lod = max(0.f, log2(mix(2.2f * aa, 2.95f * pixel, retreat)));
  float blend = card.surface.x;
  float3 accent = mix(float3(1.f,0.96f,0.91f),card.tint.rgb,card.developing.z);
  float4 film = glassLight(card, uv - 0.028f * card.layers.xy);
  float glass = 0.18f * film.w * smoothstep(0.f, 1.f, card.developing.z);
  float3 pigment = film.rgb;
  float3 pearl = mix(accent, float3(1), 0.72f);
  float2 parallax = card.layers.xy;
  // Pin the edges while letting the image plane move below the labels.
  float2 filmUV = uv + parallax * 0.014f * saturate(4 * uv * (1 - uv));
  float4 result = 0;
  float3 specular = 0;
  float4 display = card.display;
  float whiteMask = 0;
  float whiteGain = 0;

  // Recover the tilt of the actual plane. Its back surface is a little
  // smaller in perspective and shifts away as the card turns.
  float2 tilt = float2(card.projection[0].z, card.projection[1].z) * 600;
  float2 thickness = float2(0, 1.6f) - 15 * tilt;
  float2 q = max(abs(centered) - size * 0.5f + radius, 0.f);
  float2 outward = normalize(sign(centered) * q * q + 0.0001f);
  // The two faces of the glass pull apart at grazing angles. Use the
  // turned corners and exposed side to carry the thickness, leaving
  // most of a straight edge clear.
  float turn = abs(2.f * outward.x * outward.y);
  float exposure = saturate(dot(outward, thickness) * 0.36f);
  float bevel = 2.65f + 2.75f * turn + 1.35f * exposure;
  // An analytic lens, flat across the labels and curved over the final
  // few points. Refract the picture through the lens before compositing
  // the type. It has a fixed depth behind the moving face of the glass.
  float rim = saturate(1 + sd / bevel) * (1 - defocus);
  float slope = 0.99f * rim * rim;
  float3 normal = float3(outward * slope, sqrt(1 - slope * slope));
  float3 eye = normalize(float3(-tilt - centered / 850, 1));
  float3 ray = refract(-eye, normal, 1.f / 1.49f);
  float2 bend = (0.9f * bevel) * rim * (ray.xy / max(-ray.z, 0.35f) + 0.67f * eye.xy);
  float2 lensUV = filmUV + bend / size;

  // Project the same moving field through the foot of the glass. The
  // shadow sees a wider patch of the light, never a copy of the movie.
  Exposure print = {float3(0), 1, 0, float2(0), 0, float3(1)};
  float footprint = 1 - smoothstep(14.f, 36.f, sd);
  if (card.developing.z < 1 && footprint > 0) {
    float2 projected = lensUV - max(0.f, sd) * (outward * 1.45f + float2(0,0.32f)) / size;
    float value = 0;
    if (card.developing.z > 0) {
      float3 local = frameAt(frame, previous, projected, max(lod,3.4f), blend, display);
      value = saturate(dot(local,float3(0.2126f,0.7152f,0.0722f)));
    }
    print = developingLight(saturate(projected), size, parallax - tilt, value, card, flow, canopy);
  }
  if (sd > -feather) {
    float lift = 1 - 0.5f * defocus;
    float2 offset = float2(-0.36f * card.lighting.x, 10 + 12 * lift - 0.26f * card.lighting.y);
    float shadow = cardDistance(centered - offset, size * 0.5f - float2(15, 9), radius - 6);
    float contact = cardDistance(centered - 0.36f * offset, size * 0.5f - 4, radius - 3);
    float lit = dot(print.color, float3(0.2126f,0.7152f,0.0722f));
    float through = print.cover * footprint;
    float clear = (1 - print.opacity) * 0.29f + 0.41f * smoothstep(0.35f, 1.f, lit);
    result.a = (0.34f * gauss(max(shadow, 0.f), 16 + 11 * lift)
              + 0.102f * gauss(max(contact, 0.f), 9.5f)) * (1 - through * clear);
    result.a *= 1 - smoothstep(36.f,50.f,sd);
    // Only the passing light escapes the bevel. Let the photo take over
    // its own section of the reflection as the last shadow clears.
    float below = p.y - size.y;
    if (below > 0 && below < 42 && defocus < 1) {
      float x = (centered.x - offset.x * (0.6f + below * 0.06f)) / size.x;
      float gap = 5.8f + 14.f * x * x;
      float fade = smoothstep(0.f, gap, below) * gauss(below - gap, 11.f);
      float width = 1 - smoothstep(0.16f, 0.51f, abs(x));
      float2 source = float2(x + 0.5f, 0.96f - below * 0.004f);
      float3 color = frameAt(frame, previous, source, 5.2f + below * 0.074f, blend, display);
      float3 spill = mix(color, pigment, 0.18f) + 0.085f * pearl;
      float photo = card.developing.z > 0 ? 1 - print.cover : 0;
      float power = card.lighting.w * width * fade * (1 - defocus);
      result = over(result, spill, power * photo);
    }
    if (through > 0 && defocus < 1) {
      float fan = 0.17f + 0.83f * saturate(outward.y);
      float beam = gauss(sd - 4, 6 + 12 * fan) * smoothstep(0.f, 3.f, sd);
      result = over(result, print.color, 0.24f * through * fan * beam * lit * (1 - defocus));
    }
  }

  float light = card.lighting.z * card.light.x;
  float2 tip = card.progress.xy;
  float2 n = card.progress.zw;
  float2 tangent = float2(n.y, -n.x);
  float2 delta = p - tip;
  float2 aligned = float2(dot(delta, tangent), dot(delta, n));
  float2 cast = float2(dot(card.lighting.xy, tangent), dot(card.lighting.xy, n));
  if (tip.x >= 0 && defocus < 1 && sd > -feather && dot(delta, delta) < 4900.f) {
    // A broad film-colored reflection and a softer split of its spectrum.
    // Aim the spill relative to the local normal so it turns through corners.
    float drift = card.light.y, prism = card.light.z;
    float2 wander = tanh(cast * float2(0.063f, 0.095f));
    float2 pool = aligned - float2(8 * wander.x + 3.1f * drift, 4.8f + 3.4f * wander.y);
    float power = light * (1 - defocus);
    float3 tint = mix(accent, pearl, 0.16f);
    float y = max(0.f, aligned.y);
    float w = 5.2f + (0.50f + 0.16f * prism) * y;
    float x = aligned.x - y * (0.43f * wander.x - 0.22f + 0.24f * drift);
    float split = (0.25f + 0.22f * prism) * y;
    float3 wavelengths = float3(x - split, x, x + 1.12f * split) / w;
    float3 beams = exp(-wavelengths * wavelengths);
    float energy = power * (1 - smoothstep(14.f, 37.f, y)) * gauss(aligned.y - 2, 16 + 4 * light);
    float3 color = mix(tint, float3(1), 0.67f) * beams;
    result = over(result, color, prism * 0.72f * energy * gauss(x, 1.5f * w));
    float bloom = spot(pool, float2(17 + 7 * light, 10 + 4 * light)) *
                  (1 - smoothstep(33.f, 49.f, length(delta)));
    float glint = spot(aligned - float2(3 * wander.x + 2 * drift, 2), float2(15, 3.15f));
    result = over(result, tint, power * (0.46f - 0.20f * prism) * bloom);
    result = over(result, pearl, power * 0.59f * glint);
  }
  if (sd > -feather && sd < 6 + feather && defocus < 1) {
    float back = cardDistance(centered - thickness, size * 0.5f - 0.45f, radius);
    float2 sideUV = filmUV - (outward * (1.08f * bevel) + thickness) / size;
    float3 edge = frameAt(frame, previous, sideUV, max(0.85f, lod), blend, display);
    float polish = 1 - smoothstep(0.f, 0.48f + aa, abs(back + 0.42f));
    edge = mix(edge, print.color, print.cover);
    float3 wall = edge * 0.71f + 0.016f * accent + 0.014f;
    wall += pigment * glass * (0.16f + 0.14f * polish);
    wall += pearl * (0.012f + 0.064f * polish * (0.23f + 0.77f * turn)) *
            (0.46f + 0.54f * abs(dot(outward, normalize(float2(-0.45f, 1) + tilt))));
    result = over(result, wall, (1 - smoothstep(-feather, feather, back)) * (1 - defocus) * mix(0.36f, 0.89f, card.developing.z));
  }
  if (sd < feather) {
    // The last thin layer of pigment defocuses the film underneath it.
    // As each patch clears it resolves to the unmodified playback frame.
    float placeholder = print.cover;
    float focusLOD = mix(lod, max(lod, 5.8f), print.scatter);
    float2 focusUV = lensUV + print.bend;
    float3 rgb = frameAt(frame, previous, focusUV, focusLOD, blend, display);
    // Light arriving through a curved side separates by wavelength. The
    // movie stays registered through the flat center, including all type.
    float side = smoothstep(0.3f, 0.96f, abs(outward.x)) * (1 - defocus);
    if (rim > 0 && side > 0) {
      float2 separation = outward * (1.55f * rim * slope * side) / size;
      rgb.r = frameAt(frame, previous, focusUV + separation, focusLOD, blend, display).r;
      rgb.b = frameAt(frame, previous, focusUV - separation, focusLOD, blend, display).b;
    }
    rgb = develop(rgb, print);
    float vignette = smoothstep(0.51f, 1.f, uv.y) * (1 - placeholder);
    rgb *= 1 - vignette * (0.36f + 0.26f * (1 - uv.x));
    // The broad window reflection travels across the face separately
    // from the picture. Its lower edge picks up the color of the scene.
    float2 viewLight = card.layers.zw;
    float2 sky = uv - float2(0.23f + viewLight.x * 0.54f, 0.05f + viewLight.y * 0.55f);
    float slopeX = sky.x + 0.48f * sky.y + 0.18f * sky.y * sky.y + tilt.x * 1.15f;
    float pane = spot(float2(slopeX, sky.y), float2(0.36f, 0.43f));
    float streak = spot(float2(slopeX + 0.055f, sky.y), float2(0.12f, 0.6f));
    float bounce = spot(uv - float2(0.97f - viewLight.x * 0.27f, 0.8f - viewLight.y * 0.6f), float2(0.22f, 0.25f));
    float3 reflectionLight = float3(0.94f, 0.975f, 1) * (0.112f * pane + 0.064f * streak)
                            + mix(accent, pearl, 0.42f) * (0.048f * bounce);
    rgb += max(0.f, 1 - rgb) * reflectionLight * (0.52f + 0.66f * activity) * (1 - defocus);

    // A transmitted pool inside the bevel and a narrower reflected seam.
    // Follow the projected light so the thickest color changes with the tilt.
    float room = 1 - smoothstep(0.12f, 0.67f, dot(rgb, float3(0.2126f, 0.7152f, 0.0722f)));
    float2 lightAxis = normalize(float2(0.67f - viewLight.x, 0.5f - viewLight.y) + tilt);
    float curve = dot(outward, lightAxis);
    float facing = 0.35f + 0.65f * curve * curve;
    float prismGlass = glass * room;
    float lip = gauss(sd + 1.12f, 0.96f + 0.57f * turn);
    float paneDepth = gauss(sd + 3.f, 6.f + 4.f * facing);
    float shoulder = 0.09f + 0.71f * turn + 0.2f * exposure;
    float pool = paneDepth * (0.064f + 0.125f * facing) * shoulder + lip * (0.14f + 0.13f * side);
    rgb += max(0.f, 1 - rgb) * pigment * prismGlass *
           (pool + 0.095f * pane + 0.073f * bounce);
    specular += prismGlass * pigment * lip * 0.032f * (1 - defocus);
    // The episode floats above a locally frosted sample of this same frame.
    float2 episodePoint = p - parallax * float2(4.33f, 2.6f);
    float width = card.surface.y;
    float capsule = roundedBox(episodePoint - float2(size.x - min(16.f, inset) - width * 0.5f, 23.f), float2(width * 0.5f, 8), 8);
    if (width > 0 && capsule < 5 + feather) {
      float3 frost = frameAt(frame, previous, filmUV, max(4.4f, lod), blend, display);
      float3 glass = mix(frost, rgb, placeholder) * 0.39f + 0.025f;
      rgb = mix(rgb, glass, 0.63f * (1 - smoothstep(-feather, feather, capsule)));
      rgb += 0.03f * (1 - smoothstep(0.f, aa + 0.46f, abs(capsule))) / (1 + blur);
    }
    float2 titlePoint = p - parallax * float2(3.47f, 2.13f);
    float2 textPoint = width > 0 && p.y < 36 ? episodePoint : titlePoint;
    if (all(textPoint >= 0) && all(textPoint < size)) {
      // Sample the projected pixel footprint rather than the bevel's distance
      // gradient. Small type then keeps its weight as the card turns.
      float typeLOD = max(0.f, log2(mix(2.f, 4.f, retreat) * pixel));
      float2 a = (dx + dy) * 0.25f, b = (dx - dy) * 0.25f;
      float glyph = 0.25f * (ink(labels, textPoint - a, typeLOD) + ink(labels, textPoint + a, typeLOD)
                           + ink(labels, textPoint - b, typeLOD) + ink(labels, textPoint + b, typeLOD));
      bool episode = width > 0 && textPoint.y < 36;
      bool subtitle = card.surface.z > 0 && textPoint.y >= card.surface.z;
      float shadow = ink(labels, textPoint - float2(0, 1.25f), max(3.1f, typeLOD));
      rgb *= 1 - (episode ? 0.26f : 0.58f) * shadow;
      // Keep the light in fine counters as coverage moves between pixels.
      float inkWeight = mix(glyph, sqrt(glyph), 0.36f * retreat);
      rgb = mix(rgb, float3(1), inkWeight * (episode ? 0.80f : subtitle ? 0.75f : 1.f));
      whiteMask = glyph;
      whiteGain = glyph * (episode ? 0.14f : subtitle ? 0.18f : 1.f);
    }
    // Bright footage already defines the curved edge. A dark inner band
    // there would read as a second outline, especially over pale sky or ice.
    float bright = smoothstep(0.26f, 0.58f, dot(rgb, float3(0.2126f, 0.7152f, 0.0722f)));
    if (rim > 0) {
      // Two reflected light sources sweep around the rolled shoulder,
      // then separate into a darker inner band and a hairline catchlight.
      float3 reflection = reflect(-eye, normal);
      float2 lamp = (card.layers.zw - float2(0.65f, 0.58f)) * float2(1.65f, 1);
      float3 key = normalize(float3(lamp, 0.13f));
      float3 secondaryLamp = normalize(float3(-lamp.x - 0.24f, 0.75f, -0.42f));
      float keyReflection = powr(saturate(dot(reflection, key)), 17.f);
      float fill = powr(saturate(dot(reflection, secondaryLamp)), 23.f);
      float face = saturate(dot(eye, normal));
      float fresnel = powr(1 - face, 3.f);
      float edge = 1 - smoothstep(0.06f, aa + 0.53f, abs(sd + 0.46f));
      float2 field = normalize(lamp + 0.001f);
      float keyArc = saturate(dot(outward, field));
      float arc = powr(keyArc, 5.f) + 0.44f * powr(saturate(-dot(outward, field)), 8.f);
      // Only short portions of the rolled edge face a light. The two
      // reflections travel in opposite directions as the card crosses it.
      float x = clamp(viewLight.x, -0.13f, 1.13f);
      float sweep = spot(uv - float2(x, 0.02f), float2(0.122f, 0.103f));
      float returnLight = spot(uv - float2(1 - 0.88f * x, 0.98f), float2(0.116f, 0.16f));
      float catchlight = saturate(sweep + 0.48f * returnLight);
      float glint = (0.004f + 0.033f * turn * arc + (0.23f + 0.28f * arc + 0.25f * activity) * catchlight) * edge * (1 - defocus);
      float3 focusColor = mix(pearl, float3(1.f), 0.55f);
      focusColor = mix(focusColor, mix(pigment, float3(1), 0.45f), 0.76f * prismGlass);
      float inner = rim * (1 - rim) * 4;
      // The inside reflection of a white source fans into spectral fringes.
      // Its center and spread change around the corner and with viewing angle.
      if (side > 0) {
        float along = uv.y + outward.y * 0.12f - viewLight.y * 0.36f + tilt.y;
        float focus = 0.48f + outward.x * (0.22f - tilt.x) + parallax.x * 0.16f;
        float flare = gauss(along - focus, 0.152f) * (0.74f + 0.26f * activity);
        flare += 0.24f * gauss(along - focus + 0.48f * outward.x, 0.083f);
        float caustic = 1.54f + 0.69f * outward.y + 1.35f * (along - focus) + 2.1f * dot(tilt, outward);
        float3 bands = (-sd - caustic) + float3(1.1f, 0.04f, -1.12f) * (0.72f + 0.52f * flare);
        float3 spectrum = exp2(-bands * bands / (0.44f + 0.56f * aa));
        spectrum += 0.28f * spectrum.zxy;
        rgb += max(0.f, 1 - rgb) * spectrum * (0.43f * side * flare);
        specular += spectrum * (0.19f * side * flare);
      }
      rgb *= 1 - inner * (0.018f + 0.093f * turn + 0.052f * exposure) * (1 - bright);
      // A short inverted reflection on the inside of the exposed corner.
      float returnArc = turn * powr(saturate(dot(outward, -field)), 12.f);
      float glimmer = gauss(sd + 1.18f + 0.54f * exposure, 0.29f + 0.38f * aa);
      float3 returnColor = mix(pearl, pigment, glass);
      rgb += returnColor * (0.115f * glimmer * returnArc);
      float reflectionWeight = 0.014f + 0.085f * turn + 0.90f * catchlight;
      float reflected = saturate(glint + reflectionWeight * (0.21f * fresnel +
                (0.42f * keyReflection + 0.25f * fill) * smoothstep(0.f, 0.45f, rim)));
      rgb = mix(rgb, focusColor, reflected);
      specular += focusColor * (reflected * reflected) * (1 - defocus);
      specular *= 1 - smoothstep(-feather, feather, sd);
    }
    if (tip.x >= 0) {
      float2 ray = aligned + float2(3.4f * tanh(cast.x * 0.09f) - 2.4f * card.light.y, 2.2f);
      float shine = light * (1 - defocus) * spot(ray, float2(15, 5.6f));
      rgb += max(0.f, 1 - rgb) * accent * shine * 0.42f;
    }
    // The desktop is sampled by a masked NSGlassEffectView under this
    // plane. Preserve the title contrast and open the glass up at the lip.
    float transmission = 0.2f - 0.15f * vignette + (0.026f + 0.089f * turn) * rim * (1 - bright) + 0.095f * placeholder;
    // Defocus darkens the returning cards, never fading the desktop blur
    // and artwork together. At full depth there is no raw desktop leakage.
    float opacity = 1 - card.tint.a * transmission * (1 - smoothstep(0.5f, 1.8f, blur)) * smoothstep(0.f, 4.f, -sd);
    if (placeholder > 0 && card.tint.a > 0) {
      // Only the local reflection should make a clear lip opaque. A
      // constant alpha ramp here turns the neutral glass into a white ring.
      float catchlight = min(0.54f, 1.6f * max(specular.r, max(specular.g,specular.b)));
      float cover = mix(print.opacity, 1.f, catchlight);
      opacity = mix(opacity, cover, placeholder);
    }
    opacity = mix(opacity, 1.f, whiteMask);
    result = over(result, rgb * (1 - 0.24f * defocus), (1 - smoothstep(-feather, feather, sd)) * opacity);
  }
  if (tip.x >= 0 && defocus < 1 && abs(sd) < 15 && p.y > size.y - radius - 32) {
    float2 edge = edgeSpace(p, size, radius, sd);
    float end = edgeTravel(tip, size, radius);
    float u = (edge.x - end) / max(1.f, abs(n.x) + abs(n.y));
    float v = edge.y;
    float t = saturate(edge.x / max(end, 0.01f));
    float front = smoothstep(size.y - radius - 30.f, size.y - radius - 14.f, p.y);
    float intensity = light * (1 - defocus) * front * (1 - smoothstep(8.f, 13.f, abs(v)));
    float drift = card.light.y, prism = card.light.z, phase = card.light.w;

    // A traveling reflection approaches the tip along the played portion.
    // Fade it out before the phase wraps. Its width follows the glass.
    float reach = min(end, 84.f);
    float shimmer = gauss(u + (1 - phase) * reach, 8 + 4 * prism) *
                    smoothstep(0.f, 0.25f, phase) * (1 - smoothstep(0.76f, 1.f, phase));
    float thick = t * t;
    float tail = thick * gauss(max(u, 0.f), 3.6f);
    float focus = gauss(min(0.f, u), 19.f) * gauss(max(0.f, u), 3.6f);
    float core = filament(v, 0.10f + 0.53f * thick, aa);
    float echo = filament(v + 1.65f * (1 - focus), 0.44f, aa);
    float line = tail * ((0.88f + 0.25f * shimmer) * core + 0.23f * echo * focus);
    float flux = (1.04f * gauss(u, 5.1f) + 0.35f * focus) * filament(v, 0.84f, aa) +
                 0.54f * shimmer * tail * filament(v, 0.64f, aa);
    float soft = 0.23f * tail * gauss(v, 2.25f) + 0.51f * gauss(u, 12.f) * gauss(v, 3.15f);

    // A thin spectrum slips inside the white thread as the incident angle changes.
    float view = tanh(cast.x * 0.082f);
    float x = u - 4.5f * view - 4.2f * drift;
    float axis = v + 1.52f + (0.059f + 0.041f * view) * x - 0.0013f * x * x;
    float3 bands = axis + float3(-0.95f,0.f,1.05f) * (0.69f + 0.23f * prism + 0.019f * x);
    float3 caustic = exp(-bands * bands / (0.41f + aa * aa)) * gauss(x - 1.2f, 12) * prism;
    float split = max(caustic.r, max(caustic.g, caustic.b));
    result = over(result, mix(accent, pearl, 0.3f), intensity * soft);
    result = over(result, pearl, intensity * line);
    result = over(result, float3(1), intensity * flux);
    result = over(result, caustic / max(split, 0.0001f), 0.64f * intensity * split);
    specular += intensity * (pearl * (0.24f * line + 0.14f * soft) + flux + 0.45f * caustic);
  }
  // Trace only inside the moving sphere, and only while it is visible.
  if (card.playLens.z > 0.25f * pixel && defocus < 1) {
    float r = card.playLens.z, phase = card.playLens.w;
    float2 v = p - card.playLens.xy;
    float dist = length(v);
    if (dist < r + 17.f) {
      // Pass behind the lower edge on the return trip. The face hides the
      // shell and its contents together, without dissolving either one.
      float rise = smoothstep(0.42f, 0.63f, phase);
      float cover = (1 - defocus) * smoothstep(-aa, aa, sd + rise * (2 * r + 1));
      float2 fall = float2(2.f, 5.f) - parallax * 2.8f;
      float shadow = spot(v - fall, float2(r + 3, r + 1));
      float castShadow = cover * smoothstep(0.f, 0.18f, phase) * (1 - smoothstep(r + 4.f, r + 17.f, dist)) *
                         (0.49f * shadow + 0.23f * gauss(dist - r + 0.6f, 3.f));
      result = over(result, float3(0.006f,0.009f,0.017f), castShadow);
      // Resolve a rotated four-sample pattern only over the visible ball.
      // A small guard band keeps quad derivatives valid at its silhouette.
      if (dist < r + 2.5f * pixel) {
        constexpr float2 taps[] = {float2(-0.125f,-0.375f), float2(0.375f,-0.125f),
                                   float2(-0.375f, 0.125f), float2(0.125f, 0.375f)};
        float sphereAA = max(0.034f, pixel * 0.36f);
        float3 eye = normalize(float3(-0.52f * tilt + 0.085f * parallax, 1.f));
        float2 sweep = tanh(card.lighting.xy * float2(0.056f,0.085f));
        float2 drift = parallax * 0.18f + (card.layers.zw - float2(0.4f,0.08f)) * 0.20f;
        drift += 0.13f * sweep;
        drift += float2(-0.41f, 0.34f) * (1 - phase);
        float3 key = normalize(float3(float2(-0.64f,-0.70f) + drift, -0.30f));
        float3 across = normalize(float3(-key.y,key.x,0));
        float3 down = cross(key, across);
        float4 lensColor = 0;
        float3 lensLight = 0;
        float lensWhite = 0, lensCoverage = 0;
        for (uint tap = 0; tap < 4; ++tap) {
          float2 point = v + taps[tap].x * dx + taps[tap].y * dy;
          float border = length(point) - r;
          float coverage = 0.25f * cover * (1 - smoothstep(-sphereAA, sphereAA, border));
          float2 local = point / r;
          float3 normal = normalize(float3(local, sqrt(saturate(1 - dot(local, local)))));
          float incidence = saturate(dot(eye, normal));
          // Four refractions: air to the outer wall, through the water,
          // back into the shell, then into the gap above the picture.
          constexpr float iGlass = 1.46f, iWater = 1.333f, shell = 0.894f;
          float3 inside = refract(-eye, normal, 1.f / iGlass);
          float chord = -dot(normal, inside);
          float3 innerPoint = normal + inside * (chord - sqrt(max(0.f, chord * chord + shell * shell - 1)));
          float3 water = refract(inside, innerPoint / shell, iGlass / iWater);
          float3 farWall = innerPoint - 2.f * water * dot(innerPoint,water);
          float3 backRay = refract(water, -farWall / shell, iWater / iGlass);
          float path = dot(farWall,backRay);
          float3 exit = farWall + backRay * (sqrt(path * path + 1 - shell*shell) - path);
          float3 ray = refract(backRay, -exit, iGlass);
          // Put the picture beyond the water sphere's focal plane (~2 radii).
          // At focus the entire center of the lens sampled almost one texel.
          float filmDistance = 3.58f + 0.26f * rise;
          float2 hit = exit.xy + ray.xy * min(4.2f, (exit.z + filmDistance) / max(0.13f, -ray.z));
          float2 projected = card.playLens.xy + hit * r;
          float cardEdge = cardDistance(projected - size * 0.5f, size * 0.5f, radius);
          // A pixel covers more of the film at the grazing edge of the ball.
          // Filter both the silhouette and the refracted texture in that space.
          float span = clamp(0.38f * fwidth(cardEdge), 0.21f, 6.f);
          float onFilm = 1 - smoothstep(-span, span, cardEdge);
          float2 uvRay = projected / size + parallax * 0.012f;
          float footprint = max(length(dfdx(projected)), length(dfdy(projected)));
          if (coverage <= 0) continue;
          float rayLOD = clamp(log2(2.5f * max(0.12f, footprint)), 0.f, 4.f);
          float3 filmRay = frameAt(frame, previous, uvRay, rayLOD, blend, display);
          // The play lens sees the same moving medium as the glass.
          if (card.developing.z < 1 && onFilm > 0) {
            float value = saturate(dot(filmRay,float3(0.2126f,0.7152f,0.0722f)));
            Exposure pane = developingLight(saturate(uvRay), size, parallax - tilt, value, card, flow, canopy);
            float focus = mix(rayLOD, max(rayLOD, 5.8f), pane.scatter);
            filmRay = develop(frameAt(frame, previous, uvRay + pane.bend, focus, blend, display),pane);
          }
          float3 backdrop = float3(0.037f, 0.047f, 0.067f);
          float3 body = backdrop + filmRay * (0.81f * onFilm);
          float3 silver = float3(0.83f,0.91f,1.f);
          float3 sunlight = float3(1.f,0.94f,0.87f);
          float fresnel = 0.04f + 0.92f * powr(1 - incidence, 4.3f);
          float footprintAA = sphereAA / r;

          // Reflect a rectangular area light in the front hemisphere. Project
          // onto the reflected direction so its sides wrap around the glass.
          float3 reflection = reflect(-eye, normal);
          float facing = dot(key, reflection);
          float2 pane = float2(dot(across, reflection),dot(down, reflection)) / max(0.1f, facing);
          float boundary = roundedBox(pane, float2(0.76f,0.36f), 0.072f);
          float aaPane = 0.028f + 3.4f * footprintAA;
          float window = (1 - smoothstep(-aaPane, aaPane, boundary)) * saturate(facing * 2);
          float bars = filament(abs(pane.x) - 0.26f, 0.026f, aaPane * 0.55f)
                     + filament(pane.y + 0.08f, 0.020f, aaPane * 0.55f);
          float hot = spot(pane + float2(0.12f, 0.04f), float2(0.62f,0.43f));
          float reflectionLight = window * (0.22f + 0.77f * hot) * (1 - 0.35f * bars);

          // The underside sees a dark crescent where the back wall turns
          // away. Focus the window in a small dispersed arc below it.
          float2 q = local - drift * 0.17f;
          float horizon = q.y + 0.35f * q.x * q.x - 0.065f * q.x;
          float lower = smoothstep(0.55f,0.65f,horizon);
          float inner = gauss(horizon - 0.51f, 0.24f) * gauss(q.x - 0.28f, 0.67f);
          float3 pool = mix(silver,accent,0.22f) * (0.13f * inner + 0.045f * incidence);
          body = (body + pool) * (1 - 0.54f * lower);
          float polar = dot(normal.xy, normalize(key.xy));
          float top = powr(saturate(polar), 5.f);
          float bottom = powr(saturate(-polar), 5.f);
          float arc = length(q + float2(0.035f,0.064f)) - 0.94f;
          float width = 0.019f + footprintAA;
          float3 bands = (arc + float3(0.010f,0.f,-0.014f)) / width;
          float3 focus = exp(-bands * bands) * spot(q - float2(0.46f,0.73f), float2(0.34f,0.28f));
          // Grazing rays catch just the window and the low bounce. Let
          // the actual background show through the unlit arcs of the sphere.
          float glint = fresnel * (0.94f * top * top + 0.65f * bottom * bottom);
          // The far wall returns a compressed image of the bright card lip.
          // It bends around the play piece, which occludes it at the next layer.
          float2 returnPoint = card.playLens.xy - (hit * 0.73f + float2(0.31f,0.02f)) * r;
          float lip = cardDistance(returnPoint - size * 0.5f, size * 0.5f, radius);
          float lipAA = max(footprint * 0.37f, 0.13f);
          float3 caustic = float3(filament(lip + 0.68f,0.42f,lipAA),
                                   filament(lip + 0.56f,0.44f,lipAA),
                                   filament(lip + 0.42f,0.46f,lipAA));
          float lipLight = 0.038f + 0.25f * bottom + 0.08f * saturate(local.x);
          body += (caustic + 0.31f * gauss(lip + 0.55f, 1.5f)) * lipLight;
          body += sunlight * 0.87f * focus;
          body += 0.24f * silver * bottom * gauss(border + 2.7f,2.1f);
          body += sunlight * 0.27f * spot(q - float2(0.01f,0.819f),float2(0.35f,0.065f));
          body = mix(body, silver, saturate(glint));
          // The lower inner wall reflects a foreshortened, inverted image of
          // the gel. Its light sinks into the caustic as the ball turns.
          if (horizon > 0.5f && abs(q.x) < 0.5f) {
            float2 ghost = float2(q.x - 0.033f, 0.752f - horizon) / float2(0.62f,0.205f);
            float2 reflected = playRestPoint(float3(ghost,0), card.playBend).xy;
            float soft = 1 - smoothstep(-0.12f,0.37f,playProfile(reflected).z);
            body += sunlight * (0.18f * soft * gauss(ghost.x,0.41f));
          }
          float mask = 0, gain = 0;
          if (dist < 0.78f * r) {
            float cast = 0;
            float4 gel = playJelly(water, innerPoint, parallax - tilt, phase, body,
                                   card.playBend, card.developing.y, 0.5f * pixel / r, cast, gain);
            mask = gel.a;
            body = mix(body * (1 - cast), gel.rgb, mask);
          }
          // Carry the soft edge of the window across the front of the gel.
          // Project in reflected directions on the sphere, independent of the
          // transmitted ray that found the solid. The two slide past each other.
          float2 sky = reflection.xy - 0.82f * drift - 0.15f * sweep;
          float2 softbox = float2(sky.x - sky.y, sky.x + sky.y) * 0.7071f;
          float fold = softbox.y + 0.43f - 0.28f * softbox.x * softbox.x;
          float veil = (1 - smoothstep(-0.17f,0.016f,fold)) * gauss(softbox.x,0.76f)
                     * smoothstep(-0.08f,0.7f,reflection.z);
          float frontLight = reflectionLight + 0.24f * veil;
          body = mix(body, sunlight, saturate(frontLight));
          float opaque = max(mask, saturate(fresnel + glint + reflectionLight + focus.g));
          float transmission = smoothstep(-0.62f * r, 0.62f * r, cardEdge);
          float alpha = coverage * (1 - 0.28f * transmission * (1 - opaque));
          lensColor += float4(toLinear(body), 1) * alpha;
          lensLight += coverage * sunlight * (0.32f * glint + 0.36f * reflectionLight * hot +
                                               0.047f * veil + 0.22f * focus);
          lensWhite += coverage * gain * mask;
          lensCoverage += coverage;
        }
        if (lensColor.a > 0) {
          result = over(result, toPerceptual(lensColor.rgb / lensColor.a), lensColor.a);
          whiteGain = whiteGain * (1 - lensCoverage) + lensWhite;
          specular = specular * (1 - lensCoverage) + lensLight;
        }
      }
    }
  }
  if (card.display.x > 0 && result.a > 0) {
    // Decode straight RGB, then premultiply once in linear light for the
    // transparent Metal surface. Never feed an alpha value through a curve.
    float3 linear = toLinear(result.rgb / max(0.00001f, result.a));
    linear += specular * min(card.display.x - 1, 4.f);
    linear += whiteGain * (card.display.x - 1) * (1 - defocus) * (1 - defocus);
    result.rgb = min(linear, card.display.x) * result.a;
  }
  float margin = min(min(p.y + 50, size.y + 52 - p.y), size.x * 0.5f + 50 - abs(centered.x));
  return result * (card.viewport.z * smoothstep(0.f, 11.f, margin));
}

// Match ShowCarouselRenderer.Filter. Keep all four channels premultiplied
// through both passes. Samples outside the card see transparent pixels.
struct BlurFilter {
  float4 source;
  float2 axis;
  float center;
  uint count;
  float2 taps[8];
};

vertex Vertex blurVertex(uint index [[vertex_id]], constant BlurFilter &f [[buffer(0)]]) {
  float2 uv = float2(index & 1, index >> 1);
  return {float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), f.source.xy + uv * f.source.zw};
}

fragment float4 blurFragment(Vertex in [[stage_in]], constant BlurFilter &f [[buffer(0)]],
                             texture2d<float> layer [[texture(0)]]) {
  constexpr sampler pixels(coord::pixel, filter::linear, address::clamp_to_edge);
  float2 lo = f.source.xy + 0.5f;
  float2 hi = f.source.xy + f.source.zw - 0.5f;
  float4 sum = layer.sample(pixels, in.point) * f.center;
  for (uint i = 0; i < f.count; ++i) {
    float2 step = f.axis * f.taps[i].x;
    sum += (layer.sample(pixels, min(in.point + step, hi)) +
            layer.sample(pixels, max(in.point - step, lo))) * f.taps[i].y;
  }
  return sum;
}
