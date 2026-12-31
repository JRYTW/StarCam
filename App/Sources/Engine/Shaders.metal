// The same steps as in StarCore (Demosaic, Stacker, Develop), for twelve million pixels a second. The tests of the app compare
// both. Plain buffers are used throughout: every iPhone can read and write them in one kernel, whatever the format.
#include <metal_stdlib>
using namespace metal;

constant float3 lightWeight = float3(0.25, 0.5, 0.25);
constant float3 lumaWeight = float3(0.2126, 0.7152, 0.0722);

// MARK: Raw

struct RawParams {
  uint4 size;     // width, height, pixels per row of the input, frames (for sums)
  uint4 pattern;  // x and y of red, 1 if there is a map of bad pixels, 1 if there is a dark frame
  float4 black;   // for the four places of the pattern
  float4 gain;    // red, green, blue, scale
  float4 hot;     // threshold
};

static inline float rawAt(device const ushort *raw, constant RawParams &p, int x, int y) {
  x = x < 0 ? -x : (x >= int(p.size.x) ? 2 * (int(p.size.x) - 1) - x : x);
  y = y < 0 ? -y : (y >= int(p.size.y) ? 2 * (int(p.size.y) - 1) - y : y);
  return (float(raw[uint(y) * p.size.z + uint(x)]) - p.black[(y & 1) * 2 + (x & 1)]) * p.gain.w;
}

kernel void prepare(device const ushort *raw [[buffer(0)]], device half *out [[buffer(1)]], constant RawParams &p [[buffer(2)]],
                    device const uchar *bad [[buffer(3)]], device const half *dark [[buffer(4)]], uint2 at [[thread_position_in_grid]]) {
  int x = int(at.x), y = int(at.y);
  uint i = at.y * p.size.x + at.x;
  float v = rawAt(raw, p, x, y);
  float a = rawAt(raw, p, x - 2, y), b = rawAt(raw, p, x + 2, y), c = rawAt(raw, p, x, y - 2), d = rawAt(raw, p, x, y + 2);
  if (p.pattern.z == 1 && bad[i] != 0) {
    v = (a + b + c + d) / 4;
  } else {
    float top = max(max(a, b), max(c, d)), excess = v - top;
    if (p.hot.x > 0 && excess > p.hot.x) {
      float near = max(max(rawAt(raw, p, x - 1, y), rawAt(raw, p, x + 1, y)), max(rawAt(raw, p, x, y - 1), rawAt(raw, p, x, y + 1)));
      float far = max(max(rawAt(raw, p, x - 1, y - 2), rawAt(raw, p, x + 1, y + 2)), max(rawAt(raw, p, x - 2, y + 1), rawAt(raw, p, x + 2, y - 1)));
      if (near - far < 0.15 * excess) v = (a + b + c + d - top - min(min(a, b), min(c, d))) / 2;
    }
  }
  if (p.pattern.w == 1) v -= float(dark[i]);
  bool redColumn = ((at.x + p.pattern.x) & 1) == 0, redRow = ((at.y + p.pattern.y) & 1) == 0;
  out[i] = half(v * (redColumn == redRow ? (redRow ? p.gain.x : p.gain.z) : p.gain.y));
}

/// Adds a raw frame to a sum, for dark frames and the search for weak hot pixels.
kernel void sumRaw(device const ushort *raw [[buffer(0)]], device float *sum [[buffer(1)]], constant RawParams &p [[buffer(2)]],
                   uint2 at [[thread_position_in_grid]]) {
  sum[at.y * p.size.x + at.x] += rawAt(raw, p, int(at.x), int(at.y)) / float(p.size.w);
}

static inline float cfaAt(device const half *cfa, int2 size, int x, int y) {
  x = x < 0 ? -x : (x >= size.x ? 2 * (size.x - 1) - x : x);
  y = y < 0 ? -y : (y >= size.y ? 2 * (size.y - 1) - y : y);
  return float(cfa[y * size.x + x]);
}

kernel void demosaic(device const half *cfa [[buffer(0)]], device half4 *out [[buffer(1)]], constant RawParams &p [[buffer(2)]],
                     uint2 at [[thread_position_in_grid]]) {
  int2 size = int2(p.size.xy);
  int x = int(at.x), y = int(at.y);
  float v = cfaAt(cfa, size, x, y);
  float h1 = cfaAt(cfa, size, x - 1, y) + cfaAt(cfa, size, x + 1, y), v1 = cfaAt(cfa, size, x, y - 1) + cfaAt(cfa, size, x, y + 1);
  float h2 = cfaAt(cfa, size, x - 2, y) + cfaAt(cfa, size, x + 2, y), v2 = cfaAt(cfa, size, x, y - 2) + cfaAt(cfa, size, x, y + 2);
  float d = cfaAt(cfa, size, x - 1, y - 1) + cfaAt(cfa, size, x + 1, y - 1) + cfaAt(cfa, size, x - 1, y + 1) + cfaAt(cfa, size, x + 1, y + 1);
  bool redColumn = ((at.x + p.pattern.x) & 1) == 0, redRow = ((at.y + p.pattern.y) & 1) == 0;
  float3 o;
  if (redColumn == redRow) {
    float green = (4 * v + 2 * (h1 + v1) - (h2 + v2)) / 8, other = (6 * v + 2 * d - 1.5 * (h2 + v2)) / 8;
    o = redRow ? float3(v, green, other) : float3(other, green, v);
  } else {
    float across = (5 * v + 4 * h1 - d - h2 + 0.5 * v2) / 8, down = (5 * v + 4 * v1 - d - v2 + 0.5 * h2) / 8;
    o = redRow ? float3(across, v, down) : float3(down, v, across);
  }
  out[at.y * p.size.x + at.x] = half4(half3(o), 1);
}

// MARK: Video

static inline float3 toLinear(float3 c) { return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= 0.04045); }

/// size: width, height, bytes per row of the brightness, bytes per row of the colour.
kernel void fromVideo(device const uchar *luma [[buffer(0)]], device const uchar *chroma [[buffer(1)]], device half4 *out [[buffer(2)]],
                      constant uint4 &size [[buffer(3)]], uint2 at [[thread_position_in_grid]]) {
  float y = float(luma[at.y * size.z + at.x]) / 255;
  uint k = (at.y / 2) * size.w + (at.x / 2) * 2;
  float cb = float(chroma[k]) / 255 - 0.5, cr = float(chroma[k + 1]) / 255 - 0.5;
  float3 c = float3(y + 1.5748 * cr, y - 0.1873 * cb - 0.4681 * cr, y + 1.8556 * cb);
  out[at.y * size.x + at.x] = half4(half3(toLinear(clamp(c, 0.0, 1.0))), 1);
}

/// Brightness at half the size, for the search for stars.
kernel void halfLight(device const half4 *in [[buffer(0)]], device float *out [[buffer(1)]], constant uint4 &size [[buffer(2)]],
                      uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * 2 * size.x + at.x * 2;
  float3 s = float3(in[i].rgb) + float3(in[i + 1].rgb) + float3(in[i + size.x].rgb) + float3(in[i + size.x + 1].rgb);
  out[at.y * (size.x / 2) + at.x] = dot(s, lightWeight) * 0.25;
}

// MARK: Stack

struct StackParams {
  uint4 size;    // width, height, columns and rows of the grid
  uint4 mask;    // width, height of the mask, 1 if there is one, 1 if the frame has to be warped
  float4 noise;  // background, sigma, kappa, grid step
};

static inline float maskAt(device const float *m, uint2 size, float2 p, float2 full) {
  float2 q = (p + 0.5) * float2(size) / full - 0.5, f = floor(q), t = q - f;
  int2 lo = clamp(int2(f), int2(0), int2(size) - 1), hi = clamp(int2(f) + 1, int2(0), int2(size) - 1);
  int w = int(size.x);
  return mix(mix(m[lo.y * w + lo.x], m[lo.y * w + hi.x], t.x), mix(m[hi.y * w + lo.x], m[hi.y * w + hi.x], t.x), t.y);
}

static inline float4 cubicWeights(float t) {
  float t2 = t * t, t3 = t2 * t;
  return float4(-0.5 * t + t2 - 0.5 * t3, 1 - 2.5 * t2 + 1.5 * t3, 0.5 * t + 2 * t2 - 1.5 * t3, -0.5 * t2 + 0.5 * t3);
}

static inline float3 cubicAt(device const half4 *in, int2 size, float2 p) {
  float2 f = floor(p);
  int2 o = int2(f);
  float4 wx = cubicWeights(p.x - f.x), wy = cubicWeights(p.y - f.y);
  float3 sum = 0, lo = INFINITY, hi = -INFINITY;
  for (int j = 0; j < 4; j++) {
    int y = clamp(o.y + j - 1, 0, size.y - 1);
    float3 row = 0;
    for (int i = 0; i < 4; i++) {
      float3 v = float3(in[y * size.x + clamp(o.x + i - 1, 0, size.x - 1)].rgb);
      row += v * wx[i];
      if ((i == 1 || i == 2) && (j == 1 || j == 2)) { lo = min(lo, v); hi = max(hi, v); }
    }
    sum += row * wy[j];
  }
  float3 slack = 0.25 * (hi - lo);
  return clamp(sum, lo - slack, hi + slack);
}

kernel void accumulateMean(device const half4 *in [[buffer(0)]], device float4 *mean [[buffer(1)]], device float *variance [[buffer(2)]],
                           constant StackParams &p [[buffer(3)]], device const float2 *grid [[buffer(4)]], device const float *mask [[buffer(5)]],
                           uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * p.size.x + at.x;
  float2 q = float2(at), full = float2(p.size.xy);
  float3 c;
  if (p.mask.w == 1) {
    uint step = uint(p.noise.w);
    uint2 cell = at / step;
    float2 t = float2(at - cell * step) / float(step);
    uint k = cell.y * p.size.z + cell.x;
    q = mix(mix(grid[k], grid[k + 1], t.x), mix(grid[k + p.size.z], grid[k + p.size.z + 1], t.x), t.y);
    if (!(q.x >= 1 && q.y >= 1 && q.x < full.x - 2 && q.y < full.y - 2)) return;
    c = cubicAt(in, int2(p.size.xy), q);
  } else {
    c = float3(in[i].rgb);
  }
  float w = p.mask.z == 1 ? maskAt(mask, p.mask.xy, q, full) : 1;
  if (w <= 0.01) return;
  float4 m = mean[i];
  if (m.w <= 0) {
    mean[i] = float4(c, w);
    variance[i] = 0;
    return;
  }
  float before = dot(m.rgb, lightWeight), l = dot(c, lightWeight), d = l - before;
  if (p.noise.z > 0) {
    float excess = max(0.0, before - p.noise.x);
    float model = p.noise.y * p.noise.y * (1 + excess / max(p.noise.x, 1e-3)) + 0.04 * excess * excess;
    float limit = p.noise.z * sqrt(m.w < 8 ? model : max(model, variance[i]));
    float3 each = c - m.rgb;
    if (d > limit || max(each.r, max(each.g, each.b)) > 1.8 * limit) return;
    if (d < -limit) {
      if (m.w < 8) {
        mean[i] = float4(c, w);
        variance[i] = 0;
      }
      return;
    }
  }
  float k = w / (m.w + w);
  mean[i] = float4(m.rgb + (c - m.rgb) * k, m.w + w);
  variance[i] += (d * (l - (before + d * k)) - variance[i]) * k;
}

/// params: 1 or less, how much of the old light stays.
kernel void accumulateMax(device const half4 *in [[buffer(0)]], device half4 *most [[buffer(1)]], constant uint4 &size [[buffer(2)]],
                          constant float4 &params [[buffer(3)]], uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * size.x + at.x;
  most[i] = half4(max(half3(float3(most[i].rgb) * params.x), in[i].rgb), 1);
}

/// Finished stack: colours of the screen instead of those of the sensor, and the share of frames instead of their number.
kernel void pack(device const float4 *mean [[buffer(0)]], device half4 *out [[buffer(1)]], constant uint4 &size [[buffer(2)]],
                 constant float4 *m [[buffer(3)]], uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * size.x + at.x;
  float3 c = mean[i].rgb;
  out[i] = half4(half3(dot(m[0].xyz, c), dot(m[1].xyz, c), dot(m[2].xyz, c)), half(min(mean[i].w * m[0].w, 1.0)));
}

kernel void packHalf(device const half4 *in [[buffer(0)]], device half4 *out [[buffer(1)]], constant uint4 &size [[buffer(2)]],
                     constant float4 *m [[buffer(3)]], uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * size.x + at.x;
  float3 c = float3(in[i].rgb);
  out[i] = half4(half3(dot(m[0].xyz, c), dot(m[1].xyz, c), dot(m[2].xyz, c)), 1);
}

// MARK: Develop

struct LookParams {
  uint4 size;      // width and height of the output, how many pixels of the stack make one of it, 1 = daylight curve
  uint4 layers;    // 1 if there is a sky, a ground, trails, a mask
  uint4 mask;      // width, height; full width, full height
  float4 gain;     // red, green, blue, ground
  float4 range;    // black, 1 / (white - black), midtone, saturation
  float4 light;    // gradient, pedestal, vignette, trails
  float4 extra;    // noise of one frame, contrast, denoise, colour denoise
  float4 detail;   // star reduction, unused
  float4 scale[8]; // gain and share of noise per scale
  float4 glow[6];  // terms of the gradient
};

static inline float4 readBlock(device const half4 *in, uint2 at, uint step, uint width) {
  float4 s = 0;
  for (uint j = 0; j < step; j++) for (uint i = 0; i < step; i++) s += float4(in[(at.y * step + j) * width + at.x * step + i]);
  return s / float(step * step);
}

kernel void compose(device const half4 *sky [[buffer(0)]], device const half4 *ground [[buffer(1)]], device const half4 *trails [[buffer(2)]],
                    device const float *mask [[buffer(3)]], device half4 *out [[buffer(4)]], constant LookParams &p [[buffer(5)]],
                    uint2 at [[thread_position_in_grid]]) {
  uint step = p.size.z;
  float2 full = float2(p.mask.zw), q = (float2(at) + 0.5) * float(step) - 0.5;
  float reach = max(full.x, full.y) / 2;
  float2 u = (q - (full - 1) / 2) / reach;
  float flat = 1 + p.light.z * dot(u, u) / (dot(full, full) / 4 / (reach * reach));
  float3 glow = p.glow[0].rgb + p.glow[1].rgb * u.x + p.glow[2].rgb * u.y + p.glow[3].rgb * u.x * u.x + p.glow[4].rgb * u.x * u.y + p.glow[5].rgb * u.y * u.y;
  glow = p.light.x * (glow - p.light.y);
  float share = p.layers.w == 1 ? maskAt(mask, p.mask.xy, q, full) : 1;
  float3 c = 0;
  if (p.layers.y == 1) {
    c = readBlock(ground, at, step, p.mask.z).rgb * flat;
    if (p.layers.w == 1) {
      c += (dot(c, lightWeight) - c) * (0.7 * (1 - share));
      c *= p.gain.w + (1 - p.gain.w) * share;
    }
    c -= glow * share;
  }
  if (p.layers.x == 1) {
    float4 s = readBlock(sky, at, step, p.mask.z);
    float covered = p.layers.y == 1 ? share * smoothstep(0.02, 0.2, s.w) : 1;
    c = mix(c, s.rgb * flat - glow, covered);
  }
  if (p.layers.z == 1) {
    float3 d = readBlock(trails, at, step, p.mask.z).rgb * flat - glow * share - c;
    c += d * (smoothstep(4.5, 9.0, dot(d, lightWeight) / max(p.extra.x, 1e-5)) * p.light.w);
  }
  c *= p.gain.rgb;
  if (p.size.w == 0) c = (c - p.range.x) * p.range.y;
  out[at.y * p.size.x + at.x] = half4(half3(clamp(c, -200.0, 200.0)), 1);
}

static inline float mtf(float m, float x) {
  if (x <= 0) return x * (1 - m) / m;
  if (x >= 1) return 1;
  return (m - 1) * x / ((2 * m - 1) * x - m);
}


/// size: width, height, distance of the samples, 1 = from top to bottom.
kernel void blur(device const half4 *in [[buffer(0)]], device half4 *out [[buffer(1)]], constant uint4 &size [[buffer(2)]],
                 uint2 at [[thread_position_in_grid]]) {
  constexpr float b[5] = {0.0625, 0.25, 0.375, 0.25, 0.0625};
  int n = int(size.w == 1 ? size.y : size.x), place = int(size.w == 1 ? at.y : at.x);
  float3 s = 0;
  for (int i = 0; i < 5; i++) {
    int k = place + (i - 2) * int(size.z);
    k = k < 0 ? -k : k;
    k = clamp(k >= n ? 2 * (n - 1) - k : k, 0, n - 1);
    uint o = size.w == 1 ? uint(k) * size.x + at.x : at.y * size.x + uint(k);
    s += float3(in[o].rgb) * b[i];
  }
  out[at.y * size.x + at.x] = half4(half3(s), 1);
}

/// Noise of the brightness, noise of the colour, brightness of the sky.
static inline float4 noiseAt(device const float4 *noise, constant float4 &tiles, uint2 at) {
  float2 grid = tiles.xy, q = clamp((float2(at) + 0.5) / tiles.z - 0.5, float2(0), grid - 1), f = floor(q), t = q - f;
  uint2 lo = uint2(f), hi = min(lo + 1, uint2(grid) - 1);
  uint w = uint(grid.x);
  return mix(mix(noise[lo.y * w + lo.x], noise[lo.y * w + hi.x], t.x), mix(noise[hi.y * w + lo.x], noise[hi.y * w + hi.x], t.x), t.y);
}

static inline float3 stretched(float3 c, constant LookParams &p) {
  if (p.size.w == 1) {
    c = clamp(c, 0.0, 1.0);
    return select(1.055 * pow(c, float3(1 / 2.4)) - 0.055, c * 12.92, c <= 0.0031308);
  }
  float m = p.range.z, l = dot(c, lumaWeight);
  float3 kept = l > 1e-4 ? c * (mtf(m, l) / l) : c * ((1 - m) / m);
  return min(kept * 0.6 + float3(mtf(m, c.r), mtf(m, c.g), mtf(m, c.b)) * 0.4, 1.0);
}

kernel void stretchLight(device const half4 *in [[buffer(0)]], device half4 *out [[buffer(1)]], constant LookParams &p [[buffer(2)]],
                         uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * p.size.x + at.x;
  out[i] = half4(half3(stretched(float3(in[i].rgb), p)), 1);
}

/// Sets the top of the stars aside while the scales are worked on. pass.x: 1 = after the stretch.
kernel void splitStars(device half4 *picture [[buffer(0)]], device half4 *stars [[buffer(1)]], constant LookParams &p [[buffer(2)]],
                       device const float4 *noise [[buffer(3)]], constant float4 &tiles [[buffer(4)]], constant uint4 &pass [[buffer(5)]],
                       uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * p.size.x + at.x;
  float3 c = float3(picture[i].rgb), low = c;
  if (p.size.w == 0) {
    float4 n = noiseAt(noise, tiles, at);
    float limit = pass.x == 1 ? stretched(float3(n.z), p).x + 0.12 : n.z + 20 * n.x + 0.25 * abs(n.z), top = max(c.r, max(c.g, c.b));
    if (top > limit && top > 0) low = c * max(0.0, limit / top);
  }
  picture[i] = half4(half3(low), 1);
  stars[i] = half4(half3((c - low) * (pass.x == 1 ? 1 - 0.75 * p.detail.x : 1)), 0);
}

kernel void joinStars(device half4 *picture [[buffer(0)]], device const half4 *stars [[buffer(1)]], constant uint4 &size [[buffer(2)]],
                      uint2 at [[thread_position_in_grid]]) {
  picture[at.y * size.x + at.x] += stars[at.y * size.x + at.x];
}

static inline float keep(float v, float t) { return t <= 0 ? 1 : clamp((v - t) / t, 0.1, 1.0); }

/// pass: scale, 1 = structure, 1 = first scale, 1 = last scale.
kernel void addDetail(device const half4 *fine [[buffer(0)]], device const half4 *coarse [[buffer(1)]], device half4 *sum [[buffer(2)]],
                      constant LookParams &p [[buffer(3)]], constant uint4 &pass [[buffer(4)]], device const float4 *noise [[buffer(5)]],
                      constant float4 &tiles [[buffer(6)]], uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * p.size.x + at.x, k = pass.x;
  float3 d = float3(fine[i].rgb) - float3(coarse[i].rgb);
  float l = dot(d, lumaWeight);
  float3 color = d - l;
  if (pass.y == 1) {
    if (k < 3 && l > 0) l *= 1 - 0.75 * p.detail.x;
    l *= 1 + p.scale[k].x / (1 + abs(l) / 0.06);
  } else {
    float4 n = noiseAt(noise, tiles, at);
    l *= keep(abs(l), 4 * p.extra.z * n.x * p.scale[k].y);
    if (k < 6) {
      float3 a = abs(color);
      color *= keep(max(a.r, max(a.g, a.b)), (k < 2 ? 6 : 10) * p.extra.w * n.y * p.scale[k].y);
    }
  }
  float3 s = pass.z == 1 ? float3(0) : float3(sum[i].rgb);
  s += color + l;
  if (pass.w == 1) s += float3(coarse[i].rgb);
  sum[i] = half4(half3(s), 1);
}

static inline float3 finished(float3 c, constant LookParams &p) {
  float l = dot(c, lumaWeight);
  float3 color = (c - l) * p.range.w;
  float x = clamp(l, 0.0, 1.0), t = sqrt(x), night = t * t * (3 - 2 * t);
  l += p.extra.y * ((p.size.w == 0 ? night * night : x * x * (3 - 2 * x)) - x);
  return clamp(color + l, 0.0, 1.0);
}

kernel void finish8(device const half4 *in [[buffer(0)]], device uchar4 *out [[buffer(1)]], constant LookParams &p [[buffer(2)]],
                    uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * p.size.x + at.x;
  // A little noise hides the steps of eight bits in a dark sky.
  float dither = fract(52.9829189 * fract(dot(float2(at), float2(0.06711056, 0.00583715)))) - 0.5;
  out[i] = uchar4(uchar3(clamp(finished(float3(in[i].rgb), p) * 255 + 0.5 + dither, 0.0, 255.0)), 255);
}

kernel void finish16(device const half4 *in [[buffer(0)]], device ushort4 *out [[buffer(1)]], constant LookParams &p [[buffer(2)]],
                     uint2 at [[thread_position_in_grid]]) {
  uint i = at.y * p.size.x + at.x;
  out[i] = ushort4(ushort3(finished(float3(in[i].rgb), p) * 65535 + 0.5), 65535);
}
