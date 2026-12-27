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
  float4 leftGlass;      // movie light at the left edge and dark-scene weight
  float4 rightGlass;
  float4 playLens;       // orbit center in card coordinates, radius, phase
  float4 developing;     // time, phase offset, image reveal, waiting for a frame
  float2 playBend;       // displacement of the soft tip inside the rigid sphere
  float playPeak;        // furthest point reached in the current entrance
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

// The placeholder and the reveal share the same flow. Three folds turn at
// different radii, then open up to let the real picture come through.
static float3 developingFrame(float3 image, float2 uv, float2 size, float4 reveal,
                              float3 left, float3 right, thread float &loading) {
  float time = reveal.x, seed = reveal.y, progress = reveal.z;
  float2 p = (uv - 0.5f) * size / min(size.x, size.y);
  float2 pivot = float2(0.115f * sin(time * 0.86f + seed), 0.085f * cos(time * 1.16f + seed));
  p -= pivot;
  float r = length(p);
  float ripple = sin(3.1f * p.x + 2.6f * p.y + time * 1.4f + seed);
  float phase = 1.15f * time + seed - 4.7f * r + 0.38f * ripple + progress * 1.6f;
  float2 axis = float2(cos(phase), sin(phase));
  float2 q = float2(dot(p, axis), dot(p, float2(-axis.y, axis.x)));
  float fold = sin(q.x * 6.1f - 0.63f * time + seed) * 0.075f + 0.04f * cos(4.f * q.y + time);
  float stream = q.y + 0.23f * q.x + fold;
  float swirl = gauss(stream - 0.108f, 0.12f) * gauss(q.x - 0.175f, 0.39f);
  float ribbon = gauss(stream - 0.025f, 0.036f) * gauss(q.x - 0.21f, 0.32f);
  float undertow = gauss(stream + 0.16f + 0.11f * sin(5.f * q.x + time), 0.102f) * gauss(q.x + 0.2f, 0.42f);
  float plume = gauss(stream + 0.075f, 0.29f) * gauss(q.x + 0.26f, 0.45f);
  float3 a = mix(float3(0.24f, 0.69f, 0.83f), left, 0.43f + 0.55f * progress);
  float3 b = mix(float3(0.58f, 0.39f, 0.93f), right, 0.46f + 0.52f * progress);
  float3 fog = float3(0.045f, 0.057f, 0.089f) + a * (0.029f + 0.34f * swirl + 0.118f * ribbon)
             + b * (0.118f * plume + 0.195f * undertow);
  // Small pockets of light follow the current instead of looping as a spinner.
  for (int i=0; i<3; ++i) {
    float k = float(i);
    float age = fract(time * (0.43f + 0.056f * k) + 0.327f * k + seed);
    float2 bubble = q - float2(0.11f + 0.23f * age + 0.064f * sin(4.f * k + time),
                               0.21f - 0.38f * age + 0.058f * cos(2.8f * k));
    float envelope = 4.f * age * (1 - age);
    float extent = 0.009f + 0.021f * envelope;
    float edge = gauss(length(bubble) - extent, 0.006f);
    fog += a * (0.14f * edge + 0.16f * spot(bubble + 0.42f * extent, float2(0.009f))) * envelope;
  }
  float threshold = clamp(0.10f + 0.86f * length(uv - 0.5f) + 0.09f * ripple - 0.11f * swirl, 0.12f, 0.88f);
  float scene = smoothstep(threshold - 0.27f, threshold + 0.27f, progress);
  scene = mix(scene * smoothstep(0.f, 0.23f, progress), 1.f, smoothstep(0.67f, 1.f, progress));
  loading = 1 - scene;
  return mix(fog, image, scene);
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
                                 texture2d<float> labels [[texture(2)]]) {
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
  float lod = max(0.f, log2(2.2f * aa));
  float blend = card.surface.x;
  float3 accent = card.tint.rgb;
  // The two shoulders collect light from their own half of the picture.
  // Color moves in the lens as the viewing angle changes, not in the film.
  float4 film = mix(card.leftGlass, card.rightGlass,
                    smoothstep(0.08f, 0.92f, uv.x + 0.10f * (uv.y - 0.5f) - 0.06f * card.layers.x));
  float glass = 0.20f * smoothstep(0.32f, 1.f, film.w);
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

  // A short contact shadow follows the moving light. The broader shadow
  // belongs to the group and is drawn once, underneath the returning cards.
  if (sd > -feather) {
    float lift = 1 - 0.5f * defocus;
    float2 offset = float2(-0.18f * card.lighting.x, 4 + 7 * lift - 0.16f * card.lighting.y);
    float shadow = cardDistance(centered - offset, size * 0.5f - float2(4, 5), radius - 4);
    float contact = cardDistance(centered - 0.33f * offset, size * 0.5f - 2, radius - 2);
    result.a = 0.19f * gauss(max(shadow, 0.f), 12 + 9 * lift)
             + 0.20f * gauss(max(contact, 0.f), 5.5f);
    // Spread the light from a band of film over a soft, receding footprint.
    // Coarser mip levels at distance lose detail before the color fades.
    float below = p.y - size.y;
    if (below > 0 && below < 42 && defocus < 1) {
      float x = (centered.x - offset.x * (0.6f + below * 0.06f)) / size.x;
      float gap = 5.8f + 14.f * x * x;
      float fade = smoothstep(0.f, gap, below) * gauss(below - gap, 11.f);
      float width = 1 - smoothstep(0.16f, 0.51f, abs(x));
      float2 source = float2(x + 0.5f, 0.96f - below * 0.004f);
      float3 color = frameAt(frame, previous, source, 5.2f + below * 0.074f, blend, display);
      float3 spill = mix(color, pigment, 0.18f) + 0.085f * pearl;
      result = over(result, spill, card.lighting.w * width * fade * (1 - defocus));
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
  // Recover the tilt of the actual plane. Its back surface is a little
  // smaller in perspective and shifts away as the card turns.
  float2 tilt = float2(card.projection[0].z, card.projection[1].z) * 600;
  float2 thickness = float2(0, 1.6f) - 15 * tilt;
  float2 q = max(abs(centered) - size * 0.5f + radius, 0.f);
  float2 outward = normalize(sign(centered) * q * q + 0.0001f);
  if (sd > -feather && sd < 6 + feather && defocus < 1) {
    float back = cardDistance(centered - thickness, size * 0.5f - 0.45f, radius);
    float2 sideUV = filmUV - (outward * 12 + thickness) / size;
    float3 edge = frameAt(frame, previous, sideUV, max(2.f, lod), blend, display);
    float polish = 1 - smoothstep(0.f, 0.48f + aa, abs(back + 0.42f));
    float3 wall = edge * 0.48f + 0.042f * accent + 0.035f;
    wall += pigment * glass * (0.16f + 0.14f * polish);
    wall += pearl * (0.035f + 0.075f * polish) *
            (0.46f + 0.54f * abs(dot(outward, normalize(float2(-0.45f, 1) + tilt))));
    result = over(result, wall, (1 - smoothstep(-feather, feather, back)) * (1 - defocus) * 0.89f);
  }
  if (sd < feather) {
    // An analytic lens, flat across the labels and curved over the final
    // nine points. Refract the picture through the lens before compositing
    // the type. It has a fixed depth behind the moving face of the glass.
    float rim = saturate(1 + sd / 9.5f) * (1 - defocus);
    float slope = 0.99f * rim * rim;
    float3 normal = float3(outward * slope, sqrt(1 - slope * slope));
    float3 eye = normalize(float3(-tilt - centered / 850, 1));
    float3 ray = refract(-eye, normal, 1.f / 1.49f);
    float2 bend = 10 * rim * (ray.xy / max(-ray.z, 0.35f) + 0.67f * eye.xy);
    float2 lensUV = filmUV + bend / size;
    float imageBlend = card.developing.z < 1 ? 1 : blend;
    float3 rgb = frameAt(frame, previous, lensUV, lod, imageBlend, display);
    // Light arriving through a curved side separates by wavelength. The
    // movie stays registered through the flat center, including all type.
    float side = smoothstep(0.3f, 0.96f, abs(outward.x)) * (1 - defocus);
    if (rim > 0 && side > 0) {
      float2 separation = outward * (1.55f * rim * slope * side) / size;
      rgb.r = frameAt(frame, previous, lensUV + separation, lod, imageBlend, display).r;
      rgb.b = frameAt(frame, previous, lensUV - separation, lod, imageBlend, display).b;
    }
    float placeholder = 0;
    if (card.developing.z < 1) {
      rgb = developingFrame(rgb, uv, size, card.developing, card.leftGlass.rgb, card.rightGlass.rgb, placeholder);
    }
    float vignette = smoothstep(0.51f, 1.f, uv.y);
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
    float lip = gauss(sd + 2.1f, 4.2f);
    float paneDepth = gauss(sd + 3.f, 13.f + 9.f * facing);
    float shoulder = 0.35f + 0.65f * abs(outward.x);
    float pool = paneDepth * (0.064f + 0.125f * facing) * shoulder + lip * (0.14f + 0.13f * side);
    rgb += max(0.f, 1 - rgb) * pigment * prismGlass *
           (pool + 0.095f * pane + 0.073f * bounce);
    specular += prismGlass * pigment * lip * 0.032f * (1 - defocus);
    // The episode floats above a locally frosted sample of this same frame.
    float2 episodePoint = p - parallax * float2(4.33f, 2.6f);
    float width = card.surface.y;
    float capsule = roundedBox(episodePoint - float2(size.x - min(15.f, inset) - width * 0.5f, 24.5f), float2(width * 0.5f, 10), 10);
    if (width > 0 && capsule < 5 + feather) {
      float3 frost = frameAt(frame, previous, filmUV, max(4.4f, lod), blend, display);
      float3 glass = frost * 0.48f + 0.05f;
      rgb = mix(rgb, glass, 0.64f * (1 - smoothstep(-feather, feather, capsule)));
      rgb += 0.063f * (1 - smoothstep(0.f, aa + 0.46f, abs(capsule))) / (1 + blur);
    }
    float2 titlePoint = p - parallax * float2(3.47f, 2.13f);
    float2 textPoint = width > 0 && p.y < 36 ? episodePoint : titlePoint;
    if (all(textPoint >= 0) && all(textPoint < size)) {
      // Sample the projected pixel footprint rather than the bevel's distance
      // gradient. Small type then keeps its weight as the card turns.
      float typeLOD = max(0.f, log2(2 * pixel));
      float2 a = (dx + dy) * 0.25f, b = (dx - dy) * 0.25f;
      float glyph = 0.25f * (ink(labels, textPoint - a, typeLOD) + ink(labels, textPoint + a, typeLOD)
                           + ink(labels, textPoint - b, typeLOD) + ink(labels, textPoint + b, typeLOD));
      bool episode = width > 0 && textPoint.y < 36;
      bool subtitle = card.surface.z > 0 && textPoint.y >= card.surface.z;
      float shadow = ink(labels, textPoint - float2(0, 1.25f), max(3.1f, typeLOD));
      rgb *= 1 - (episode ? 0.26f : 0.58f) * shadow;
      rgb = mix(rgb, float3(1), glyph * (episode ? 0.80f : subtitle ? 0.75f : 1.f));
      whiteMask = glyph;
      whiteGain = glyph * (episode ? 0.25f : subtitle ? 0.18f : 1.f);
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
      float glint = (0.027f + (0.23f + 0.28f * arc + 0.25f * activity) * catchlight) * edge * (1 - defocus);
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
        float caustic = 2.05f + 1.25f * outward.y + 1.35f * (along - focus) + 2.1f * dot(tilt, outward);
        float3 bands = (-sd - caustic) + float3(1.1f, 0.04f, -1.12f) * (0.72f + 0.52f * flare);
        float3 spectrum = exp2(-bands * bands / (0.44f + 0.56f * aa));
        spectrum += 0.28f * spectrum.zxy;
        rgb += max(0.f, 1 - rgb) * spectrum * (0.5f * side * flare);
        specular += spectrum * (0.19f * side * flare);
      }
      rgb *= 1 - inner * (0.12f + 0.14f * (1 - keyArc)) * (1 - bright);
      rgb += accent * 0.033f * inner * (1 - keyArc);
      float reflectionWeight = 0.105f + 0.895f * catchlight;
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
    // The desktop is sampled by a masked NSVisualEffectView under this
    // plane. Preserve the title contrast and open the glass up at the lip.
    float transmission = 0.2f - 0.15f * vignette + 0.21f * rim * (1 - bright) + 0.095f * placeholder;
    // Defocus darkens the returning cards, never fading the desktop blur
    // and artwork together. At full depth there is no raw desktop leakage.
    float opacity = 1 - card.tint.a * transmission * (1 - smoothstep(0.5f, 1.8f, blur)) * smoothstep(0.f, 7.f, -sd);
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
  if (card.playLens.w > 0 && defocus < 1) {
    float r = card.playLens.z, phase = card.playLens.w;
    float2 v = p - card.playLens.xy;
    float dist = length(v);
    if (dist < r + 17.f) {
      // The face occludes the approaching sphere only on the way in.
      // Keep the glass, gel and their shadow together throughout the exit.
      float depth = max(phase, card.playPeak);
      float rise = smoothstep(0.39f, 0.72f, depth);
      float fade = smoothstep(0.16f * depth, 0.76f * depth, phase);
      float opacity = smoothstep(0.f, 0.28f, depth) * fade * (1 - defocus);
      float cover = opacity * mix(smoothstep(-feather, feather, sd), 1.f, rise);
      float2 fall = float2(2.f, 5.f) - parallax * 2.8f;
      float shadow = spot(v - fall, float2(r + 3, r + 1));
      float castShadow = cover * (1 - smoothstep(r + 4.f, r + 17.f, dist)) *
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
          float visible = smoothstep(0.14f,0.58f,depth);
          // The lower inner wall reflects a foreshortened, inverted image of
          // the gel. Its light sinks into the caustic as the ball turns.
          if (horizon > 0.5f && abs(q.x) < 0.5f) {
            float2 ghost = float2(q.x - 0.033f, 0.752f - horizon) / float2(0.62f,0.205f);
            float2 reflected = playRestPoint(float3(ghost,0), card.playBend).xy;
            float soft = 1 - smoothstep(-0.12f,0.37f,playProfile(reflected).z);
            body += sunlight * (0.18f * visible * soft * gauss(ghost.x,0.41f));
          }
          float mask = 0, gain = 0;
          if (dist < 0.78f * r && visible > 0) {
            float cast = 0;
            float4 gel = playJelly(water, innerPoint, parallax - tilt, phase, body,
                                   card.playBend, card.developing.y, 0.5f * pixel / r, cast, gain);
            mask = gel.a * visible;
            body = mix(body * (1 - cast * visible), gel.rgb, mask);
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
