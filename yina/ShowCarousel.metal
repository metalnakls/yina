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
  float4 lighting;       // projected light offset, brightness, contact shadow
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
  float labelOpacity;    // lift the type off the picture as the pane turns forward
};

struct Vertex {
  float4 position [[position]];
  float2 point;
};

vertex Vertex carouselVertex(uint index [[vertex_id]], constant Card &card [[buffer(0)]]) {
  // Leave room for the progress light, play sphere and contact shadow.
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
  return float4(0, 0, 0, 0.16f * opacity * density);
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

// Run once before generating mipmaps. Match the player's light adjustment
// without baking display headroom or the user's controls into the disk cache.
kernel void cardMidtones(texture2d<float, access::read_write> image [[texture(0)]],
                         constant float2 &control [[buffer(0)]],
                         uint2 p [[thread_position_in_grid]]) {
  float4 sample = image.read(p);
  bool hdr = control.y > 0;
  float3 rgb = hdr ? sample.rgb : toLinear(sample.rgb);
  float peak = max(rgb.r, max(rgb.g, rgb.b)) * 203.f;
  float knee = hdr ? 600.f : 203.f;
  if (peak <= 0 || peak >= knee) return;
  float room = 1 - peak / knee;
  rgb *= 1 + 0.015f * control.x * peak / (peak + 0.5f) * room * room;
  image.write(float4(hdr ? rgb : toPerceptual(rgb), sample.a), p);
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

static float labelInk(texture2d<float> labels, float2 p, float lod, float2 dx, float2 dy) {
  float2 a = (dx + dy) * 0.25f, b = (dx - dy) * 0.25f;
  return 0.25f * (ink(labels, p - a, lod) + ink(labels, p + a, lod)
                + ink(labels, p - b, lod) + ink(labels, p + b, lod));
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

// A bough carries six flexible shoots. The leaf turns around its stem,
// foreshortening both its length and width as the wind catches the blade.
struct Leaf {
  float4 position [[position]];
  float2 local;
  float4 shape; // projected length, half width, penumbra, curl
  float4 light; // near shadow, far shadow, transmission, signed roll
  uint blade [[flat]];
};

static float2 perpendicular(float2 v) { return float2(-v.y, v.x); }

static float2 boughPoint(float2 root, float2 arm, float2 sway, float u, float phase) {
  float2 bow = perpendicular(arm) * (0.37f * u * (1 - u));
  return root + arm * u + bow + sway * u * u
       + 0.052f * perpendicular(sway) * u * sin(7.f * u - phase);
}

vertex Leaf leafVertex(uint index [[vertex_id]], uint instance [[instance_id]],
                       constant float4 &light [[buffer(0)]]) {
  constexpr float4 boughs[] = {
    {-0.09f,0.73f,0.29f,0.12f}, {0.26f,-0.18f,0.60f,0.17f},
    {0.97f,-0.18f,0.80f,0.14f}, {-0.18f,0.41f,0.24f,0.92f},
    {0.77f,-0.19f,0.30f,0.36f}, {-0.13f,1.21f,0.37f,0.54f},
    {-0.15f,0.96f,0.55f,0.91f}, {1.18f,-0.14f,0.58f,0.35f}
  };
  uint branch = instance / 60, node = instance / 10 % 6, part = instance % 10;
  float phase = light.y + 2.4f * float(branch);
  bool close = branch < 4;
  float drawIn = smoothstep(0.f,0.31f,light.z);
  float delay = (close ? 0.54f : 0.42f) + 0.061f * sin(phase);
  float gust = smoothstep(delay,0.99f,light.z);
  float t = light.x + light.y + drawIn * 0.41f + 0.77f * gust;
  float2 aspect = float2(light.w,1);
  float4 limb = boughs[branch];
  bool left = limb.x < 0;
  float2 root = limb.xy * aspect, arm = (limb.zw - limb.xy) * aspect;
  float2 inward = left ? float2(1,0) : float2(0,1);
  float strength = 0.44f + 0.33f * sin(t * 1.48f) + 0.23f * sin(t * 2.07f + phase);
  float wind = 0.96f * sin(2.31f * t + 0.36f * phase) + 0.49f * sin(3.74f * t - phase);
  float2 sway = float2(0.158f * wind,0.093f * cos(2.47f * t - phase));
  sway *= (close ? 1.f : 0.68f) * (0.67f + 0.74f * strength);
  // Wind presses the canopy against the pane, then the limbs spring
  // clear in different directions. Carry the roots past their own edge.
  arm += inward * (0.34f * drawIn - 0.38f * gust);
  root -= inward * ((left ? 0.6f * light.w : 0.55f) + 0.82f) * gust * gust;
  float turnAngle = (left ? 0.74f * sign(arm.y) : -0.59f * sign(arm.x)) * gust;
  arm = cos(turnAngle) * arm + sin(turnAngle) * perpendicular(arm);
  sway += perpendicular(inward) * (0.68f * sin(phase) * gust * (1 - gust));
  float u = float(node + 1) / 6;
  float2 a = boughPoint(root,arm,sway,u - 1.f/6,t);
  float2 b = boughPoint(root,arm,sway,u,t);
  float width = 0.0021f + (1 - u) * 0.011f;
  float blur = close ? 0.013f : 0.056f;
  float curl = 0, transmission = 0, roll = 0;
  if (part > 0) {
    float angle = phase + 13.12f * float(node);
    float r = fract(sin(17.f * angle) * 97.15f);
    float2 axis = normalize(b - a);
    float side = node % 2 ? -1.f : 1.f;
    a = mix(a,b,0.52f + 0.44f * r);
    float flex = 0.28f * sin(3.43f * t + angle) + 0.19f * wind;
    float2 dir = normalize(axis * (0.67f + flex) + perpendicular(axis) * side);
    b = a + dir * (0.14f + 0.22f * r);
    width = 0.0038f;
    if (part > 1) {
      float leaf = float(part - 2);
      float seed = angle + leaf * 2.39996f;
      float scale = fract(sin(seed * 4.023f) * 127.8f);
      float ripple = 0.19f * leaf + 0.45f * seed;
      float flutter = sin(5.23f * t + ripple) + 0.32f * sin(9.16f * t - seed);
      float turn = (part % 2 ? 1.f : -1.f) * (1.13f - 0.079f * leaf + 0.42f * (scale - 0.5f))
                 + 0.23f * flutter + 0.28f * wind;
      a = mix(a,b,0.075f + leaf * 0.119f + 0.057f * scale);
      float2 blade = dir * cos(turn) + perpendicular(dir) * sin(turn);
      float pitch = 0.81f * sin(seed + 0.63f * wind + 0.32f * flutter);
      float twist = 0.96f * sin(1.3f * seed + 0.61f * t) + (0.31f + 0.38f * strength) * flutter;
      float span = (close ? 0.164f : 0.19f) * (0.56f + 0.74f * scale);
      float3 tangent = float3(blade * cos(pitch),sin(pitch));
      float3 normal = float3(-blade * tangent.z,cos(pitch)) * cos(twist)
                    + float3(perpendicular(blade),0) * sin(twist);
      b = a + tangent.xy * span;
      width = span * (0.218f + 0.04f * cos(seed)) * (0.13f + 0.87f * abs(cos(twist)));
      curl = span * (0.103f * sin(seed) + 0.097f * sin(twist));
      roll = sin(twist);
      float sun = dot(normal,normalize(float3(-0.45f,-0.54f,0.73f)));
      transmission = saturate(0.28f + 0.54f * sun + 0.19f * roll);
      float distance = 0.5f + 0.5f * sin(phase + 0.4f * seed + 0.78f * wind);
      blur = close ? mix(0.012f,0.036f,distance) : mix(0.035f,0.084f,distance);
    }
  }
  float len = distance(b,a);
  float2 axis = (b - a) / max(len,0.0001f);
  float pad = 1.16f * width + 1.65f * blur + abs(curl);
  float2 local = float2(index & 1 ? len + pad : -pad, index & 2 ? pad : -pad);
  float2 uv = (a + axis * local.x + perpendicular(axis) * local.y) / aspect;
  float2 shadow = close ? float2(0.94f,0) : float2(0,0.84f);
  return {float4(uv * float2(2,-2) + float2(-1,1),0,1),local,
          float4(len,width,blur,curl),float4(shadow,transmission,roll),uint(part > 1)};
}

// Integrate the curved outline over the width of a light source. The
// projected width tends to zero at each tip even on an edge-on blade.
fragment float4 leafShadow(Leaf in [[stage_in]]) {
  float4 s = in.shape;
  float y = in.local.y;
  float blur = s.z;
  float shadow, glow = 0, edge = 0;
  if (in.blade != 0) {
    // A tip bends farther from the glass than the leaf base. Let its
    // shadow broaden there instead of terminating on a sharp point.
    blur *= 0.92f + 0.53f * smoothstep(0.43f,1.f,in.local.x / max(s.x,0.0001f));
    float3 u = saturate((in.local.x + float3(-0.73f,0,0.73f) * blur) / max(0.0001f,s.x));
    float3 belly = 4 * u * (1 - u);
    float3 arch = s.w * belly * (0.86f + 0.36f * u);
    float3 width = s.y * belly * (1.38f - 0.78f * u);
    float3 v = y - arch;
    float3 strip = smoothstep(-blur,blur,v + width) - smoothstep(-blur,blur,v - width);
    shadow = dot(strip,float3(0.25f,0.5f,0.25f));
    float rib = gauss(v.y,0.002f + 0.53f * blur);
    float face = 0.5f + 0.5f * tanh(v.y / (0.004f + blur));
    float folded = 0.68f + (face - 0.5f) * in.light.w - 0.31f * rib;
    glow = shadow * in.light.z * saturate(folded);
    edge = shadow * rib * (1 - in.light.z);
  } else {
    float u = clamp(in.local.x,0.f,s.x);
    float r = length(in.local - float2(u,0));
    shadow = smoothstep(-blur,blur,r + s.y) - smoothstep(-blur,blur,r - s.y);
  }
  return float4(shadow * in.light.xy,glow,edge);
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

// Adjacent depth slices are packed in red and green by the renderer.
// Hardware filters x and y, leaving just the depth interpolation here.
static float volumeNoise(texture2d<float> flow, float3 position) {
  constexpr sampler linear(address::repeat, filter::linear);
  float3 cell = floor(position), f = fract(position);
  f = f * f * (3 - 2 * f);
  float2 uv = cell.xy + cell.z * float2(37,17) + f.xy + 0.5f;
  float2 planes = flow.sample(linear, uv / float(flow.get_width()),level(0)).rg;
  return mix(planes.x,planes.y,f.z) - 0.5f;
}

// Integrate emission through the plume. Faster gas rises through slower
// eddies at the base. The radiance peaks in the thin folding flame fronts.
static Exposure firelight(Pane s, texture2d<float> flow) {
  float x = s.p.x, h = 1 - s.p.y;
  // A single heat pulse. Ignition and burnout travel at a fixed distance
  // from one another, with no stop when the leading flame reaches the top.
  float travel = 2.19f * mix(s.progress,smoothstep(0.f,1.f,s.progress),0.38f);
  float t = s.time + 0.37f * travel;
  float2 p = float2((x - 0.5f) * s.aspect,h);
  float2 draft = lightField(flow,float2(1.84f * p.x,1.47f*h - t*1.76f));
  float2 curl = lightField(flow,3.92f * p + 1.61f * draft - float2(0,3.8f*t));
  float2 wind = 0.33f * draft + 0.124f * curl;
  p.x += (0.28f + 1.14f * h) * wind.x + h * (0.13f * sin(t*1.76f) - 0.06f);
  p.y += wind.y * 0.54f;
  float feed = 0.58f * gauss(x - 0.79f - 0.09f * cos(1.6f*t),0.24f)
             + 0.21f * gauss(x - 0.28f - 0.14f * sin(1.9f*t),0.16f);
  float bed = 0.036f + 0.22f * x + feed;
  float height = bed + travel;
  float glow = 0, density = 0, ember = 0;
  float3 q = float3(p.x * 3.75f, p.y * 2.38f - 2.71f*t,t * 0.28f);
  for (int i = 0; i < 6; ++i) {
    float z = (float(i) + 0.5f) / 6.f - 0.5f;
    float3 ray = q + float3(z * (0.55f - p.x),0.22f * z,1.64f * z);
    float a = volumeNoise(flow,ray);
    float b = volumeNoise(flow,ray.yxz * float3(-1.71f,2.11f,1.92f) + 1.47f*a + float3(1.11f*t,15,0));
    float3 folds = ray + float3(0.95f * b,0.61f * a,a + 0.28f*b);
    float c = volumeNoise(flow,folds * float3(4.72f,3.72f,3.f) + float3(0,-1.68f*t,0));
    float d = volumeNoise(flow,folds * 8.2f + 1.9f*c + float3(0,-3.91f*t,0));
    float detail = 0.91f * a + 0.52f * b + 0.235f * c + 0.102f * d;
    float flame = height - p.y + detail - 1.12f*z*z;
    float gas = smoothstep(-0.13f,0.21f,flame);
    float lip = gauss(flame - 0.079f,0.075f);
    float core = saturate(bed - 0.77f * p.y + 0.24f * sin(1.51f*travel) + 0.76f * detail);
    float hot = 0.11f * gas + 0.69f * lip + 1.42f * core * core;
    glow += hot * (0.44f + 0.56f * gas);
    density += gas;
    ember += gauss(flame + 0.024f,0.292f);
  }
  float heat = 0.255f * glow + 0.052f * ember;
  float body = 1 - exp(-density * 0.61f);
  float halo = smoothstep(-0.36f,0.65f,height - h + 0.27f * draft.y);
  float3 smoke = mix(float3(0.152f,0.028f,0.02f),float3(0.46f,0.041f,0.006f),halo);
  float3 rgb = mix(smoke,float3(0.87f,0.094f,0.009f),body);
  rgb += float3(0.27f,0.36f,0.027f) * smoothstep(0.18f,0.81f,heat);
  rgb += float3(0.05f,0.43f,0.23f) * smoothstep(0.49f,1.24f,heat);
  rgb += float3(0.02f,0.16f,0.74f) * smoothstep(0.79f,1.59f,heat);
  rgb *= 0.74f + 0.32f * smoothstep(0.02f,0.71f,heat + 0.16f * curl.y);

  // Hot pockets consume the emulsion at different depths. Their edges
  // meet along the cooler folds and leave a last trace of heat distortion.
  float2 charred = s.p + 0.17f * wind + 0.12f * s.current + 0.051f * s.eddy;
  float right = length((charred - float2(0.79f,0.62f)) * float2(1.19f,0.81f));
  float left = length((charred - float2(0.18f,0.92f)) * float2(0.94f,0.83f)) + 0.12f;
  float top = length((charred - float2(0.51f,0.04f)) * float2(0.91f,0.84f)) + 0.35f;
  float holes = min(right,min(left,top));
  float active = smoothstep(0.58f,1.07f,travel) * (1 - smoothstep(1.78f,2.29f,travel));
  float feedEdge = holes + active * (0.077f * (0.5f - heat) + 0.10f * (0.5f - s.value) + 0.072f * curl.y);
  float front = feedEdge + 1.11f - travel;
  float boundary = gauss(front,0.047f) * active;
  float hot = gauss(front - 0.035f,0.126f) * active;
  float cover = smoothstep(-0.039f,0.032f,front);
  rgb = mix(rgb,float3(0.61f,0.052f,0.011f),hot * (0.69f - 0.24f * curl.x));
  rgb += float3(0.51f,0.52f,0.18f) * boundary;
  float opacity = saturate(0.15f * halo + 0.89f * body + 0.098f * ember);
  opacity = mix(opacity,1.f,smoothstep(0.f,0.84f,travel));
  float2 shimmer = float2(0.044f * draft.x,0.043f * curl.y + 0.018f) * hot;
  float3 lamp = 1 + float3(0.84f,0.17f,-0.15f) * hot + float3(0.59f,0.32f,0.04f) * boundary;
  return {rgb,opacity,cover,shimmer,0.5f * hot,lamp};
}

// Slip faces turn away from the sun. Wind takes loose sand off their
// ridges, then carries it much farther than the dense bed can travel.
static Exposure windblownSand(Pane s, texture2d<float> flow) {
  float2 p = s.p;
  float distance = s.progress * (1.22f - 0.22f*s.progress);
  float scour = saturate((distance - 0.38f) / 0.62f);
  float t = s.time + 0.38f * distance;
  float wind = 0.64f * t + 4.94f * distance;
  float x = p.x - 0.031f * sin(0.74f*t) - 0.34f * scour * scour;
  float y = p.y;
  float crest = 0.32f + 0.28f * x + 0.15f * sin(4.97f * x + 0.58f * t)
              + 0.034f * sin(9.81f * x - 0.33f * t);
  float ridge = y - crest + 0.023f * s.current.x;
  float lee = y - 0.74f + 0.31f * (x - 0.59f) + 0.097f * cos(6.15f * x - 0.37f * t);
  float sun = 0.54f + 0.43f * cos(1.17f * t - 3.68f * x);
  float2 along = float2(2.49f * p.x - wind, 6.41f * ridge + 0.84f * sin(4.5f*x + 0.42f*t));
  float2 drift = lightField(flow,along);
  float2 rake = lightField(flow,along * float2(1.83f,4.41f) + drift * 1.19f - float2(wind,0));
  float2 plume = lightField(flow,along * float2(4.5f,12.f) + drift * 2.1f + 1.44f * rake - float2(1.74f * wind,0));
  float stream = 0.46f * drift.x + 0.29f * rake.y + 0.18f * plume.x;
  float2 airborne = lightField(flow,float2(p.x * 61.f - 21.f * wind,171.f * ridge + 2.8f * drift.y));
  float grains = 0.66f * s.fiber + 0.47f * airborne.x;

  float lit = smoothstep(-0.015f,0.018f,ridge + 0.009f * grains);
  float bank = smoothstep(-0.019f,0.009f,lee + 0.012f * grains);
  float comb = 113.f * ridge + 5.62f * sin(7.18f * x - 0.72f * t) + 2.13f * s.current.y - 0.95f * t;
  float ribs = sin(comb) - 0.38f * sin(2 * comb + 0.12f);
  float3 shadow = float3(0.21f,0.144f,0.11f);
  float3 ochre = mix(float3(0.47f,0.286f,0.16f),float3(0.95f,0.68f,0.36f),sun);
  float3 dust = mix(float3(0.89f,0.61f,0.34f),float3(1.08f,0.933f,0.72f),sun);
  float3 dune = mix(shadow,ochre,saturate(0.19f + 0.91f * gauss(ridge,0.18f) + 0.16f * s.current.x));
  dune += float3(0.18f,0.135f,0.094f) * gauss(ridge - 0.035f,0.085f);
  dune += (0.04f * ribs * smoothstep(0.01f,0.092f,ridge) + 0.164f * s.fiber) * lit;
  float3 bed = mix(shadow * 0.65f,ochre,gauss(lee - 0.048f,0.138f) * 0.53f + 0.21f * p.x);
  bed += 0.122f * s.fiber;
  dune = mix(dune,bed,bank);
  float crestLight = gauss(ridge + 0.033f + 0.094f * stream,0.064f + 0.056f * sun);
  float saltation = saturate(crestLight * (0.57f + 0.83f * stream + 0.56f * grains));
  dune = mix(dune,dust,saltation);

  // A gust sweeps from left to right. The grains in the air race ahead,
  // while the sunward dune unravels and the low bank leaves last.
  float2 windUV = float2(2.83f * p.x - wind,7.34f * y + 0.76f * x + 0.75f * s.current.y);
  float2 gust = lightField(flow,windUV);
  float2 wisps = lightField(flow,windUV * float2(2.41f,5.2f) + 2.12f * gust - float2(wind,0));
  float load = 0.39f * gust.x + 0.21f * wisps.y + 0.067f * plume.x + 0.064f * grains;
  float edge = p.x - 0.17f * y + 0.175f * tanh(6.f * load);
  float blown = smoothstep(-0.16f,0.15f,3.70f * distance - 0.37f - edge);
  float air = smoothstep(-0.12f,0.08f,edge + 2.26f - 3.78f * distance);
  float floorDepth = smoothstep(-0.052f,0.051f,ridge + 0.049f * stream + 0.012f * grains);
  float opacity = max(blown,saturate(0.82f * max(floorDepth,bank) + saltation));
  float blanket = 0.68f + 0.29f * gust.y + 0.21f * wisps.y + 0.22f * grains;
  float3 cloud = mix(ochre * 0.73f,dust,saturate(blanket));
  float3 rgb = mix(dune,cloud,blown * (1 - 0.74f * floorDepth) * air);
  float furrow = p.x + 0.39f * y - 0.37f * ridge + 0.087f * s.current.x + 0.077f * grains;
  float track = furrow + 0.14f * bank + 0.10f * stream + 0.62f - 2.53f * scour;
  float dense = smoothstep(-0.027f,0.094f,track);
  float ejected = gauss(track + 0.098f + 0.13f * load,0.135f);
  float flecks = ejected * saturate(0.21f + 0.57f * stream + 0.78f * grains);
  rgb = mix(rgb,dust,saturate(0.59f * ejected + flecks));
  float cover = max(air,max(dense * max(floorDepth,bank),flecks));
  float haze = gauss(track,0.21f) * scour;
  float3 light = 1 + float3(0.63f,0.28f,-0.14f) * haze;
  return {rgb,opacity,cover,float2(0.04f,0.009f) * haze * wisps,haze * 0.72f,light};
}

static Exposure summerLight(Pane s, texture2d<float> canopy) {
  float2 p = s.p;
  float press = smoothstep(0.f,0.32f,s.progress);
  float open = smoothstep(0.32f,0.85f,s.progress);
  float2 parallax = float2(0.036f * cos(s.time),0.032f * sin(1.63f*s.time));
  float4 leaves = canopy.sample(linearSampler,p,level(0));
  float4 distant = canopy.sample(linearSampler,p + parallax,level(0));
  float near = leaves.r;
  float far = distant.g;
  float light = (1 - 0.94f * near) * (1 - 0.79f * far);
  float2 sun = float2(0.18f,0.124f) + float2(0.109f * cos(1.42f*s.time),0.087f * sin(1.71f*s.time));
  float yellow = 1 - smoothstep(0.035f,0.416f,length((p - sun) * float2(1.28f,1)) + 0.094f * s.current.y);
  float band = p.y - 0.87f * p.x + 0.21f * s.current.x + 0.084f * sin(s.time);
  float clearing = spot(p - float2(0.66f,0.57f) - 0.081f * s.current,float2(0.39f,0.27f));
  float beam = saturate(0.54f * gauss(band,0.19f) + 0.70f * clearing + 0.27f * s.current.y);
  float canopyDepth = saturate(1 - 0.89f * p.x + 0.24f * s.current.x - 0.29f * beam);
  float3 forest = mix(float3(0.032f,0.111f,0.074f),float3(0.23f,0.30f,0.109f),
                       saturate(0.98f - p.y + 0.20f * s.eddy.x));
  float3 sky = mix(forest,float3(0.87f,0.84f,0.77f),1 - canopyDepth);
  sky = mix(sky,float3(1.085f,0.984f,0.83f),beam);
  sky = mix(sky,float3(1.14f,0.972f,0.084f),yellow);
  float3 leaf = mix(forest,float3(0.26f,0.36f,0.049f),0.45f * yellow);
  float through = leaves.b * (0.38f + 0.62f * yellow) + 0.15f * distant.b;
  leaf += float3(0.42f,0.43f,0.047f) * through * (1 - 0.51f * far * near);
  leaf *= 1 - 0.16f * leaves.a;
  sky += float3(0.32f,0.24f,0.096f) * beam;

  // Light pierces the canopy along the diagonal gaps first. A blade
  // still blocks its own piece of the frame until the stem lifts away.
  float gaps = 0.41f * abs(band) + 0.37f * abs(p.x - 0.59f) + 0.29f * canopyDepth
             + 0.138f * s.eddy.y + 0.16f * s.current.x - 0.16f * beam - 0.09f * yellow;
  float cut = gaps + 0.36f - 1.58f * open;
  float skyCover = smoothstep(-0.052f,0.067f,cut);
  float cast = 1 - (1 - near) * (1 - 0.84f * far);
  // Composite each depth once. A partially covered leaf pixel sees
  // the new picture through it as soon as the sky has opened behind it.
  float skyAlpha = (1 - cast) * skyCover;
  float cover = cast + skyAlpha;
  float3 rgb = (leaf * cast + sky * skyAlpha) / max(cover,0.0001f);
  float halo = gauss(cut,0.079f) * light;
  float3 lamp = (1 - 0.39f * cast) * (1 + float3(0.62f,0.51f,0.11f) * halo);
  float pigment = 0.44f * canopyDepth + 0.55f * cast + 0.59f * yellow + 0.28f * beam;
  float opacity = mix(saturate(pigment),1.f,press);
  return {rgb,opacity,cover,parallax * halo,saturate(0.67f * halo + 0.21f * cast),lamp};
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

// The first standing wave transfers mass between the two walls. A
// shorter travelling crest rides over it and arrives at the lip later.
static Exposure sea(Pane s, texture2d<float> flow) {
  float x = s.p.x, y = s.p.y;
  // One travelling sheet. Measure both lips in its moving coordinates.
  // The lower lip is already in motion while still below the pane.
  float lift = mix(s.progress,smoothstep(0.f,1.f,s.progress),0.46f);
  float travel = 2.29f * lift;
  float t = s.time + 1.12f * lift;
  float angle = 2.84f * t + 0.17f * sin(1.73f * t);
  float slosh = sin(angle);
  float roll = cos(3.14159f * x);
  float pitch = 0.164f * roll * slosh;
  float run = 6.28318f * x - 1.87f * angle;
  float chop = 0.036f * sin(run) + 0.019f * sin(2.27f * run + angle + 2 * s.current.x);
  float shore = 0.61f + pitch + chop + 0.027f * s.current.y
              - (0.054f + 0.072f * abs(slosh)) * exp(-29.f * min(x,1-x));
  // The leading wave breaks against one wall before the trough fills.
  float top = shore - travel;
  float depth = y - top;
  float carry = 4 * lift * (1 - lift);
  float tail = 2.105f - travel + carry *
      (0.094f * roll * sin(angle - 0.93f) + 0.041f * cos(run - 2.53f) +
       0.052f * s.current.x + 0.024f * s.eddy.y);
  float wake = tail - y;

  // See the sky almost edge-on at the moving waterline. Out at depth
  // the same wave normals refract the warmer light from the bottom.
  float2 ray = float2((x - 0.52f) * s.aspect * 0.75f,-1.f);
  float down = 0.38f + 1.06f * max(0.f,depth - 0.71f * lift);
  float2 q = ray / down;
  q.x += 0.14f * cos(angle) + 0.18f * pitch;
  float3 wave = swell(q,float2(2.63f,5.82f),0.143f,t)
              + swell(q,float2(-3.36f,8.31f),0.096f,t)
              + swell(q,float2(6.75f,13.74f),0.051f,t);
  float2 p = q * (1 - wave.x) + 0.086f * wave.yz;
  float2 crosswind = lightField(flow,p * float2(3.8f,5.3f) - float2(0.34f,0.91f) * t);
  p += 0.066f * crosswind;
  wave += swell(p,float2(1.32f,23.8f),0.055f,t) + swell(p,float2(-11.72f,27.61f),0.043f,t)
        + swell(p,float2(15.1f,43.23f),0.029f,t);
  float2 ripples = lightField(flow,p * float2(9.1f,21.f) + 1.72f * crosswind - float2(0,1.36f * t));
  float2 capillary = lightField(flow,p * float2(18.1f,47.f) + 0.8f * ripples - float2(0.31f,2.1f * t));
  float2 slope = wave.yz + 0.114f * crosswind + 0.092f * ripples + 0.053f * capillary;
  float3 normal = normalize(float3(-slope,1));
  float3 incident = normalize(float3(ray,-down));
  float3 sky = reflect(incident,normal);
  float grazing = 1 - saturate(-dot(incident,normal));
  float3 sun = normalize(float3(0.22f,-1,0.45f));
  float angleToSun = max(0.f,1 - dot(sky,sun));
  float warm = exp(-5.8f * angleToSun);
  float deep = smoothstep(0.02f,0.64f,depth);
  float glitter = (exp(-67.f * angleToSun) + 0.31f * exp(-225.f * angleToSun)) * (1 - deep);
  float light = saturate(0.81f * grazing + 0.66f * warm + 0.09f * s.current.y - 0.43f * deep);
  float3 cobalt = mix(float3(0.012f,0.055f,0.185f),float3(0.025f,0.298f,0.68f),
                      saturate(0.74f + 4.1f * wave.x - 0.53f * depth + 0.41f * slope.y));
  float3 surface = mix(float3(0.19f,0.57f,0.93f),float3(1.04f,0.905f,0.719f),warm);
  float3 water = mix(cobalt,surface,smoothstep(0.09f,1.f,light));
  water += float3(0.57f,0.5f,0.46f) * glitter;
  float meniscus = depth + 0.013f * s.eddy.y;
  float lip = gauss(meniscus - 0.009f,0.007f) * (0.32f + 0.29f * sin(run) + 0.22f * ripples.x);
  float ripple = wake + carry * (0.036f * ripples.x + 0.039f * slope.y);
  float trailing = gauss(ripple - 0.013f,0.022f);
  water += float3(0.76f,0.94f,1.04f) * (lip + 0.19f * gauss(meniscus,0.055f)
            + trailing * (0.63f + 0.49f * s.eddy.y));
  float wet = smoothstep(-0.021f,0.018f,meniscus);
  float opacity = wet * mix(0.78f + 0.16f * light,1.f,saturate(travel / 0.86f));
  // Only the lower edge of the departing sheet opens the picture.
  float cover = smoothstep(-0.032f,0.036f,ripple);
  float hull = gauss(ripple,0.083f) * carry;
  float3 inWater = refract(incident,normal,0.75188f);
  float3 flat = refract(incident,float3(0,0,1),0.75188f);
  float2 bend = (inWater.xy / inWater.z - flat.xy / flat.z) * float2(0.59f / s.aspect,0.59f);
  bend += float2(0.009f * sin(run),0.031f);
  float3 color = 1 + hull * (float3(-0.25f,0.058f,0.26f) + trailing * float3(0.47f,0.67f,0.91f));
  return {water,opacity,cover,bend * hull,saturate(0.50f * hull + 0.47f * trailing),color};
}

// Ice grows out from a few inclusions. Each side branch inherits the
// inclination of its parent and narrows as it reaches the growth front.
static float2 dendrite(float2 p, float2 axis, float reach, float k) {
  float u = dot(p,axis), v = abs(dot(p,perpendicular(axis)));
  float taper = smoothstep(-0.04f,0.04f,u) * (1 - smoothstep(reach - 0.16f,reach,u));
  float along = u - 0.61f * v;
  float branch = along * k + 0.27f * sin(along * 19.f) + 0.18f*sin(along*43.f);
  float n = floor(branch + 0.5f);
  float size = fract(n * 0.61803f + k);
  float vein = abs(branch - n) / k;
  float barb = abs(fract((v - 0.58f * vein) * (k * 1.93f)) - 0.5f) / (k*1.93f);
  float width = 0.037f + (0.064f + 0.19f * size) * sin(3.14159f * saturate(u/reach));
  float end = (1 - smoothstep(0.02f,width,v)) * taper;
  float needles = gauss(vein,0.004f) + 0.76f * gauss(barb,0.0043f) * gauss(vein,0.02f);
  return float2(end,(0.73f * needles + 0.45f * gauss(v,0.009f)) * end);
}

static Exposure frost(Pane s, texture2d<float> flow) {
  float f = smoothstep(0.f,1.f,s.progress), t = s.time;
  float2 p = float2(s.p.x * s.aspect,s.p.y);
  float2 cut = p + 0.034f * s.current + 0.017f * s.eddy;
  float2 origin = float2(0.77f * s.aspect,1.06f);
  float2 axis = normalize(float2(-s.aspect,-0.86f));
  float length1 = 0.82f + 0.21f * sin(1.87f*t) + 1.7f * f;
  float2 fronds = dendrite(cut-origin,axis,length1,13.5f)
                + dendrite(cut-origin,normalize(float2(-0.09f,-1)),length1 * 0.82f,19.1f)
                + dendrite(cut-origin,normalize(float2(0.49f,-1)),length1 * 0.68f,18.7f)
                + dendrite(cut-float2(-0.07f,0.05f),normalize(float2(1,0.53f)),0.57f + 0.19f * cos(1.6f*t) + f,16.9f);
  float2 ice = p * float2(6.4f,7.f) + 0.27f * s.eddy;
  float2 shard = lightField(flow,ice);
  float2 glints = lightField(flow,ice * 3.76f + 1.78f * shard);
  float seam = abs(shard.x + 0.38f*glints.y);
  float sparkle = gauss(seam,0.018f) * smoothstep(-0.3f,0.32f,sin(2.6f * t + 9.f * shard.y));
  float d = length((cut-origin)*float2(1.12f / s.aspect,0.86f)) + 0.127f*shard.y - 0.081f * fronds.x;
  float cold = 1 - smoothstep(0.20f,0.69f,d - 3.34f * f - 0.079f * sin(1.23f*t));
  float2 direction = normalize(float2(0.84f,0.61f));
  float thickness = dot(p - origin,direction) + 0.26f*shard.x + 0.19f*s.current.y;
  float edge = 0.60f + 0.54f * (s.p.y - 0.62f * s.p.x) + 0.16f * fronds.x
             + 0.16f * shard.y + 0.069f * glints.x - (f - 0.42f) * 2.81f;
  float thaw = gauss(edge,0.069f);
  float facet = smoothstep(-0.04f,0.06f,shard.x);
  float3 color = mix(float3(0.052f,0.18f,0.28f),float3(0.58f,0.83f,0.94f),
                     saturate(0.51f + 0.38f*thickness + 0.26f*facet + 0.45f*shard.y));
  color += float3(0.27f,0.39f,0.43f) * (0.26f * fronds.x + 0.92f * fronds.y + 0.56f * sparkle);
  color += float3(0.56f,0.41f,0.27f) * (thaw + 0.69f * gauss(thickness + 1.2f - 0.38f*sin(t),0.28f));
  float opacity = saturate(cold + 0.65f*fronds.x + 0.81f*fronds.y + 0.23f*sparkle);
  float3 lamp = 1 + float3(0.46f,0.68f,0.94f)*thaw;
  return {color,opacity,smoothstep(-0.044f,0.036f,edge),0.081f * shard * thaw,0.57f * thaw,lamp};
}

// Look obliquely through folds of auroral light. The thin lower folds
// have a sharp green edge and cast long, violet rays away from the pole.
static Exposure aurora(Pane s, texture2d<float> flow) {
  float f = smoothstep(0.f,1.f,s.progress);
  float t = s.time + 1.24f * f;
  float x = s.p.x, y = s.p.y;
  float2 q = float2((x - 0.57f) * s.aspect, y);
  float arch = 0.61f - 0.27f * q.x + 0.097f * sin(3.6f*q.x + t);
  float3 light = 0;
  float veil = 0;
  for (int i = 0; i < 6; ++i) {
    float z = float(i) / 5.f;
    float u = q.x + z * (0.047f + 0.15f*q.x) - 0.064f * t;
    float2 wind = lightField(flow,float2(3.1f*u + 0.49f*t,z + 0.28f*t));
    float pleat = sin(9.71f*u + 4.91f * wind.x + 2.1f * z + t);
    float line = arch + 0.23f * wind.x + 0.079f * pleat - 0.18f * z;
    float depth = line - y;
    float2 rays = lightField(flow,float2(79.f * (u + 0.15f * depth),t + z));
    float strand = (0.67f + 0.66f*rays.y) * smoothstep(-0.025f,0.039f,depth) * exp(-4.25f * max(0.f,depth));
    float tail = gauss(depth - 0.021f,0.038f) * (0.56f + 0.77f*wind.y);
    float3 tint = mix(float3(0.025f,0.92f,0.68f),float3(0.54f,0.16f,0.89f),smoothstep(0.08f,0.53f,depth+0.16f*z));
    light += tint * strand * 0.46f + float3(0.36f,0.93f,0.58f) * tail * 0.34f;
    veil += 0.37f * strand + 0.31f * tail;
  }
  float sky = 1 - smoothstep(-0.17f,0.21f,y - arch - 2.38f*f);
  float wave = y - arch + 0.18f * s.current.x + 0.16f * veil;
  // Finish the fold past the lower corners even on a wide cinema crop.
  float slit = abs(wave + 0.16f) - 1.87f * (f - 0.435f) - 0.32f * smoothstep(0.71f,1.f,f);
  float ribbon = gauss(slit,0.069f);
  float3 color = mix(float3(0.022f,0.041f,0.136f),float3(0.17f,0.069f,0.34f),saturate(0.16f + 0.63f*x + 0.31f*s.current.y));
  color += 1 - exp(-1.35f * light);
  color += float3(0.32f,0.82f,0.71f) * ribbon;
  float opacity = saturate(0.78f * sky + 0.58f * veil + 0.27f * saturate(f*3));
  return {color,opacity,smoothstep(-0.047f,0.079f,slit),float2(0.012f,0.064f)*s.current*ribbon,
          0.42f * ribbon, 1 + float3(0.33f,0.83f,0.69f) * ribbon};
}

static float2 spiral(float2 p, float2 center, float angle) {
  float2 q = p - center;
  float a = angle * exp(-5.8f * dot(q,q));
  return center + cos(a)*q + sin(a)*perpendicular(q);
}

// Two opposing currents pull the boundary of a pool of ink into fine
// filaments. The paper shows first between the stretching tendrils.
static Exposure inkWash(Pane s, texture2d<float> flow) {
  float f = smoothstep(0.f,1.f,s.progress);
  float t = s.time + 1.11f * f;
  float2 p = s.p;
  p.x = (p.x - 0.5f) * s.aspect;
  float2 q = spiral(p,float2(0.26f*sin(t),0.57f),3.7f + 1.65f*cos(t));
  q = spiral(q,float2(-0.38f,0.33f + 0.107f*sin(1.4f*t)),-3.4f + 1.7f*sin(t));
  q = spiral(q,float2(0.53f,0.13f + 0.119f*cos(t)),2.67f + 0.94f*cos(t));
  float2 curl = lightField(flow,q*3.91f + float2(-0.43f*t,0.11f*t));
  float2 eddy = lightField(flow,q*10.31f + 1.67f * curl + 0.47f*t);
  float2 pigment = lightField(flow,q*27.83f + 4.26f*curl + 1.17f*eddy);
  float field = 0.66f + 0.29f * q.x - q.y + 0.39f * curl.y + 0.137f * eddy.x + 0.046f * pigment.y;
  float core = smoothstep(-0.22f,0.23f,field);
  // The inner spiral can squeeze a thread below one pixel. Spread its
  // energy across the pixel footprint instead of producing a dotted rim.
  float width = clamp(0.61f * fwidth(field),0.021f,0.16f);
  float edge = gauss(field + 0.05f,width) * (0.021f / width)
             + 0.49f * gauss(field - 0.04f,max(width,0.051f)) * min(1.f,0.051f / width);
  float wash = saturate(0.53f + curl.x + 0.37f*eddy.y + 0.14f * pigment.x);
  float3 dye = mix(float3(0.26f,0.076f,0.31f),float3(0.93f,0.21f,0.17f),wash);
  float3 blue = mix(float3(0.014f,0.023f,0.12f),float3(0.088f,0.29f,0.84f),wash);
  float3 color = mix(dye,blue,core) + float3(0.74f,0.63f,0.47f) * edge;
  float front = 0.47f + 0.43f * field + 0.24f * core + 0.12f * curl.y + 0.096f * pigment.x;
  float distance = clamp(front,0.047f,1.17f) - 2.95f * (f - 0.43f);
  float fringe = gauss(distance,0.045f);
  float opacity = smoothstep(-0.125f,0.22f,field + 3.67f*f);
  color += float3(0.74f,0.52f,0.28f) * fringe;
  return {color,opacity,smoothstep(-0.041f,0.057f,distance),0.051f*fringe*curl,
          0.67f * fringe,1 + float3(0.28f,0.23f,0.56f)*fringe};
}

// A satin hem is being pulled from the upper right. Light runs across
// the folds much faster than the cloth travels through the fingers.
static Exposure silk(Pane s) {
  float f = smoothstep(0.f,1.f,s.progress);
  float t = s.time + f;
  float2 p = s.p;
  float bow = sin(2.41f * p.y - t) + 0.48f * sin(4.9f*p.y + 1.34f*t);
  float gather = 1.32f - 0.52f*p.y + 0.094f * cos(t);
  float u = ((p.x - 0.56f) + 0.14f * bow) * gather + 0.29f*p.y + 0.38f * f;
  float a = 11.3f * u + 0.74f * sin(5.8f * u - t) - 0.63f*t;
  float b = 18.6f * u + 0.84f * sin(1.43f*p.y + t) + 0.96f*t;
  float fold = 0.76f * sin(a) + 0.34f * sin(b);
  float slope = 1.41f * cos(a) + 0.77f * cos(b) + 0.14f * s.current.y;
  float3 n = normalize(float3(-slope,0.43f*slope + 0.55f * cos(2.7f*p.y - t),1));
  float3 key = normalize(float3(0.51f,-0.52f,0.65f));
  float sheen = dot(n,key);
  float lobe = gauss(slope + 0.44f + 0.22f*sin(4.f*p.y+t),0.47f);
  float back = gauss(slope - 0.79f,0.39f) * (0.55f + 0.44f * cos(2.f*p.y - t));
  float3 shade = mix(float3(0.135f,0.021f,0.071f),float3(0.76f,0.138f,0.29f),saturate(0.39f + 0.31f*fold + 0.28f*sheen));
  float3 color = shade + float3(0.43f,0.32f,0.25f) * lobe + float3(0.18f,0.14f,0.38f) * back;
  color += float3(0.63f,0.58f,0.47f) * powr(saturate(sheen),18.f) * (0.57f + 0.39f * fold);
  float hem = p.x + 0.29f*p.y + 0.14f*bow + 0.047f*fold;
  float opacity = smoothstep(-0.04f,0.027f,0.68f + 2.98f * f - hem) * mix(0.86f,1.f,saturate(f * 4));
  float tail = 1.65f + hem - 3.38f * f;
  float shadow = gauss(tail+0.061f,0.088f);
  color += float3(0.39f,0.27f,0.23f) * gauss(tail - 0.017f,0.019f);
  return {color,opacity,smoothstep(-0.014f,0.023f,tail),float2(0),0.29f*shadow,
          float3(1 - 0.44f*shadow)};
}

// Projector light through a pair of moving gate blades. The picture
// grows out of the horizontal line of light between them.
static Exposure projector(Pane s, texture2d<float> flow) {
  float f = smoothstep(0.f,1.f,s.progress);
  float t = s.time + 0.71f*f;
  float2 p = s.p;
  float2 lens = float2(1.21f + 0.085f * cos(t),0.29f + 0.072f * sin(t*1.39f));
  float2 ray = lens - p;
  float angle = ray.y / max(0.11f,ray.x) + 0.17f + 0.12f*sin(0.84f*t);
  float2 plume = lightField(flow,float2(3.8f*angle - t*0.28f,1.03f*ray.x + t*0.39f));
  float2 threads = lightField(flow,float2(38.f*angle + 0.86f * plume.x,1.9f*ray.x - t*0.55f));
  float field = angle + 0.063f * plume.y;
  float beam = gauss(field,0.39f) * (0.89f + 0.31f*plume.x + 0.16f*threads.y);
  float hot = gauss(field - 0.16f,0.097f) + 0.61f*gauss(field + 0.26f,0.092f);
  float source = exp(-1.38f * dot(ray,ray));
  float3 color = mix(float3(0.078f,0.125f,0.129f),float3(0.42f,0.34f,0.21f),
                     saturate(0.81f * source + 0.21f * s.current.x + 0.32f * beam));
  color += float3(1.19f,0.87f,0.46f) * (0.24f + 0.79f*source) * (beam + 0.26f*hot);
  color += float3(0.28f,0.32f,0.43f) * beam * beam * source;
  float opacity = saturate(0.28f + 0.21f*source + 0.72f*beam + 2.01f*f);
  float center = 0.47f + 0.046f * sin(t) + 0.029f * (p.x - 0.5f);
  float gate = abs(p.y - center) + 0.073f*(1 - p.x) - 1.54f * (f - 0.439f);
  float edge = gauss(gate,0.064f);
  color += float3(1.f,0.71f,0.35f) * edge;
  return {color,opacity,smoothstep(-0.022f,0.034f,gate),float2(0,0.006f*edge),0.77f*edge,
          1 + float3(0.89f,0.58f,0.31f) * edge};
}

static float3 dispersion(float d, float width) {
  float3 delta = (d + float3(-width,0,width)) / width;
  return exp(-delta*delta);
}

// Three cut faces turn around one axis. A separate ray is bent by each
// one. The last facet carries a small displaced slice of the photograph.
static Exposure prism(Pane s) {
  float f = smoothstep(0.f,1.f,s.progress);
  float t = s.time + 1.15f*f;
  float2 p = (s.p - 0.5f) * float2(s.aspect,1);
  float angle = 0.42f + 0.22f*sin(1.23f*t) - 0.35f*f;
  float2 n = float2(cos(angle),sin(angle));
  float u = dot(n,p) / s.aspect + 0.061f * sin(t);
  float v = dot(perpendicular(n),p);
  float edge = u - 0.12f * sin(0.68f*t);
  float left = edge + 0.26f + 0.31f * v;
  float right = edge - 0.33f + 0.28f * v;
  float facet = smoothstep(-0.016f,0.016f,edge) - smoothstep(-0.009f,0.009f,right);
  float ray = 0.34f * v + edge + 0.11f * cos(1.62f*t) + 0.29f*facet;
  float glint = gauss(ray - 0.15f,0.127f);
  float3 color = mix(float3(0.087f,0.177f,0.325f),float3(0.36f,0.81f,0.896f),
                     saturate(0.39f + 0.61f * v + 0.37f * cos(7.f*ray)));
  color = mix(color,float3(0.54f,0.31f,0.62f),0.63f * facet);
  color += float3(0.97f,0.76f,0.56f) * glint;
  color += 0.54f*dispersion(left,0.022f) + 0.59f*dispersion(right,0.041f) + 0.74f*dispersion(edge,0.012f);
  float opacity = saturate(0.15f + 0.76f*glint + 0.48f*facet + 0.57f*gauss(left,0.23f) + 2.29f*f);
  float blade = clamp(0.61f - u + 0.16f*facet,0.084f,1.26f) - 2.77f * (f - 0.421f);
  float cut = gauss(blade,0.11f);
  color += 0.84f * dispersion(blade - 0.024f,0.024f);
  return {color,opacity,smoothstep(-0.063f,0.07f,blade),n * (0.037f + 0.042f * facet) * cut,
          0.31f*cut,1 + 0.66f * dispersion(blade + 0.043f,0.035f)};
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
  else if (card.exposure == 3) light = sea(pane,flow);
  else if (card.exposure == 4) light = frost(pane,flow);
  else if (card.exposure == 5) light = aurora(pane,flow);
  else if (card.exposure == 6) light = inkWash(pane,flow);
  else if (card.exposure == 7) light = silk(pane);
  else if (card.exposure == 8) light = projector(pane,flow);
  else light = prism(pane);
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
  float density = smoothstep(0.32f,1.f,facing);
  // The lit fold reaches title white. Let a little refracted color
  // through the core and more through the thin, curved edges.
  float milk = (1.091f - 0.124f * cloud + 0.092f * plume) * (0.754f + 0.28f * diffuse);
  float transmission = 0.094f + 0.061f * cloud + (0.208f - 0.085f * diffuse) * (1 - density);
  float3 solid = mix(float3(milk), transmitted, transmission) + 0.14f * glimmer;
  white = saturate(0.11f + 0.90f * density - 0.18f * cloud + 0.12f * glimmer + 0.13f * plume);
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

  // The loading material belongs to the pane. Leave the space below
  // the glass neutral so it cannot mirror either the shader or the film.
  Exposure print = {float3(0), 1, 0, float2(0), 0, float3(1)};
  if (card.developing.z < 1 && sd < 6 + feather) {
    float value = 0;
    if (card.developing.z > 0) {
      float3 local = frameAt(frame, previous, lensUV, max(lod,3.4f), blend, display);
      value = saturate(dot(local,float3(0.2126f,0.7152f,0.0722f)));
    }
    print = developingLight(saturate(lensUV), size, parallax - tilt, value, card, flow, canopy);
  }
  if (sd > -feather) {
    float2 offset = float2(0, 12 - 4 * defocus) - 0.21f * card.lighting.xy;
    float shadow = cardDistance(centered - offset, size * 0.5f - float2(9, 6), radius - 5);
    float contact = cardDistance(centered - 0.31f * offset, size * 0.5f - 3, radius - 2);
    float penumbra = gauss(max(shadow,0.f),21 - 4 * defocus) + 0.38f * gauss(max(contact,0.f),6.f);
    result.a = card.lighting.w * penumbra * (1 - smoothstep(33.f,49.f,sd));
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
    // Cover controls when a movie pixel appears. Only the remaining
    // material transmits the desktop. A revealed picture is opaque.
    float material = mix(1.f, print.opacity, card.tint.a);
    float opacity = mix(1.f, material, placeholder);
    float visibleFilm = (1 - placeholder) / max(opacity,0.0001f);
    rgb = mix(print.color, rgb * print.illumination, visibleFilm);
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
    // Composite the bevel before laying down the type. Its light cannot
    // wash out a letter, even in a bright reflection on bare glass.
    float catchlight = min(0.54f, 1.6f * max(specular.r, max(specular.g,specular.b)));
    opacity = mix(opacity, 1.f, catchlight);
    result = over(result, rgb * (1 - 0.24f * defocus), (1 - smoothstep(-feather, feather, sd)) * opacity);

    float typeLOD = max(0.f, log2(mix(2.f, 4.f, retreat) * pixel));
    // While a small pane grows into its final shape the mask already has
    // its final dimensions. Anchor the lines to the bottom and the number
    // to the right. Let the glass make room before showing either.
    float2 maskSize = float2(labels.get_width(), labels.get_height()) * 0.25f;
    float2 gap = max(maskSize - size, 0.f);
    float typeAlpha = card.labelOpacity * (1 - smoothstep(0.f, 0.13f * min(size.x,size.y), max(gap.x,gap.y)));
    float2 textPoint = p + float2(0,gap.y) - parallax * float2(3.47f, 2.13f);
    if (typeAlpha > 0 && (card.surface.y == 0 || textPoint.y >= 36) && all(textPoint >= 0) && all(textPoint < maskSize)) {
      float glyph = labelInk(labels, textPoint, typeLOD, dx, dy) * typeAlpha;
      bool subtitle = card.surface.z > 0 && textPoint.y >= card.surface.z;
      // A small contact shadow and a softer cast follow the glyph mask.
      // Let them carry more contrast on a light or transparent background.
      float contact = ink(labels,textPoint - float2(0,0.73f),max(2.34f,typeLOD));
      float cast = ink(labels,textPoint - float2(0,1.48f),max(3.93f,typeLOD));
      float need = max(1 - opacity,bright);
      float shade = saturate((0.52f * contact + 0.68f * cast) * (0.6f + 0.75f * need)) * typeAlpha;
      float inkWeight = mix(glyph, sqrt(glyph), 0.29f * retreat);
      result = over(result, float3(0.014f,0.011f,0.017f), shade * (1 - defocus));
      result = over(result, float3((subtitle ? 0.959f : 1.f) * (1 - 0.24f * defocus)), inkWeight);
      specular *= (1 - inkWeight) * (1 - shade);
      whiteGain = glyph * (subtitle ? 0.39f : 1.f);
    }

    // The episode sits on the front of the pane. Composite the backing
    // and ink separately so neither inherits the moving material's alpha.
    float width = card.surface.y;
    if (typeAlpha > 0 && width > 0 && p.y < 38) {
      float2 point = p - parallax * float2(4.33f, 2.6f);
      float2 center = float2(size.x - min(16.f, inset) - width * 0.5f, 23.f);
      float capsule = roundedBox(point - center, float2(width * 0.5f, 9), 9);
      if (capsule < feather) {
        float backing = (1 - smoothstep(-feather, feather, capsule)) * (0.79f - 0.29f * opacity + 0.17f * bright * opacity);
        float3 frost = frameAt(frame, previous, filmUV, max(4.4f, lod), blend, display);
        float3 tint = min(mix(frost, rgb, placeholder), 1.f) * 0.19f + 0.021f;
        float glyph = labelInk(labels, point + float2(gap.x,0), typeLOD, dx, dy) * typeAlpha;
        result = over(result, tint, backing * typeAlpha);
        result = over(result, float3(1.f - 0.24f * defocus), glyph);
        whiteGain = 0.8f * glyph;
        specular *= 1 - backing * typeAlpha;
      }
    }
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
        // Fade the direct view across the real bevel. Otherwise the card
        // underneath draws a second, straight edge through the curved image.
        float clearPath = 0.28f * smoothstep(0.08f * r, 0.52f * r, abs(sd));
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
          // The film is behind the focal plane. Soften its cut edge in
          // card points, widening the penumbra where the glass bends more.
          // The front surface and the jelly keep their own pixel coverage.
          float spread = r * (0.24f + 0.56f * (1 - incidence * incidence));
          float span = max(spread, min(0.38f * fwidth(cardEdge), 6.f));
          float onFilm = 1 - smoothstep(-span, span, cardEdge);
          float2 uvRay = projected / size + parallax * 0.012f;
          float footprint = max(length(dfdx(projected)), length(dfdy(projected)));
          if (coverage <= 0) continue;
          float rayLOD = clamp(log2(2.5f * max(0.12f, footprint)), 0.f, 4.f);
          rayLOD = mix(rayLOD, 5.f, smoothstep(-span, 0.35f * span, cardEdge));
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
          // The same defocus merges the reflected rim's fine color bands
          // into one soft return. Keep its energy as it spreads out.
          float lipAA = max(footprint * 0.37f, 0.34f * spread);
          float lipLight = 0.038f + 0.25f * bottom + 0.08f * saturate(local.x);
          body += filament(lip + 0.55f, 0.90f, lipAA) * lipLight;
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
          float alpha = coverage * (1 - clearPath * transmission * (1 - opaque));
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
