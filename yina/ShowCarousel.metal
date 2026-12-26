//
// ShowCarousel.metal
// One premultiplied, perspective-correct plane per show, back to front.
//
#include <metal_stdlib>
using namespace metal;

// Keep the 16-byte lanes in sync with ShowCarouselRenderer.Uniforms.
struct Card {
  float3x3 projection;
  float4 viewport;       // width, height, opacity, blur in card points
  float4 layers;         // artwork/label parallax, glass highlight position
  float4 progress;       // tip position, outward normal. Negative x means hidden.
  float4 lighting;       // projected light offset, brightness, reflection
  float4 surface;        // preview blend, episode width, hover, placeholder
  float4 tint;           // artwork accent, native desktop material available
  float4 geometry;       // face width, height, cubic corner radius, text inset
  float4 display;        // linear headroom, HDR flags on both frames, expand highlights
  float4 light;          // intensity, drift, dispersion, phase of the traveling reflection
};

struct Vertex {
  float4 position [[position]];
  float2 point;
};

vertex Vertex carouselVertex(uint index [[vertex_id]], constant Card &card [[buffer(0)]]) {
  // Leave room for the light, soft shadow and a short inverted reflection.
  float2 halfSize = card.geometry.xy * 0.5f;
  float2 p = float2((index & 1) ? halfSize.x + 50 : -halfSize.x - 50,
                    (index & 2) ? halfSize.y + 52 : -halfSize.y - 50);
  float3 q = card.projection * float3(p, 1);
  float2 clip = q.xy * float2(2, -2) / card.viewport.xy + float2(-1, 1) * q.z;
  return {float4(clip, 0, q.z), p + halfSize};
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
  float2 extent = float2(labels.get_width(), labels.get_height()) * 0.5f;
  return labels.sample(linearSampler, p / extent, level(lod)).a;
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

fragment float4 carouselFragment(Vertex in [[stage_in]], constant Card &card [[buffer(0)]],
                                 texture2d<float> frame [[texture(0)]],
                                 texture2d<float> previous [[texture(1)]],
                                 texture2d<float> labels [[texture(2)]]) {
  float2 size = card.geometry.xy;
  float radius = card.geometry.z, inset = card.geometry.w;
  float2 p = in.point, centered = p - size * 0.5f;
  float2 uv = p / size;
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
  float3 pearl = mix(accent, float3(1), 0.72f);
  float2 parallax = card.layers.xy;
  // Pin the edges while letting the image plane move below the labels.
  float2 filmUV = uv + parallax * 0.014f * saturate(4 * uv * (1 - uv));
  float4 result = 0;
  float3 specular = 0;
  float4 display = card.display;
  float whiteMask = 0;
  float whiteGain = 0;

  // The mirror recedes faster than the face. No floor or opaque background.
  if (sd > -feather) {
    float lift = 1 - 0.5f * defocus;
    float2 offset = float2(-0.25f * card.lighting.x, 6 + 10 * lift - 0.21f * card.lighting.y);
    float shadow = cardDistance(centered - offset, size * 0.5f - float2(4, 5), radius - 4);
    float contact = cardDistance(centered - 0.33f * offset, size * 0.5f - 2, radius - 2);
    result.a = 0.26f * spot(float2(max(shadow, 0.f), 0), float2(13 + 8 * lift, 1))
             + 0.24f * spot(float2(max(contact, 0.f), 0), float2(7, 1));
    float below = p.y - size.y;
    if (below > 3 && below < 41 && defocus < 1) {
      float2 mirror = float2(p.x - card.lighting.x * 0.18f, size.y + 3 - below);
      float distance = cardDistance(mirror - size * 0.5f, size * 0.5f, radius);
      float alpha = (1 - smoothstep(-3.f, 3.f, distance)) * powr(saturate((41 - below) / 38.f), 2.f);
      float3 rgb = frameAt(frame, previous, mirror / size, max(2.6f, lod), blend, display);
      result = over(result, rgb, card.lighting.w * alpha * (1 - defocus));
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
    wall += pearl * (0.08f + 0.19f * polish) *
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
    float3 rgb = frameAt(frame, previous, lensUV, lod, blend, display);
    // Light arriving through a curved side separates by wavelength. The
    // movie stays registered through the flat center, including all type.
    float side = smoothstep(0.3f, 0.96f, abs(outward.x)) * (1 - defocus);
    if (rim > 0 && side > 0) {
      float2 separation = outward * (1.55f * rim * slope * side) / size;
      rgb.r = frameAt(frame, previous, lensUV + separation, lod, blend, display).r;
      rgb.b = frameAt(frame, previous, lensUV - separation, lod, blend, display).b;
    }
    float placeholder = card.surface.w;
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
    rgb += max(0.f, 1 - rgb) * reflectionLight * (1 - defocus);

    // The episode floats above a locally frosted sample of this same frame.
    float2 episodePoint = p - parallax * float2(4.33f, 2.6f);
    float width = card.surface.y;
    float capsule = roundedBox(episodePoint - float2(size.x - min(15.f, inset) - width * 0.5f, 24.5f), float2(width * 0.5f, 10), 10);
    if (width > 0 && capsule < 5 + feather) {
      float3 frost = frameAt(frame, previous, filmUV, max(4.4f, lod), blend, display);
      float3 glass = frost * 0.48f + 0.05f;
      rgb = mix(rgb, glass, 0.64f * (1 - smoothstep(-feather, feather, capsule)));
      rgb += 0.098f * (1 - smoothstep(0.f, aa + 0.46f, abs(capsule))) / (1 + blur);
    }
    float2 titlePoint = p - parallax * float2(3.47f, 2.13f);
    float2 textPoint = p.y < 38 ? episodePoint : titlePoint;
    if (textPoint.x < size.x && textPoint.y < size.y) {
      rgb *= 1 - 0.64f * ink(labels, textPoint - float2(0, 1.5f), max(2.1f, lod));
      float glyph = ink(labels, textPoint, lod);
      bool small = textPoint.y < 38;
      rgb = mix(rgb, float3(1), glyph * (small ? 0.82f : 1.f));
      whiteMask = glyph;
      whiteGain = glyph * (small ? 0.37f : 1.f);
    }
    float2 playCenter = size - float2(inset + 10, size.x < 150 ? 24 : 31);
    float2 play = (titlePoint - playCenter) * 1.38f;
    if (card.surface.z > 0 && all(abs(play) < float2(16, 15))) {
      float2 symbol = play + float2(size.x + 18, size.y * 0.5f);
      rgb *= 1 - 0.65f * card.surface.z * ink(labels, symbol - float2(0, 1), 2.1f);
      float symbolMask = card.surface.z * ink(labels, symbol, lod);
      rgb = mix(rgb, float3(1), symbolMask);
      whiteMask = max(whiteMask, symbolMask);
      whiteGain = max(whiteGain, symbolMask);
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
      float sweep = spot(uv - card.layers.zw, float2(0.31f, 0.32f));
      float glint = (0.067f + 0.36f * arc + 0.26f * sweep) * edge * (1 - defocus);
      float3 focusColor = mix(pearl, float3(1.f), 0.55f);
      float inner = rim * (1 - rim) * 4;
      // The inside reflection of a white source fans into spectral fringes.
      // Its center and spread change around the corner and with viewing angle.
      if (side > 0) {
        float along = uv.y + outward.y * 0.12f - viewLight.y * 0.36f + tilt.y;
        float focus = 0.48f + outward.x * (0.22f - tilt.x) + parallax.x * 0.16f;
        float flare = spot(float2(along - focus, 0), float2(0.26f, 1));
        flare += 0.45f * spot(float2(along - focus + 0.48f * outward.x, 0), float2(0.13f, 1));
        float caustic = 2.05f + 1.25f * outward.y + 1.35f * (along - focus) + 2.1f * dot(tilt, outward);
        float3 bands = (-sd - caustic) + float3(1.1f, 0.04f, -1.12f) * (0.72f + 0.52f * flare);
        float3 spectrum = exp2(-bands * bands / (0.44f + 0.56f * aa));
        spectrum += 0.28f * spectrum.zxy;
        rgb += max(0.f, 1 - rgb) * spectrum * (0.5f * side * flare);
        specular += spectrum * (0.19f * side * flare);
      }
      rgb *= 1 - inner * (0.12f + 0.14f * (1 - keyArc)) * (1 - bright);
      rgb += accent * 0.075f * inner * (1 - keyArc);
      float reflected = saturate(glint + 0.24f * fresnel +
                (0.42f * keyReflection + 0.25f * fill) * smoothstep(0.f, 0.45f, rim));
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
    float transmission = 0.2f - 0.15f * vignette + 0.21f * rim * (1 - bright) + 0.36f * placeholder;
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
