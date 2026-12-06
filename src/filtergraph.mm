// ctxDrawFilterGraph: an SVG filter graph (<filter> and its fe* primitives)
// run by Metal compute kernels and drawn into a surface, the macOS half of
// react-x11-components' docs/prd-svg-filters-gpu.md.
//
// The graph is react-x11-components' CompiledFilter as data (FilterGraph):
// the region's size, the user-to-region matrix, and the primitives in order,
// each with its inputs, its subregion in region pixels, the colour space it
// works in and its numbers. src/html/css/svg-filter.ts's runFilter is the
// reference, primitive by primitive: where its numbers and these differ, it
// is this file that is wrong.
//
// A run, on the calling thread:
//   1. the graph is read and checked whole: a primitive or a value this does
//      not take answers false before anything is made, so the caller runs the
//      filter itself and nothing is half drawn;
//   2. the source surface is wrapped in a texture without a copy: its
//      IOSurface, or a buffer laid over its bitmap from the page the bitmap
//      begins in (copied once only where Metal will not have that);
//   3. one compute pass per primitive (two to six for a blur) into RGBA16F
//      textures (RGBA32F where the graph asks for `precision: 'float'`)
//      from a pool, each in its primitive's colour space — a
//      conversion is done where an input is read, never as a pass of its
//      own — and a result's texture goes back to the run's free list after
//      its last read, as runFilter lets a plane go; an feTurbulence is
//      kept by its numbers, and a run after takes it as it is;
//   4. the last result, in sRGB, premultiplied 8-bit into a shared buffer;
//      the command buffer is waited for, and the buffer drawn as a CGImage
//      with its corner at (dx, dy) under the destination's state, as
//      ctxDrawSurface draws.
//
// The shaders are compiled from source at the first call (filterGraph-
// Primitives or ctxDrawFilterGraph), with fast math off: feTurbulence's
// lattice arithmetic is the reference code's, and a fast reciprocal moved
// its noise by more than the two levels a GPU path is held to.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>
#include <mach/mach.h>
#include <napi.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

// backend.mm
struct CALSurfaceView {
  CGContextRef ctx;
  IOSurfaceRef iosurface;
  uint8_t* data;
  size_t width, height, bytesPerRow;
};
bool CALSurfaceViewOf(Napi::Value v, CALSurfaceView* out);

namespace {

// ---------------------------------------------------------------------------
// The kernels. Every argument struct is 4-byte scalars and arrays of them, so
// its layout is the same on both sides; texture(0) is what a pass writes,
// texture(1) and texture(2) what it reads.

const char* kShaders = R"METAL(
#include <metal_stdlib>
using namespace metal;

struct Sub { int x0, y0, x1, y1; };
// how an input is read: conv 0 as it is, 1 sRGB to linear, 2 linear to
// sRGB; alpha 1 for SourceAlpha, its colour dropped
struct In { int conv; int alpha; };

static inline bool inside(int2 p, Sub s) {
  return p.x >= s.x0 && p.x < s.x1 && p.y >= s.y0 && p.y < s.y1;
}
static inline float lin1(float c) {
  return c <= 0.04045f ? c / 12.92f : pow((c + 0.055f) / 1.055f, 2.4f);
}
static inline float srgb1(float c) {
  return c <= 0.0031308f ? c * 12.92f : 1.055f * pow(c, 1.0f / 2.4f) - 0.055f;
}
static inline float4 convert(float4 v, int mode) {
  if (mode == 0) return v;
  float a = v.a;
  if (!(a > 0.0f)) return float4(0.0f);
  float3 c = v.rgb / a;
  if (mode == 1) c = float3(lin1(c.r), lin1(c.g), lin1(c.b));
  else c = float3(srgb1(c.r), srgb1(c.g), srgb1(c.b));
  return float4(c * a, a);
}
static inline float4 fetch(texture2d<float, access::read> t, int2 p, In i) {
  float4 v = t.read(uint2(p));
  if (i.alpha != 0) v = float4(0.0f, 0.0f, 0.0f, v.a);
  return convert(v, i.conv);
}
static inline float unit(float v) { return clamp(v, 0.0f, 1.0f); }
// x to the power y, 0 to the 0 being 1 as JavaScript's Math.pow has it
static inline float power(float x, float y) {
  return y == 0.0f ? 1.0f : pow(x, y);
}
#define BOUNDS                                                    \
  if (gid.x >= out.get_width() || gid.y >= out.get_height()) return; \
  int2 p = int2(gid);
#define W int(out.get_width())
#define H int(out.get_height())
#define inRegion(q) ((q).x >= 0 && (q).x < W && (q).y >= 0 && (q).y < H)

struct FloodArgs { Sub sub; float c[4]; };
kernel void k_flood(texture2d<float, access::write> out [[texture(0)]],
                    constant FloodArgs& A [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  out.write(inside(p, A.sub) ? float4(A.c[0], A.c[1], A.c[2], A.c[3]) : float4(0.0f), gid);
}

struct CopyArgs { Sub sub; In i0; };
kernel void k_copy(texture2d<float, access::write> out [[texture(0)]],
                   texture2d<float, access::read> in0 [[texture(1)]],
                   constant CopyArgs& A [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  out.write(inside(p, A.sub) ? fetch(in0, p, A.i0) : float4(0.0f), gid);
}

struct OffsetArgs { Sub sub; In i0; int dx, dy; };
kernel void k_offset(texture2d<float, access::write> out [[texture(0)]],
                     texture2d<float, access::read> in0 [[texture(1)]],
                     constant OffsetArgs& A [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  int2 q = p - int2(A.dx, A.dy);
  out.write(inside(p, A.sub) && inRegion(q) ? fetch(in0, q, A.i0) : float4(0.0f), gid);
}

// one pass of a blur along a row (axis 0) or a column (1) of the subregion,
// what is past its ends nothing: a box of [lo, hi] (mode 0) or a Gaussian of
// `reach` each way with `w`'s weights (mode 1). Outside the subregion the
// input as it is where `keep`, else nothing.
struct BlurArgs { Sub sub; In i0; int axis, mode, lo, hi, reach, keep; };
kernel void k_blur(texture2d<float, access::write> out [[texture(0)]],
                   texture2d<float, access::read> in0 [[texture(1)]],
                   constant BlurArgs& A [[buffer(0)]],
                   constant float* w [[buffer(1)]],
                   uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) {
    out.write(A.keep != 0 ? fetch(in0, p, A.i0) : float4(0.0f), gid);
    return;
  }
  bool across = A.axis == 0;
  int i = across ? p.x - A.sub.x0 : p.y - A.sub.y0;
  int len = across ? A.sub.x1 - A.sub.x0 : A.sub.y1 - A.sub.y0;
  float4 sum = float4(0.0f);
  if (A.mode == 0) {
    int lo = max(0, i + A.lo);
    int hi = min(len - 1, i + A.hi);
    for (int k = lo; k <= hi; k++) {
      int2 q = across ? int2(A.sub.x0 + k, p.y) : int2(p.x, A.sub.y0 + k);
      sum += fetch(in0, q, A.i0);
    }
    sum /= float(A.hi - A.lo + 1);
  } else {
    int lo = max(0, i - A.reach);
    int hi = min(len - 1, i + A.reach);
    for (int k = lo; k <= hi; k++) {
      int2 q = across ? int2(A.sub.x0 + k, p.y) : int2(p.x, A.sub.y0 + k);
      sum += fetch(in0, q, A.i0) * w[k - i + A.reach];
    }
  }
  out.write(sum, gid);
}

// feDropShadow: the input's alpha in the shadow's colour, over all of the
// region, and then that blurred (k_blur, keep) cast under the input
struct SeedArgs { In i0; float c[4]; };
kernel void k_shadow_seed(texture2d<float, access::write> out [[texture(0)]],
                          texture2d<float, access::read> in0 [[texture(1)]],
                          constant SeedArgs& A [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  float a = fetch(in0, p, A.i0).a * A.c[3];
  out.write(float4(A.c[0] * a, A.c[1] * a, A.c[2] * a, a), gid);
}
struct ShadowArgs { Sub sub; In i0; int dx, dy; };
kernel void k_shadow_cast(texture2d<float, access::write> out [[texture(0)]],
                          texture2d<float, access::read> in0 [[texture(1)]],
                          texture2d<float, access::read> shadow [[texture(2)]],
                          constant ShadowArgs& A [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  int2 q = p - int2(A.dx, A.dy);
  float4 m = inRegion(q) ? shadow.read(uint2(q)) : float4(0.0f);
  float4 s = fetch(in0, p, A.i0);
  out.write(s + m * (1.0f - s.a), gid);
}

struct MatrixArgs { Sub sub; In i0; float m[20]; };
kernel void k_colormatrix(texture2d<float, access::write> out [[texture(0)]],
                          texture2d<float, access::read> in0 [[texture(1)]],
                          constant MatrixArgs& A [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  float4 s = fetch(in0, p, A.i0);
  float a = s.a;
  float r = a > 0.0f ? s.r / a : 0.0f;
  float g = a > 0.0f ? s.g / a : 0.0f;
  float b = a > 0.0f ? s.b / a : 0.0f;
  constant float* m = A.m;
  float r1 = unit(m[0] * r + m[1] * g + m[2] * b + m[3] * a + m[4]);
  float g1 = unit(m[5] * r + m[6] * g + m[7] * b + m[8] * a + m[9]);
  float b1 = unit(m[10] * r + m[11] * g + m[12] * b + m[13] * a + m[14]);
  float a1 = unit(m[15] * r + m[16] * g + m[17] * b + m[18] * a + m[19]);
  out.write(float4(r1 * a1, g1 * a1, b1 * a1, a1), gid);
}

// a channel's function: type 0 none, 1 table, 2 discrete, 3 linear, 4 gamma;
// a table's values at `off` in `t`, `n` of them
struct TransferArgs { Sub sub; In i0; int type[4]; int off[4]; int n[4];
                      float p0[4]; float p1[4]; float p2[4]; };
static inline float transfer(constant TransferArgs& A, constant float* t, int ch, float c) {
  int n = A.n[ch];
  constant float* v = t + A.off[ch];
  switch (A.type[ch]) {
    case 1: {
      int m = n - 1;
      if (m == 0) return v[0];
      int k = min(m - 1, int(floor(c * float(m))));
      return v[k] + (c * float(m) - float(k)) * (v[k + 1] - v[k]);
    }
    case 2: return v[min(n - 1, int(floor(c * float(n))))];
    case 3: return A.p0[ch] * c + A.p1[ch];
    case 4: return A.p0[ch] * power(c, A.p1[ch]) + A.p2[ch];
  }
  return c;
}
kernel void k_transfer(texture2d<float, access::write> out [[texture(0)]],
                       texture2d<float, access::read> in0 [[texture(1)]],
                       constant TransferArgs& A [[buffer(0)]],
                       constant float* t [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  float4 s = fetch(in0, p, A.i0);
  float a = s.a;
  float r = a > 0.0f ? s.r / a : 0.0f;
  float g = a > 0.0f ? s.g / a : 0.0f;
  float b = a > 0.0f ? s.b / a : 0.0f;
  float a1 = a;
  if (A.type[0] != 0) r = unit(transfer(A, t, 0, r));
  if (A.type[1] != 0) g = unit(transfer(A, t, 1, g));
  if (A.type[2] != 0) b = unit(transfer(A, t, 2, b));
  if (A.type[3] != 0) a1 = unit(transfer(A, t, 3, a));
  out.write(float4(r * a1, g * a1, b * a1, a1), gid);
}

// op 0 over, 1 in, 2 out, 3 atop, 4 xor, 5 lighter, 6 arithmetic
struct CompositeArgs { Sub sub; In i0; In i1; int op; float k[4]; };
kernel void k_composite(texture2d<float, access::write> out [[texture(0)]],
                        texture2d<float, access::read> in0 [[texture(1)]],
                        texture2d<float, access::read> in1 [[texture(2)]],
                        constant CompositeArgs& A [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  float4 a = fetch(in0, p, A.i0);
  float4 b = fetch(in1, p, A.i1);
  float4 o;
  if (A.op == 6) {
    o = clamp(A.k[0] * a * b + A.k[1] * a + A.k[2] * b + A.k[3], 0.0f, 1.0f);
    o.rgb = min(o.rgb, float3(o.a));
  } else {
    float fa0 = 1, faB = 0, fb0 = 1, fbA = -1;
    switch (A.op) {
      case 1: fa0 = 0; faB = 1; fb0 = 0; fbA = 0; break;
      case 2: fa0 = 1; faB = -1; fb0 = 0; fbA = 0; break;
      case 3: fa0 = 0; faB = 1; fb0 = 1; fbA = -1; break;
      case 4: fa0 = 1; faB = -1; fb0 = 1; fbA = -1; break;
      case 5: fa0 = 1; faB = 0; fb0 = 1; fbA = 0; break;
    }
    float fa = fa0 + faB * b.a;
    float fb = fb0 + fbA * a.a;
    o = min(float4(1.0f), a * fa + b * fb);
  }
  out.write(o, gid);
}

static inline float lum(float3 c) { return 0.3f * c.r + 0.59f * c.g + 0.11f * c.b; }
static inline float3 clipColour(float3 c) {
  float l = lum(c);
  float lo = min(c.r, min(c.g, c.b));
  float hi = max(c.r, max(c.g, c.b));
  if (lo < 0.0f) c = l + (c - l) * l / (l - lo);
  if (hi > 1.0f) c = l + (c - l) * (1.0f - l) / (hi - l);
  return c;
}
static inline float3 setLum(float3 c, float l) { return clipColour(c + (l - lum(c))); }
static inline float sat(float3 c) { return max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b)); }
static inline float3 setSat(float3 c, float s) {
  // the channels' order, lowest first, ties kept in channel order as a
  // stable sort keeps them
  int lo = 0, mid = 1, hi = 2;
  float v[3] = {c.r, c.g, c.b};
  if (v[mid] < v[lo]) { int t = lo; lo = mid; mid = t; }
  if (v[hi] < v[mid]) { int t = mid; mid = hi; hi = t; }
  if (v[mid] < v[lo]) { int t = lo; lo = mid; mid = t; }
  float o[3] = {0.0f, 0.0f, 0.0f};
  if (v[hi] > v[lo]) {
    o[mid] = (v[mid] - v[lo]) * s / (v[hi] - v[lo]);
    o[hi] = s;
  }
  o[lo] = 0.0f;
  return float3(o[0], o[1], o[2]);
}
static inline float hardLight(float cs, float cb) {
  return cs <= 0.5f ? cb * 2.0f * cs : cb + (2.0f * cs - 1.0f) - cb * (2.0f * cs - 1.0f);
}
static inline float blend1(int mode, float cs, float cb) {
  switch (mode) {
    case 1: return cs * cb;
    case 2: return cs + cb - cs * cb;
    case 3: return hardLight(cb, cs);
    case 4: return min(cs, cb);
    case 5: return max(cs, cb);
    case 6: return cb == 0.0f ? 0.0f : cs == 1.0f ? 1.0f : min(1.0f, cb / (1.0f - cs));
    case 7: return cb == 1.0f ? 1.0f : cs == 0.0f ? 0.0f : 1.0f - min(1.0f, (1.0f - cb) / cs);
    case 8: return hardLight(cs, cb);
    case 9: {
      if (cs <= 0.5f) return cb - (1.0f - 2.0f * cs) * cb * (1.0f - cb);
      float d = cb <= 0.25f ? ((16.0f * cb - 12.0f) * cb + 4.0f) * cb : sqrt(cb);
      return cb + (2.0f * cs - 1.0f) * (d - cb);
    }
    case 10: return abs(cs - cb);
    case 11: return cs + cb - 2.0f * cs * cb;
  }
  return cs;
}
// mode 0 normal, 1 multiply … 11 exclusion as blend1, 12 hue, 13 saturation,
// 14 color, 15 luminosity
struct BlendArgs { Sub sub; In i0; In i1; int mode; };
kernel void k_blend(texture2d<float, access::write> out [[texture(0)]],
                    texture2d<float, access::read> in0 [[texture(1)]],
                    texture2d<float, access::read> in1 [[texture(2)]],
                    constant BlendArgs& A [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  float4 a = fetch(in0, p, A.i0);
  float4 b = fetch(in1, p, A.i1);
  float as = a.a, ab = b.a;
  float ao = as + ab - as * ab;
  float3 cs = as > 0.0f ? a.rgb / as : float3(0.0f);
  float3 cb = ab > 0.0f ? b.rgb / ab : float3(0.0f);
  float3 mixed;
  switch (A.mode) {
    case 12: mixed = setLum(setSat(cs, sat(cb)), lum(cb)); break;
    case 13: mixed = setLum(setSat(cb, sat(cs)), lum(cb)); break;
    case 14: mixed = setLum(cs, lum(cb)); break;
    case 15: mixed = setLum(cb, lum(cs)); break;
    default:
      mixed = float3(blend1(A.mode, cs.r, cb.r), blend1(A.mode, cs.g, cb.g),
                     blend1(A.mode, cs.b, cb.b));
  }
  float3 blended = (1.0f - ab) * cs + ab * mixed;
  out.write(float4(as * blended + ab * cb * (1.0f - as), ao), gid);
}

// feMerge, a layer at a time: the layer over what is merged so far
struct MergeArgs { Sub sub; In i0; int first; };
kernel void k_merge(texture2d<float, access::write> out [[texture(0)]],
                    texture2d<float, access::read> layer [[texture(1)]],
                    texture2d<float, access::read> acc [[texture(2)]],
                    constant MergeArgs& A [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  float4 d = fetch(layer, p, A.i0);
  float4 so = A.first != 0 ? float4(0.0f) : acc.read(gid);
  out.write(d + so * (1.0f - d.a), gid);
}

struct TileArgs { Sub sub; In i0; int fx, fy, fw, fh; };
kernel void k_tile(texture2d<float, access::write> out [[texture(0)]],
                   texture2d<float, access::read> in0 [[texture(1)]],
                   constant TileArgs& A [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub) || A.fw <= 0 || A.fh <= 0) { out.write(float4(0.0f), gid); return; }
  int2 q = int2(A.fx + (((p.x - A.fx) % A.fw) + A.fw) % A.fw,
                A.fy + (((p.y - A.fy) % A.fh) + A.fh) % A.fh);
  out.write(inRegion(q) ? fetch(in0, q, A.i0) : float4(0.0f), gid);
}

// one pass of feMorphology along a row (axis 0) or a column, what is past
// the region nothing
struct MorphArgs { Sub sub; In i0; int axis, r, dilate; };
kernel void k_morph(texture2d<float, access::write> out [[texture(0)]],
                    texture2d<float, access::read> in0 [[texture(1)]],
                    constant MorphArgs& A [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  bool dilate = A.dilate != 0;
  float4 best = float4(dilate ? 0.0f : 1.0f);
  for (int k = -A.r; k <= A.r; k++) {
    int2 q = A.axis == 0 ? int2(p.x + k, p.y) : int2(p.x, p.y + k);
    float4 v = inRegion(q) ? fetch(in0, q, A.i0) : float4(0.0f);
    best = dilate ? max(best, v) : min(best, v);
  }
  out.write(best, gid);
}

// feDisplacementMap: `in` (texture 1) read in its own space, the map
// (texture 2) in the primitive's
struct DisplaceArgs { Sub sub; In i0; In i1; float sx, sy; int xc, yc; };
kernel void k_displace(texture2d<float, access::write> out [[texture(0)]],
                       texture2d<float, access::read> in0 [[texture(1)]],
                       texture2d<float, access::read> map [[texture(2)]],
                       constant DisplaceArgs& A [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  float4 m = fetch(map, p, A.i1);
  float a = m.a;
  float4 straight = a > 0.0f ? float4(m.rgb / a, a) : float4(0.0f, 0.0f, 0.0f, a);
  float dx = A.sx * (straight[A.xc] - 0.5f);
  float dy = A.sy * (straight[A.yc] - 0.5f);
  int2 q = int2(int(floor(float(p.x) + dx + 0.5f)), int(floor(float(p.y) + dy + 0.5f)));
  out.write(inRegion(q) ? fetch(in0, q, A.i0) : float4(0.0f), gid);
}

// edge 0 duplicate, 1 wrap, 2 none: the subregion's edge (9.12)
struct ConvolveArgs { Sub sub; In i0; int ox, oy, tx, ty, edge, preserve; float divisor, bias; };
static inline float4 convolveAt(texture2d<float, access::read> t, constant ConvolveArgs& A,
                                int2 q, thread bool& none) {
  Sub s = A.sub;
  none = false;
  if (!inside(q, s)) {
    if (A.edge == 2) { none = true; return float4(0.0f); }
    if (A.edge == 1) {
      int w = s.x1 - s.x0, h = s.y1 - s.y0;
      q = int2(s.x0 + (((q.x - s.x0) % w) + w) % w, s.y0 + (((q.y - s.y0) % h) + h) % h);
    } else {
      q = clamp(q, int2(s.x0, s.y0), int2(s.x1 - 1, s.y1 - 1));
    }
  }
  return fetch(t, q, A.i0);
}
kernel void k_convolve(texture2d<float, access::write> out [[texture(0)]],
                       texture2d<float, access::read> in0 [[texture(1)]],
                       constant ConvolveArgs& A [[buffer(0)]],
                       constant float* kern [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  float alpha = fetch(in0, p, A.i0).a;
  float4 sums = float4(0.0f);
  for (int j = 0; j < A.oy; j++) {
    for (int k = 0; k < A.ox; k++) {
      float weight = kern[(A.oy - 1 - j) * A.ox + (A.ox - 1 - k)];
      bool none;
      float4 v = convolveAt(in0, A, int2(p.x - A.tx + k, p.y - A.ty + j), none);
      if (A.preserve != 0) {
        float a = v.a;
        sums.rgb += (a > 0.0f ? v.rgb / a : float3(0.0f)) * weight;
      } else {
        sums += v * weight;
      }
    }
  }
  float4 o;
  if (A.preserve != 0) {
    o = float4(clamp(sums.rgb / A.divisor + A.bias, 0.0f, 1.0f) * alpha, alpha);
  } else {
    float a = unit(sums.a / A.divisor + A.bias);
    o = float4(min(float3(a), clamp(sums.rgb / A.divisor + A.bias, 0.0f, 1.0f)), a);
  }
  out.write(o, gid);
}

// feDiffuseLighting and feSpecularLighting. kind 0 none, 1 distant (l, a
// unit vector toward the light), 2 point and 3 spot (l, the light's
// position in region pixels, d the unit vector it points along)
struct LightArgs { Sub sub; In i0; int specular, kind; float c[3];
                   float ss, kd, ks, exp; float l[3]; float d[3];
                   float cosCone, spotExp; };
kernel void k_lighting(texture2d<float, access::write> out [[texture(0)]],
                       texture2d<float, access::read> in0 [[texture(1)]],
                       constant LightArgs& A [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  if (A.kind == 0) {
    out.write(A.specular != 0 ? float4(0.0f) : float4(0.0f, 0.0f, 0.0f, 1.0f), gid);
    return;
  }
  int w1 = W - 1, h1 = H - 1;
  #define AT(dx, dy) in0.read(uint2(clamp(p.x + (dx), 0, w1), clamp(p.y + (dy), 0, h1))).a
  float ss = A.ss;
  // Sobel, as 9.14's table has it at the edges (clamped neighbours)
  float nx = -ss * 0.25f * (AT(1, -1) + 2.0f * AT(1, 0) + AT(1, 1) -
                            AT(-1, -1) - 2.0f * AT(-1, 0) - AT(-1, 1));
  float ny = -ss * 0.25f * (AT(-1, 1) + 2.0f * AT(0, 1) + AT(1, 1) -
                            AT(-1, -1) - 2.0f * AT(0, -1) - AT(1, -1));
  float z = ss * AT(0, 0);
  #undef AT
  float nlen = sqrt(nx * nx + ny * ny + 1.0f);
  float3 N = float3(nx, ny, 1.0f) / nlen;
  float3 L = float3(A.l[0], A.l[1], A.l[2]);
  float3 colour = float3(A.c[0], A.c[1], A.c[2]);
  float3 lc = colour;
  if (A.kind != 1) {
    float3 v = float3(A.l[0] - (float(p.x) + 0.5f), A.l[1] - (float(p.y) + 0.5f), A.l[2] - z);
    float len = length(v);
    if (!(len > 0.0f)) len = 1.0f;
    L = v / len;
    if (A.kind == 3) {
      float minus = -dot(L, float3(A.d[0], A.d[1], A.d[2]));
      if (minus < A.cosCone || minus <= 0.0f) lc = float3(0.0f);
      else lc = colour * power(minus, A.spotExp);
    }
  }
  float4 o;
  if (A.specular != 0) {
    float3 Hv = float3(L.x, L.y, L.z + 1.0f);
    float hl = length(Hv);
    if (!(hl > 0.0f)) hl = 1.0f;
    float nh = dot(N, Hv) / hl;
    float k = A.ks * power(max(0.0f, nh), A.exp);
    float3 c = clamp(k * lc, 0.0f, 1.0f);
    o = float4(c, max(c.r, max(c.g, c.b)));
  } else {
    float k = A.kd * max(0.0f, dot(N, L));
    o = float4(clamp(k * lc, 0.0f, 1.0f), 1.0f);
  }
  out.write(o, gid);
}

// feTurbulence, Filter Effects 1, 9.21's reference code with its lattice
// handed in: `sel` 514 entries, `grad` channel ch's gradient for b at
// (ch * 514 + b) * 2. m is region pixels to user units, its translation
// already brought within the noise's period. Where the reference adds
// PerlinN (4096) and truncates, this floors: the same lattice cell and
// fraction for every point past -4096 cells, without the float32 bits the
// addition costs.
struct TurbulenceArgs { Sub sub; float m[6]; float bx, by; int octaves, fractal; };
kernel void k_turbulence(texture2d<float, access::write> out [[texture(0)]],
                         constant TurbulenceArgs& A [[buffer(0)]],
                         constant int* sel [[buffer(1)]],
                         constant float* grad [[buffer(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
  BOUNDS
  if (!inside(p, A.sub)) { out.write(float4(0.0f), gid); return; }
  float px = float(p.x) + 0.5f;
  float py = float(p.y) + 0.5f;
  float ux = A.m[0] * px + A.m[2] * py + A.m[4];
  float uy = A.m[1] * px + A.m[3] * py + A.m[5];
  float4 s = float4(0.0f);
  float fx = A.bx, fy = A.by, ratio = 1.0f;
  bool fractal = A.fractal != 0;
  for (int o = 0; o < A.octaves; o++) {
    float t = ux * fx;
    float f = floor(t);
    int bx0 = int(f) & 255;
    int bx1 = (bx0 + 1) & 255;
    float rx0 = t - f;
    float rx1 = rx0 - 1.0f;
    t = uy * fy;
    f = floor(t);
    int by0 = int(f) & 255;
    int by1 = (by0 + 1) & 255;
    float ry0 = t - f;
    float ry1 = ry0 - 1.0f;
    int i = sel[bx0];
    int j = sel[bx1];
    int q00 = sel[i + by0] * 2;
    int q10 = sel[j + by0] * 2;
    int q01 = sel[i + by1] * 2;
    int q11 = sel[j + by1] * 2;
    float sx = rx0 * rx0 * (3.0f - 2.0f * rx0);
    float sy = ry0 * ry0 * (3.0f - 2.0f * ry0);
    for (int ch = 0; ch < 4; ch++) {
      constant float* g = grad + ch * 1028;
      float u = rx0 * g[q00] + ry0 * g[q00 + 1];
      float v = rx1 * g[q10] + ry0 * g[q10 + 1];
      float a = u + sx * (v - u);
      u = rx0 * g[q01] + ry1 * g[q01 + 1];
      v = rx1 * g[q11] + ry1 * g[q11 + 1];
      float b = u + sx * (v - u);
      float n = a + sy * (b - a);
      s[ch] += (fractal ? n : abs(n)) / ratio;
    }
    fx *= 2.0f;
    fy *= 2.0f;
    ratio *= 2.0f;
  }
  float4 c = clamp(fractal ? (s + 1.0f) / 2.0f : s, 0.0f, 1.0f);
  out.write(float4(c.rgb * c.a, c.a), gid);
}

// the last result, sRGB and premultiplied, as host-order BGRA bytes
struct FinalArgs { In i0; int width, height, stride; };
kernel void k_final(texture2d<float, access::read> in0 [[texture(1)]],
                    constant FinalArgs& A [[buffer(0)]],
                    device uchar4* out [[buffer(1)]],
                    uint2 gid [[thread_position_in_grid]]) {
  if (int(gid.x) >= A.width || int(gid.y) >= A.height) return;
  float4 v = clamp(fetch(in0, int2(gid), A.i0), 0.0f, 1.0f);
  v.rgb = min(v.rgb, float3(v.a));
  uint4 b = uint4(round(v * 255.0f));
  out[gid.y * uint(A.stride) + gid.x] = uchar4(b.b, b.g, b.r, b.a);
}
)METAL";

// The argument structs, as the shaders have them.
struct Sub { int32_t x0, y0, x1, y1; };
struct In { int32_t conv, alpha; };
struct FloodArgs { Sub sub; float c[4]; };
struct CopyArgs { Sub sub; In i0; };
struct OffsetArgs { Sub sub; In i0; int32_t dx, dy; };
struct BlurArgs { Sub sub; In i0; int32_t axis, mode, lo, hi, reach, keep; };
struct SeedArgs { In i0; float c[4]; };
struct ShadowArgs { Sub sub; In i0; int32_t dx, dy; };
struct MatrixArgs { Sub sub; In i0; float m[20]; };
struct TransferArgs { Sub sub; In i0; int32_t type[4]; int32_t off[4]; int32_t n[4];
                      float p0[4]; float p1[4]; float p2[4]; };
struct CompositeArgs { Sub sub; In i0; In i1; int32_t op; float k[4]; };
struct BlendArgs { Sub sub; In i0; In i1; int32_t mode; };
struct MergeArgs { Sub sub; In i0; int32_t first; };
struct TileArgs { Sub sub; In i0; int32_t fx, fy, fw, fh; };
struct MorphArgs { Sub sub; In i0; int32_t axis, r, dilate; };
struct DisplaceArgs { Sub sub; In i0; In i1; float sx, sy; int32_t xc, yc; };
struct ConvolveArgs { Sub sub; In i0; int32_t ox, oy, tx, ty, edge, preserve; float divisor, bias; };
struct LightArgs { Sub sub; In i0; int32_t specular, kind; float c[3];
                   float ss, kd, ks, exp; float l[3]; float d[3];
                   float cosCone, spotExp; };
struct TurbulenceArgs { Sub sub; float m[6]; float bx, by; int32_t octaves, fractal; };
struct FinalArgs { In i0; int32_t width, height, stride; };

enum Pipe {
  P_FLOOD, P_COPY, P_OFFSET, P_BLUR, P_SEED, P_CAST, P_MATRIX, P_TRANSFER,
  P_COMPOSITE, P_BLEND, P_MERGE, P_TILE, P_MORPH, P_DISPLACE, P_CONVOLVE,
  P_LIGHTING, P_TURBULENCE, P_FINAL, P_COUNT
};
const char* kPipeNames[P_COUNT] = {
  "k_flood", "k_copy", "k_offset", "k_blur", "k_shadow_seed", "k_shadow_cast",
  "k_colormatrix", "k_transfer", "k_composite", "k_blend", "k_merge", "k_tile",
  "k_morph", "k_displace", "k_convolve", "k_lighting", "k_turbulence", "k_final",
};

// ---------------------------------------------------------------------------
// The primitives, as the graph names them.

enum Kind {
  K_FLOOD, K_OFFSET, K_BLUR, K_DROPSHADOW, K_COLORMATRIX, K_TRANSFER,
  K_COMPOSITE, K_BLEND, K_MERGE, K_TILE, K_MORPHOLOGY, K_DISPLACE,
  K_CONVOLVE, K_DIFFUSE, K_SPECULAR, K_TURBULENCE, K_IMAGE, K_COUNT
};
const char* kKindNames[K_COUNT] = {
  "feflood", "feoffset", "fegaussianblur", "fedropshadow", "fecolormatrix",
  "fecomponenttransfer", "fecomposite", "feblend", "femerge", "fetile",
  "femorphology", "fedisplacementmap", "feconvolvematrix",
  "fediffuselighting", "fespecularlighting", "feturbulence", "feimage",
};
// how many inputs each reads: -1 any number (feMerge's nodes)
const int kKindInputs[K_COUNT] = {0, 1, 1, 1, 1, 1, 2, 2, -1, 1, 1, 2, 1, 1, 1, 0, 0};

const int kSourceGraphic = -1;
const int kSourceAlpha = -2;
const int kGradients = 514;  // BSize + BSize + 2
// the most a texture side may be: every Mac GPU since macOS 11 has 16384
const long kMostSide = 16384;
// the most taps a morphology or convolution pass may take per pixel, past
// which the JavaScript path is left to it
const double kMostRadius = 1024;
const size_t kMostKernel = 1024;

struct Transfer {
  int type = 0;  // 0 none, 1 table, 2 discrete, 3 linear, 4 gamma
  std::vector<float> values;
  float p0 = 0, p1 = 0, p2 = 0;
};

struct Light {
  int kind = 0;  // 0 none, 1 distant, 2 point, 3 spot
  double azimuth = 0, elevation = 0;
  double x = 0, y = 0, z = 0, px = 0, py = 0, pz = 0;
  double exponent = 1;
  bool hasCone = false;
  double cone = 90;
};

struct Node {
  Kind kind;
  std::vector<int> inputs;  // a result's index, kSourceGraphic, kSourceAlpha
  Sub sub;                  // clipped to the region
  bool linear = true;
  // the numbers each kind takes
  double rgba[4] = {0, 0, 0, 0};  // premultiplied sRGB
  double dx = 0, dy = 0, sdx = 0, sdy = 0;
  float matrix[20] = {0};
  Transfer funcs[4];
  int op = 0;
  float k[4] = {0, 0, 0, 0};
  int mode = 0;
  double rx = 0, ry = 0;
  bool dilate = false;
  double scaleX = 0, scaleY = 0;
  int xc = 3, yc = 3;
  int ox = 3, oy = 3, tx = 1, ty = 1, edge = 0;
  bool preserveAlpha = false;
  double divisor = 1, bias = 0;
  std::vector<float> kernel;
  double surfaceScale = 1, kd = 1, ks = 1, exp = 1;
  Light light;
  double bx = 0, by = 0;
  int octaves = 1;
  bool fractal = false;
  std::vector<int32_t> sel;
  std::vector<float> grad;
  int image = 0;
};

struct Graph {
  long width = 0, height = 0;
  // RGBA32F planes where the graph asks for 'float', RGBA16F otherwise
  bool wide = false;
  double matrix[6] = {1, 0, 0, 1, 0, 0};
  std::vector<Node> nodes;
};

// ---------------------------------------------------------------------------
// Reading the graph. Each reader answers false where a value is one this
// does not take, and the whole graph is then the JavaScript path's.

bool NumberOf(Napi::Value v, double* out) {
  if (!v.IsNumber()) return false;
  double d = v.As<Napi::Number>().DoubleValue();
  if (!std::isfinite(d)) return false;
  *out = d;
  return true;
}

// a number param, `fallback` where it is absent; false where it is there and
// not a finite number
bool Param(Napi::Object o, const char* key, double fallback, double* out) {
  Napi::Value v = o.Get(key);
  if (v.IsUndefined() || v.IsNull()) {
    *out = fallback;
    return true;
  }
  if (v.IsBoolean()) {
    *out = v.As<Napi::Boolean>().Value() ? 1 : 0;
    return true;
  }
  return NumberOf(v, out);
}

bool BoolParam(Napi::Object o, const char* key, bool fallback) {
  Napi::Value v = o.Get(key);
  if (v.IsUndefined() || v.IsNull()) return fallback;
  return v.ToBoolean().Value();
}

std::string StringParam(Napi::Object o, const char* key, const char* fallback) {
  Napi::Value v = o.Get(key);
  if (!v.IsString()) return fallback;
  return v.As<Napi::String>().Utf8Value();
}

// an array or a typed array of finite numbers
bool Numbers(Napi::Value v, std::vector<double>* out, size_t most = 1 << 20) {
  if (!v.IsObject()) return false;
  Napi::Object a = v.As<Napi::Object>();
  Napi::Value len = a.Get("length");
  if (!len.IsNumber()) return false;
  double n = len.As<Napi::Number>().DoubleValue();
  if (!(n >= 0) || n > (double)most) return false;
  out->resize((size_t)n);
  for (uint32_t i = 0; i < (uint32_t)n; i++) {
    if (!NumberOf(a.Get(i), &(*out)[i])) return false;
  }
  return true;
}

bool Colour(Napi::Object o, const char* key, double* rgba) {
  std::vector<double> v;
  if (!Numbers(o.Get(key), &v) || v.size() != 4) return false;
  for (int i = 0; i < 4; i++) rgba[i] = std::min(1.0, std::max(0.0, v[i]));
  return true;
}

bool ReadTransfer(Napi::Value v, Transfer* t) {
  t->type = 0;
  if (v.IsUndefined() || v.IsNull()) return true;
  if (!v.IsObject()) return false;
  Napi::Object o = v.As<Napi::Object>();
  std::string type = StringParam(o, "type", "");
  std::vector<double> values;
  if (type == "table" || type == "discrete") {
    Napi::Value tv = o.Get("tableValues");
    if (tv.IsUndefined()) tv = o.Get("values");
    if (!Numbers(tv, &values, 4096)) return false;
    // no values is no function, as runFilter's transferOf has it
    if (values.empty()) return true;
    t->type = type == "table" ? 1 : 2;
    t->values.assign(values.begin(), values.end());
    return true;
  }
  double a, b, c;
  if (type == "linear") {
    if (!Param(o, "slope", 1, &a) || !Param(o, "intercept", 0, &b)) return false;
    t->type = 3;
    t->p0 = (float)a;
    t->p1 = (float)b;
    return true;
  }
  if (type == "gamma") {
    if (!Param(o, "amplitude", 1, &a) || !Param(o, "exponent", 1, &b) ||
        !Param(o, "offset", 0, &c)) {
      return false;
    }
    t->type = 4;
    t->p0 = (float)a;
    t->p1 = (float)b;
    t->p2 = (float)c;
    return true;
  }
  // identity, or a type no function is made of
  return true;
}

bool ReadLight(Napi::Value v, Light* l) {
  if (v.IsUndefined() || v.IsNull()) return true;
  if (!v.IsObject()) return false;
  Napi::Object o = v.As<Napi::Object>();
  std::string kind = StringParam(o, "kind", "none");
  if (kind == "none") l->kind = 0;
  else if (kind == "distant") l->kind = 1;
  else if (kind == "point") l->kind = 2;
  else if (kind == "spot") l->kind = 3;
  else return false;
  if (!Param(o, "azimuth", 0, &l->azimuth) || !Param(o, "elevation", 0, &l->elevation) ||
      !Param(o, "x", 0, &l->x) || !Param(o, "y", 0, &l->y) || !Param(o, "z", 0, &l->z) ||
      !Param(o, "px", 0, &l->px) || !Param(o, "py", 0, &l->py) || !Param(o, "pz", 0, &l->pz) ||
      !Param(o, "exponent", 1, &l->exponent)) {
    return false;
  }
  Napi::Value cone = o.Get("cone");
  if (!cone.IsUndefined() && !cone.IsNull()) {
    if (!NumberOf(cone, &l->cone)) return false;
    l->hasCone = true;
  }
  return true;
}

// The reference code's lattice for a seed (Filter Effects 1, 9.21's
// setup_seed, random and init), for a graph that hands a seed and no
// lattice: runFilter's flatLattice to the bit.
void LatticeOf(double seedIn, std::vector<int32_t>* sel, std::vector<float>* grad) {
  const long BSize = 0x100;
  const long RAND_m = 2147483647, RAND_a = 16807, RAND_q = 127773, RAND_r = 2836;
  auto random = [&](long s) {
    s = RAND_a * (s % RAND_q) - RAND_r * (long)std::floor((double)s / RAND_q);
    if (s <= 0) s += RAND_m;
    return s;
  };
  // Math.round, halves up
  long seed = (long)std::floor(seedIn + 0.5);
  if (seed <= 0) seed = -(seed % (RAND_m - 1)) + 1;
  if (seed > RAND_m - 1) seed = RAND_m - 1;
  std::vector<long> lattice(kGradients);
  std::vector<double> g(4 * kGradients * 2);
  for (int k = 0; k < 4; k++) {
    for (long i = 0; i < BSize; i++) {
      lattice[i] = i;
      for (int j = 0; j < 2; j++) {
        seed = random(seed);
        g[(k * kGradients + i) * 2 + j] =
            (double)((seed % (BSize + BSize)) - BSize) / BSize;
      }
      double* v = &g[(k * kGradients + i) * 2];
      double s = std::sqrt(v[0] * v[0] + v[1] * v[1]);
      v[0] /= s;
      v[1] /= s;
    }
  }
  for (long i = BSize - 1; i > 0; i--) {
    long k = lattice[i];
    seed = random(seed);
    long j = seed % BSize;
    lattice[i] = lattice[j];
    lattice[j] = k;
  }
  for (long i = 0; i < BSize + 2; i++) {
    lattice[BSize + i] = lattice[i];
    for (int k = 0; k < 4; k++) {
      g[(k * kGradients + BSize + i) * 2] = g[(k * kGradients + i) * 2];
      g[(k * kGradients + BSize + i) * 2 + 1] = g[(k * kGradients + i) * 2 + 1];
    }
  }
  sel->assign(lattice.begin(), lattice.end());
  grad->assign(g.begin(), g.end());
}

bool ReadParams(Napi::Object p, Node* n) {
  switch (n->kind) {
    case K_FLOOD:
      return Colour(p, "rgba", n->rgba);
    case K_OFFSET:
      return Param(p, "dx", 0, &n->dx) && Param(p, "dy", 0, &n->dy);
    case K_BLUR:
      return Param(p, "sdx", 0, &n->sdx) && Param(p, "sdy", n->sdx, &n->sdy);
    case K_DROPSHADOW:
      return Colour(p, "rgba", n->rgba) && Param(p, "dx", 0, &n->dx) &&
             Param(p, "dy", 0, &n->dy) && Param(p, "sdx", 0, &n->sdx) &&
             Param(p, "sdy", n->sdx, &n->sdy);
    case K_COLORMATRIX: {
      std::vector<double> m;
      if (!Numbers(p.Get("matrix"), &m) || m.size() != 20) return false;
      for (int i = 0; i < 20; i++) n->matrix[i] = (float)m[i];
      return true;
    }
    case K_TRANSFER: {
      Napi::Value f = p.Get("funcs");
      if (!f.IsObject()) return false;
      Napi::Object fo = f.As<Napi::Object>();
      for (uint32_t i = 0; i < 4; i++) {
        if (!ReadTransfer(fo.Get(i), &n->funcs[i])) return false;
      }
      return true;
    }
    case K_COMPOSITE: {
      std::string op = StringParam(p, "op", "over");
      // an operator it does not know is over, as runFilter's composite reads it
      n->op = op == "in" ? 1 : op == "out" ? 2 : op == "atop" ? 3 : op == "xor" ? 4
            : op == "lighter" ? 5 : op == "arithmetic" ? 6 : 0;
      Napi::Value kv = p.Get("k");
      if (!kv.IsUndefined()) {
        std::vector<double> k;
        if (!Numbers(kv, &k) || k.size() != 4) return false;
        for (int i = 0; i < 4; i++) n->k[i] = (float)k[i];
      }
      return true;
    }
    case K_BLEND: {
      static const char* modes[] = {
        "normal", "multiply", "screen", "overlay", "darken", "lighten",
        "color-dodge", "color-burn", "hard-light", "soft-light", "difference",
        "exclusion", "hue", "saturation", "color", "luminosity",
      };
      std::string mode = StringParam(p, "mode", "normal");
      n->mode = 0;
      for (int i = 0; i < 16; i++) {
        if (mode == modes[i]) n->mode = i;
      }
      return true;
    }
    case K_MERGE:
    case K_TILE:
      return true;
    case K_MORPHOLOGY:
      n->dilate = StringParam(p, "op", "erode") == "dilate";
      return Param(p, "rx", 0, &n->rx) && Param(p, "ry", n->rx, &n->ry) &&
             std::fabs(n->rx) <= kMostRadius && std::fabs(n->ry) <= kMostRadius;
    case K_DISPLACE: {
      double scale;
      if (!Param(p, "scale", 0, &scale) || !Param(p, "scaleX", scale, &n->scaleX) ||
          !Param(p, "scaleY", scale, &n->scaleY)) {
        return false;
      }
      auto channel = [&](const char* key, int* out) {
        Napi::Value v = p.Get(key);
        if (v.IsUndefined() || v.IsNull()) {
          *out = 3;
          return true;
        }
        if (v.IsString()) {
          std::string s = v.As<Napi::String>().Utf8Value();
          size_t at = std::string("RGBA").find(s);
          *out = s.size() == 1 && at != std::string::npos ? (int)at : 3;
          return true;
        }
        double d;
        if (!NumberOf(v, &d) || d != std::floor(d) || d < 0 || d > 3) return false;
        *out = (int)d;
        return true;
      };
      return channel("xc", &n->xc) && channel("yc", &n->yc);
    }
    case K_CONVOLVE: {
      double ox, oy, tx, ty;
      std::vector<double> kernel;
      if (!Param(p, "ox", 3, &ox) || !Param(p, "oy", ox, &oy) ||
          ox != std::floor(ox) || oy != std::floor(oy) || ox < 1 || oy < 1 ||
          ox * oy > (double)kMostKernel) {
        return false;
      }
      if (!Numbers(p.Get("kernel"), &kernel) || kernel.size() != (size_t)(ox * oy)) {
        return false;
      }
      if (!Param(p, "tx", std::floor(ox / 2), &tx) || !Param(p, "ty", std::floor(oy / 2), &ty) ||
          tx != std::floor(tx) || ty != std::floor(ty) || tx < 0 || tx >= ox || ty < 0 ||
          ty >= oy) {
        return false;
      }
      double sum = 0;
      for (double k : kernel) sum += k;
      if (!Param(p, "divisor", sum != 0 ? sum : 1, &n->divisor) ||
          !Param(p, "bias", 0, &n->bias)) {
        return false;
      }
      if (n->divisor == 0) n->divisor = sum != 0 ? sum : 1;
      n->ox = (int)ox;
      n->oy = (int)oy;
      n->tx = (int)tx;
      n->ty = (int)ty;
      n->kernel.assign(kernel.begin(), kernel.end());
      std::string edge = StringParam(p, "edge", "duplicate");
      n->edge = edge == "wrap" ? 1 : edge == "none" ? 2 : 0;
      n->preserveAlpha = BoolParam(p, "preserveAlpha", false);
      return true;
    }
    case K_DIFFUSE:
    case K_SPECULAR:
      return Colour(p, "rgba", n->rgba) && Param(p, "surfaceScale", 1, &n->surfaceScale) &&
             Param(p, "kd", 1, &n->kd) && Param(p, "ks", 1, &n->ks) &&
             Param(p, "exp", 1, &n->exp) && ReadLight(p.Get("light"), &n->light);
    case K_TURBULENCE: {
      double octaves;
      if (!Param(p, "bx", 0, &n->bx) || !Param(p, "by", n->bx, &n->by) ||
          !Param(p, "octaves", 1, &octaves)) {
        return false;
      }
      // a negative frequency is none at all (9.21), as runFilter reads it
      if (n->bx < 0 || n->by < 0) n->bx = n->by = 0;
      // past 24 octaves what one adds is under 2^-24: nothing in 8 bits
      n->octaves = (int)std::max(0.0, std::min(24.0, std::floor(octaves)));
      n->fractal = BoolParam(p, "fractal", false);
      std::vector<double> sel, grad;
      Napi::Value sv = p.Get("sel");
      if (!sv.IsUndefined() && !sv.IsNull()) {
        if (!Numbers(sv, &sel) || sel.size() != (size_t)kGradients ||
            !Numbers(p.Get("grad"), &grad) || grad.size() != (size_t)(4 * kGradients * 2)) {
          return false;
        }
        n->sel.resize(kGradients);
        for (int i = 0; i < kGradients; i++) {
          if (sel[i] != std::floor(sel[i]) || sel[i] < 0 || sel[i] > 255) return false;
          n->sel[i] = (int32_t)sel[i];
        }
        n->grad.assign(grad.begin(), grad.end());
      } else {
        double seed;
        if (!Param(p, "seed", 0, &seed)) return false;
        LatticeOf(seed, &n->sel, &n->grad);
      }
      return true;
    }
    case K_IMAGE: {
      double image;
      if (!Param(p, "image", 0, &image) || image != std::floor(image) || image < 0) {
        return false;
      }
      n->image = (int)image;
      return true;
    }
    default:
      return false;
  }
}

bool ReadGraph(Napi::Value v, Graph* g, size_t images) {
  if (!v.IsObject()) return false;
  Napi::Object o = v.As<Napi::Object>();
  double w, h;
  if (!NumberOf(o.Get("width"), &w) || !NumberOf(o.Get("height"), &h) ||
      w != std::floor(w) || h != std::floor(h) || w < 1 || h < 1 || w > kMostSide ||
      h > kMostSide) {
    return false;
  }
  g->width = (long)w;
  g->height = (long)h;
  std::string precision = StringParam(o, "precision", "half");
  if (precision != "half" && precision != "float") return false;
  g->wide = precision == "float";
  Napi::Value mv = o.Get("matrix");
  if (!mv.IsUndefined()) {
    std::vector<double> m;
    if (!Numbers(mv, &m) || m.size() != 6) return false;
    for (int i = 0; i < 6; i++) g->matrix[i] = m[i];
  }
  Napi::Value pv = o.Get("primitives");
  if (!pv.IsObject()) return false;
  Napi::Object prims = pv.As<Napi::Object>();
  double count;
  if (!NumberOf(prims.Get("length"), &count) || count < 0 || count > 4096) return false;
  for (uint32_t i = 0; i < (uint32_t)count; i++) {
    Napi::Value nv = prims.Get(i);
    if (!nv.IsObject()) return false;
    Napi::Object no = nv.As<Napi::Object>();
    Node n;
    std::string kind = StringParam(no, "kind", "");
    int k = -1;
    for (int j = 0; j < K_COUNT; j++) {
      if (kind == kKindNames[j]) k = j;
    }
    if (k < 0) return false;
    n.kind = (Kind)k;
    n.linear = StringParam(no, "space", "linear") != "srgb";
    // the subregion on whole pixels, as runFilter's clipTo keeps it, and
    // within the region
    std::vector<double> sub;
    Napi::Value sv = no.Get("sub");
    if (sv.IsUndefined()) {
      sub = {0, 0, w, h};
    } else if (!Numbers(sv, &sub) || sub.size() != 4) {
      return false;
    }
    n.sub.x0 = (int32_t)std::max(0.0, std::min(w, std::ceil(sub[0])));
    n.sub.y0 = (int32_t)std::max(0.0, std::min(h, std::ceil(sub[1])));
    n.sub.x1 = (int32_t)std::max(0.0, std::min(w, std::ceil(sub[0] + sub[2])));
    n.sub.y1 = (int32_t)std::max(0.0, std::min(h, std::ceil(sub[1] + sub[3])));
    // inputs: a result before it, a source, or null for the one before (the
    // source graphic for the first)
    std::vector<Napi::Value> refs;
    Napi::Value iv = no.Get("inputs");
    if (iv.IsObject()) {
      Napi::Object io = iv.As<Napi::Object>();
      double len;
      if (!NumberOf(io.Get("length"), &len) || len < 0 || len > 4096) return false;
      for (uint32_t j = 0; j < (uint32_t)len; j++) refs.push_back(io.Get(j));
    } else if (!iv.IsUndefined() && !iv.IsNull()) {
      return false;
    }
    int want = kKindInputs[k];
    size_t take = want < 0 ? refs.size() : (size_t)want;
    for (size_t j = 0; j < take; j++) {
      Napi::Value r = j < refs.size() ? refs[j] : Napi::Value();
      if (r.IsEmpty() || r.IsUndefined() || r.IsNull()) {
        n.inputs.push_back(i == 0 ? kSourceGraphic : (int)i - 1);
      } else if (r.IsNumber()) {
        double d = r.As<Napi::Number>().DoubleValue();
        if (d != std::floor(d) || d < 0 || d >= i) return false;
        n.inputs.push_back((int)d);
      } else if (r.IsString()) {
        std::string s = r.As<Napi::String>().Utf8Value();
        if (s == "SourceGraphic") n.inputs.push_back(kSourceGraphic);
        else if (s == "SourceAlpha") n.inputs.push_back(kSourceAlpha);
        // BackgroundImage, the paints: what a graph may not read
        else return false;
      } else {
        return false;
      }
    }
    Napi::Value params = no.Get("params");
    Napi::Object po = params.IsObject() ? params.As<Napi::Object>() : Napi::Object::New(v.Env());
    if (!ReadParams(po, &n)) return false;
    if (n.kind == K_IMAGE && (size_t)n.image >= images) return false;
    g->nodes.push_back(std::move(n));
  }
  return true;
}

// ---------------------------------------------------------------------------
// The device, the pipelines and the texture pool.

struct GPU {
  id<MTLDevice> device;
  id<MTLCommandQueue> queue;
  id<MTLComputePipelineState> pipes[P_COUNT];
  NSUInteger linearAlign;
  bool unified;
};

GPU* TheGPU() {
  static GPU* gpu = nullptr;
  static std::once_flag once;
  std::call_once(once, [] {
    @autoreleasepool {
      id<MTLDevice> device = MTLCreateSystemDefaultDevice();
      if (!device) return;
      MTLCompileOptions* opts = [MTLCompileOptions new];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
      opts.fastMathEnabled = NO;
#pragma clang diagnostic pop
      NSError* err = nil;
      id<MTLLibrary> lib = [device newLibraryWithSource:@(kShaders) options:opts error:&err];
      if (!lib) {
        NSLog(@"appkit filter graph: shaders did not compile: %@", err);
        return;
      }
      auto* g = new GPU();
      g->device = device;
      g->queue = [device newCommandQueue];
      g->unified = device.hasUnifiedMemory;
      g->linearAlign = [device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatBGRA8Unorm];
      for (int i = 0; i < P_COUNT; i++) {
        id<MTLFunction> fn = [lib newFunctionWithName:@(kPipeNames[i])];
        g->pipes[i] = fn ? [device newComputePipelineStateWithFunction:fn error:&err] : nil;
        if (!g->pipes[i]) {
          NSLog(@"appkit filter graph: no pipeline for %s: %@", kPipeNames[i], err);
          delete g;
          return;
        }
      }
      if (!g->queue) {
        delete g;
        return;
      }
      gpu = g;
    }
  });
  return gpu;
}

// Free plane textures, kept between runs: a scroll runs the same graph at
// the same size every frame. A run takes from here and gives back only once
// its command buffer is done, so two threads never share one in flight.
// What is kept is the newest, of any size, as far as kPoolBytes: a page
// with filters of several sizes — FreeHand's two groups larger than the
// window and its dozens of small ones — made textures of 40MB again at
// almost every run while only the last run's size was kept.
std::mutex gPoolLock;
std::vector<id<MTLTexture>> gPool;  // oldest first
// the output buffer, kept likewise while no image is drawing from it
id<MTLBuffer> gSpareOut;
constexpr size_t kPoolBytes = 384u << 20;
constexpr size_t kPoolMost = 32;

size_t PlaneBytes(id<MTLTexture> t) {
  return (size_t)t.width * t.height * (t.pixelFormat == MTLPixelFormatRGBA32Float ? 16 : 8);
}

id<MTLTexture> NewPlane(GPU* g, long w, long h, MTLPixelFormat format) {
  {
    std::lock_guard<std::mutex> lock(gPoolLock);
    for (size_t i = gPool.size(); i-- > 0;) {
      if ((long)gPool[i].width == w && (long)gPool[i].height == h &&
          gPool[i].pixelFormat == format) {
        id<MTLTexture> t = gPool[i];
        gPool.erase(gPool.begin() + i);
        return t;
      }
    }
  }
  MTLTextureDescriptor* d =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                         width:(NSUInteger)w
                                                        height:(NSUInteger)h
                                                     mipmapped:NO];
  d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
  d.storageMode = MTLStorageModePrivate;
  return [g->device newTextureWithDescriptor:d];
}

void GiveBack(std::vector<id<MTLTexture>>& planes) {
  std::lock_guard<std::mutex> lock(gPoolLock);
  for (auto& t : planes) {
    if (t) gPool.push_back(t);
  }
  planes.clear();
  // the oldest go first, past what is kept
  size_t total = 0;
  for (auto& t : gPool) total += PlaneBytes(t);
  size_t drop = 0;
  while (drop < gPool.size() && (total > kPoolBytes || gPool.size() - drop > kPoolMost)) {
    total -= PlaneBytes(gPool[drop]);
    drop++;
  }
  gPool.erase(gPool.begin(), gPool.begin() + drop);
}

// Turbulences made, kept by everything they are made from: an feTurbulence
// is the same noise at every run of a graph whose numbers for it did not
// change, and FreeHand's runs its filters again at each step of a scroll
// that changes the strokes they displace, the noise and all. Made once,
// in the run's own precision, and taken as an input after; only a run that
// completed adds one. The newest are kept, as far as kNoiseBytes.
struct KeptNoise {
  long W, H;
  MTLPixelFormat format;
  TurbulenceArgs args;
  std::vector<int32_t> sel;
  std::vector<float> grad;
  id<MTLTexture> tex;
};
std::mutex gNoiseLock;
std::vector<KeptNoise> gNoise;  // oldest first
constexpr size_t kNoiseBytes = 192u << 20;
constexpr size_t kNoiseMost = 8;

bool SameNoise(const KeptNoise& k, long W, long H, MTLPixelFormat format,
               const TurbulenceArgs& a, const std::vector<int32_t>& sel,
               const std::vector<float>& grad) {
  return k.W == W && k.H == H && k.format == format &&
         memcmp(&k.args, &a, sizeof a) == 0 && k.sel == sel && k.grad == grad;
}

id<MTLTexture> KeptNoiseFor(long W, long H, MTLPixelFormat format, const TurbulenceArgs& a,
                            const std::vector<int32_t>& sel, const std::vector<float>& grad) {
  std::lock_guard<std::mutex> lock(gNoiseLock);
  for (size_t i = 0; i < gNoise.size(); i++) {
    if (!SameNoise(gNoise[i], W, H, format, a, sel, grad)) continue;
    // the newest last
    KeptNoise k = std::move(gNoise[i]);
    gNoise.erase(gNoise.begin() + i);
    gNoise.push_back(std::move(k));
    return gNoise.back().tex;
  }
  return nil;
}

void KeepNoise(KeptNoise&& made) {
  std::lock_guard<std::mutex> lock(gNoiseLock);
  for (auto& k : gNoise) {
    if (SameNoise(k, made.W, made.H, made.format, made.args, made.sel, made.grad)) return;
  }
  gNoise.push_back(std::move(made));
  size_t total = 0;
  for (auto& k : gNoise) total += PlaneBytes(k.tex);
  size_t drop = 0;
  while (drop < gNoise.size() && (total > kNoiseBytes || gNoise.size() - drop > kNoiseMost)) {
    total -= PlaneBytes(gNoise[drop].tex);
    drop++;
  }
  gNoise.erase(gNoise.begin(), gNoise.begin() + drop);
}

// A surface as a texture to read: the IOSurface under it, a buffer over its
// bitmap where Metal can lie one there, or else a copy. Only its top-left
// w x h is read; a surface smaller than that is copied into one that size,
// what it does not have transparent.
id<MTLTexture> SurfaceTexture(GPU* g, const CALSurfaceView& s, long w, long h,
                              std::vector<id>* keep) {
  bool big = (long)s.width >= w && (long)s.height >= h;
  MTLStorageMode shared = g->unified ? MTLStorageModeShared : MTLStorageModeManaged;
  if (big && s.iosurface && IOSurfaceGetPixelFormat(s.iosurface) == 'BGRA') {
    MTLTextureDescriptor* d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:s.width
                                                          height:s.height
                                                       mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = shared;
    id<MTLTexture> t = [g->device newTextureWithDescriptor:d iosurface:s.iosurface plane:0];
    if (t) return t;
  }
  if (!s.data) return nil;
  if (big && g->unified && !s.iosurface) {
    // a buffer can only begin on a page, and CoreGraphics' bitmaps do not:
    // it begins on the page the bitmap begins in, and the texture at the
    // bitmap's offset into it. The pages either end shares with something
    // else are mapped, being the bitmap's too, and are only read.
    size_t page = vm_page_size;
    uintptr_t start = (uintptr_t)s.data / page * page;
    size_t offset = (uintptr_t)s.data - start;
    size_t len = offset + s.bytesPerRow * s.height;
    size_t rounded = (len + page - 1) / page * page;
    if (offset % g->linearAlign == 0 && s.bytesPerRow % g->linearAlign == 0) {
      id<MTLBuffer> b = [g->device newBufferWithBytesNoCopy:(void*)start
                                                     length:rounded
                                                    options:MTLResourceStorageModeShared
                                                deallocator:nil];
      if (b) {
        MTLTextureDescriptor* d =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:s.width
                                                              height:s.height
                                                           mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModeShared;
        id<MTLTexture> t = [b newTextureWithDescriptor:d offset:offset bytesPerRow:s.bytesPerRow];
        if (t) {
          keep->push_back(b);
          return t;
        }
      }
    }
  }
  MTLTextureDescriptor* d =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                         width:(NSUInteger)w
                                                        height:(NSUInteger)h
                                                     mipmapped:NO];
  d.usage = MTLTextureUsageShaderRead;
  d.storageMode = shared;
  id<MTLTexture> t = [g->device newTextureWithDescriptor:d];
  if (!t) return nil;
  long cw = std::min(w, (long)s.width);
  long ch = std::min(h, (long)s.height);
  if (cw < w || ch < h) {
    std::vector<uint8_t> zero((size_t)w * 4, 0);
    for (long y = 0; y < h; y++) {
      [t replaceRegion:MTLRegionMake2D(0, y, w, 1) mipmapLevel:0 withBytes:zero.data()
           bytesPerRow:w * 4];
    }
  }
  if (s.iosurface) IOSurfaceLock(s.iosurface, kIOSurfaceLockReadOnly, nullptr);
  [t replaceRegion:MTLRegionMake2D(0, 0, cw, ch) mipmapLevel:0 withBytes:s.data
       bytesPerRow:s.bytesPerRow];
  if (s.iosurface) IOSurfaceUnlock(s.iosurface, kIOSurfaceLockReadOnly, nullptr);
  return t;
}

double ToLinear(double c) {
  return c <= 0.04045 ? c / 12.92 : std::pow((c + 0.055) / 1.055, 2.4);
}

// ---------------------------------------------------------------------------
// A run.

// a plane a primitive made or a source: its texture, the space it is in,
// and whether it is the source's alpha alone
struct Plane {
  id<MTLTexture> tex;
  bool linear = false;
  bool alpha = false;
  bool pooled = false;
};

struct Run {
  GPU* g;
  long W, H;
  MTLPixelFormat format;
  id<MTLComputeCommandEncoder> enc;
  std::vector<id<MTLTexture>> held;  // every pooled texture this run took
  std::vector<id<MTLTexture>> spare;  // those of them free again
  std::vector<id> keep;               // what must outlive the command buffer

  id<MTLTexture> Take() {
    id<MTLTexture> t;
    if (!spare.empty()) {
      t = spare.back();
      spare.pop_back();
      return t;
    }
    t = NewPlane(g, W, H, format);
    if (t) held.push_back(t);
    return t;
  }
  void Free(id<MTLTexture> t) { spare.push_back(t); }

  void Dispatch(Pipe p, id<MTLTexture> out, id<MTLTexture> a, id<MTLTexture> b,
                const void* args, size_t len, const void* extra = nullptr,
                size_t extraLen = 0, const void* extra2 = nullptr, size_t extra2Len = 0) {
    id<MTLComputePipelineState> ps = g->pipes[p];
    [enc setComputePipelineState:ps];
    if (out) [enc setTexture:out atIndex:0];
    if (a) [enc setTexture:a atIndex:1];
    [enc setTexture:(b ? b : a) atIndex:2];
    [enc setBytes:args length:len atIndex:0];
    auto bind = [&](const void* bytes, size_t n, NSUInteger at) {
      if (!bytes) {
        static const float none[4] = {0, 0, 0, 0};
        [enc setBytes:none length:sizeof none atIndex:at];
      } else if (n <= 4096) {
        [enc setBytes:bytes length:n atIndex:at];
      } else {
        id<MTLBuffer> buf = [g->device newBufferWithBytes:bytes
                                                   length:n
                                                  options:MTLResourceStorageModeShared];
        keep.push_back(buf);
        [enc setBuffer:buf offset:0 atIndex:at];
      }
    };
    bind(extra, extraLen, 1);
    bind(extra2, extra2Len, 2);
    NSUInteger tw = ps.threadExecutionWidth;
    NSUInteger th = std::max<NSUInteger>(1, ps.maxTotalThreadsPerThreadgroup / tw);
    MTLSize group = MTLSizeMake(tw, th, 1);
    MTLSize grid = MTLSizeMake((W + tw - 1) / tw, (H + th - 1) / th, 1);
    [enc dispatchThreadgroups:grid threadsPerThreadgroup:group];
  }
};

Sub Whole(long W, long H) { return Sub{0, 0, (int32_t)W, (int32_t)H}; }

// how a plane is read for a primitive working in `linear`, or as it is where
// `own`
In ReadAs(const Plane& p, bool linear, bool own = false) {
  In in;
  in.alpha = p.alpha ? 1 : 0;
  // alpha alone is the same in either space
  in.conv = own || p.alpha || p.linear == linear ? 0 : linear ? 1 : 2;
  return in;
}

// A blur of `src` read as `in`, sdx across and sdy down in region pixels,
// within `sub`: react-x11-components' blurPass along each axis, three boxes
// at a deviation of 2 or more and the Gaussian's weights under it. Outside
// `sub` it is the input where `keep`, else nothing. The result is a texture
// of the run's.
id<MTLTexture> EncodeBlur(Run& run, id<MTLTexture> src, In in, double sdx, double sdy,
                          Sub sub, bool keep) {
  struct Pass {
    int axis, mode, lo, hi, reach;
    std::vector<float> weights;
  };
  std::vector<Pass> passes;
  auto axis = [&](int a, double sigma) {
    if (!(sigma > 0)) return;
    if (sigma >= 2) {
      int d = (int)std::floor(sigma * 3 * std::sqrt(2 * M_PI) / 4 + 0.5);
      int half = d >> 1;
      if (d % 2 == 1) {
        for (int i = 0; i < 3; i++) passes.push_back({a, 0, -half, half, 0, {}});
      } else {
        passes.push_back({a, 0, -half, half - 1, 0, {}});
        passes.push_back({a, 0, -half + 1, half, 0, {}});
        passes.push_back({a, 0, -half, half, 0, {}});
      }
      return;
    }
    int reach = (int)std::ceil(3 * sigma);
    std::vector<double> w(2 * reach + 1);
    double total = 0;
    for (int k = -reach; k <= reach; k++) {
      w[k + reach] = std::exp(-(double)(k * k) / (2 * sigma * sigma));
      total += w[k + reach];
    }
    Pass p{a, 1, 0, 0, reach, {}};
    for (double v : w) p.weights.push_back((float)(v / total));
    passes.push_back(std::move(p));
  };
  axis(0, sdx);
  axis(1, sdy);
  bool empty = sub.x0 >= sub.x1 || sub.y0 >= sub.y1;
  if (passes.empty() || empty) {
    id<MTLTexture> out = run.Take();
    CopyArgs a{keep ? Whole(run.W, run.H) : sub, in};
    if (empty && !keep) a.sub = Sub{0, 0, 0, 0};
    run.Dispatch(P_COPY, out, src, nil, &a, sizeof a);
    return out;
  }
  id<MTLTexture> from = src;
  In fromIn = in;
  id<MTLTexture> made = nil;
  for (auto& p : passes) {
    id<MTLTexture> out = run.Take();
    BlurArgs a{sub, fromIn, p.axis, p.mode, p.lo, p.hi, p.reach, keep ? 1 : 0};
    run.Dispatch(P_BLUR, out, from, nil, &a, sizeof a,
                 p.weights.empty() ? nullptr : p.weights.data(), p.weights.size() * sizeof(float));
    if (made) run.Free(made);
    made = out;
    from = out;
    fromIn = In{0, 0};
  }
  return made;
}

}  // namespace

// filterGraphPrimitives() -> string[]
//
// The primitives ctxDrawFilterGraph runs, by element name in lower case:
// none where there is no Metal device or its shaders did not compile. The
// first call compiles them.
static Napi::Value FilterGraphPrimitives(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  Napi::Array out = Napi::Array::New(env);
  if (!TheGPU()) return out;
  for (uint32_t i = 0; i < K_COUNT; i++) out.Set(i, Napi::String::New(env, kKindNames[i]));
  return out;
}

// ctxDrawFilterGraph(dst, src, graph, dx, dy, images?) -> boolean
//
// `graph` run over `src` (premultiplied, the filter region's size; its
// top-left `graph.width` x `graph.height` is read) by Metal, and what it
// makes drawn with its corner at (dx, dy), a graph.width x graph.height rect
// under the destination's transform, clip, alpha and blend mode, as
// ctxDrawSurface draws. `images` are the surfaces feImage primitives name by
// index. False where it did not draw: a primitive or a value this does not
// take, no Metal device, a texture it could not have; nothing is drawn then.
static Napi::Value CtxDrawFilterGraph(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  auto no = [&] { return Napi::Boolean::New(env, false); };
  CALSurfaceView dst, src;
  if (info.Length() < 5) return no();
  if (!CALSurfaceViewOf(info[0], &dst)) return env.Undefined();
  if (!CALSurfaceViewOf(info[1], &src)) return env.Undefined();
  double dx, dy;
  if (!NumberOf(info[3], &dx) || !NumberOf(info[4], &dy)) return no();
  std::vector<CALSurfaceView> images;
  if (info.Length() > 5 && info[5].IsObject()) {
    Napi::Object list = info[5].As<Napi::Object>();
    double len;
    if (!NumberOf(list.Get("length"), &len) || len < 0 || len > 256) return no();
    for (uint32_t i = 0; i < (uint32_t)len; i++) {
      CALSurfaceView v;
      if (!CALSurfaceViewOf(list.Get(i), &v)) return env.Undefined();
      images.push_back(v);
    }
  }
  Graph graph;
  if (!ReadGraph(info[2], &graph, images.size())) return no();
  // a graph of nothing makes nothing, drawn
  if (graph.nodes.empty()) return Napi::Boolean::New(env, true);
  GPU* g = TheGPU();
  if (!g) return no();
  const long W = graph.width, H = graph.height;

  @autoreleasepool {
    Run run;
    run.g = g;
    run.W = W;
    run.H = H;
    run.format = graph.wide ? MTLPixelFormatRGBA32Float : MTLPixelFormatRGBA16Float;
    id<MTLCommandBuffer> cb = [g->queue commandBuffer];
    run.enc = [cb computeCommandEncoder];
    bool ok = true;

    id<MTLTexture> srcTex = SurfaceTexture(g, src, W, H, &run.keep);
    std::vector<id<MTLTexture>> imageTex(images.size());
    if (!srcTex) ok = false;

    // how many reads each plane has left, the source's as the last slot, so
    // a result's texture is free again after its last (runFilter's `left`)
    size_t count = graph.nodes.size();
    std::vector<int> left(count + 1, 0);
    auto slot = [&](int ref) { return ref < 0 ? count : (size_t)ref; };
    for (auto& n : graph.nodes) {
      for (int r : n.inputs) left[slot(r)]++;
    }
    left[count - 1]++;
    std::vector<Plane> results(count);
    Plane source{srcTex, false, false, false};
    // the turbulences this run makes, kept once it has completed
    std::vector<KeptNoise> noises;
    auto input = [&](int ref) {
      Plane p = ref >= 0 ? results[ref] : source;
      if (ref == kSourceAlpha) p.alpha = true;
      return p;
    };
    auto release = [&](const Node& n) {
      for (int r : n.inputs) {
        size_t s = slot(r);
        // every result is a texture of its own, so its last read frees it
        if (--left[s] == 0 && r >= 0 && results[r].pooled && results[r].tex) {
          run.Free(results[r].tex);
          results[r].tex = nil;
        }
      }
    };

    for (size_t i = 0; ok && i < count; i++) {
      const Node& n = graph.nodes[i];
      bool lin = n.linear;
      Plane made{nil, lin, false, true};
      std::vector<Plane> ins;
      for (int r : n.inputs) ins.push_back(input(r));
      auto plane = [&]() {
        id<MTLTexture> t = run.Take();
        if (!t) ok = false;
        return t;
      };
      // a colour of the graph's (premultiplied sRGB) as the primitive's space
      // has it, straight
      auto straight = [&](const double* c, float* out3) {
        double a = c[3];
        for (int k = 0; k < 3; k++) {
          double v = a > 0 ? std::min(1.0, c[k] / a) : c[k];
          out3[k] = (float)(lin ? ToLinear(v) : v);
        }
      };
      switch (n.kind) {
        case K_FLOOD: {
          FloodArgs a{n.sub, {0, 0, 0, (float)n.rgba[3]}};
          straight(n.rgba, a.c);
          for (int k = 0; k < 3; k++) a.c[k] *= a.c[3];
          made.tex = plane();
          if (ok) run.Dispatch(P_FLOOD, made.tex, nil, nil, &a, sizeof a);
          break;
        }
        case K_OFFSET: {
          OffsetArgs a{n.sub, ReadAs(ins[0], lin), (int32_t)std::lround(n.dx),
                       (int32_t)std::lround(n.dy)};
          made.tex = plane();
          if (ok) run.Dispatch(P_OFFSET, made.tex, ins[0].tex, nil, &a, sizeof a);
          break;
        }
        case K_BLUR:
          made.tex = EncodeBlur(run, ins[0].tex, ReadAs(ins[0], lin), n.sdx, n.sdy, n.sub, false);
          if (!made.tex) ok = false;
          break;
        case K_DROPSHADOW: {
          SeedArgs sa{ReadAs(ins[0], lin), {0, 0, 0, (float)n.rgba[3]}};
          straight(n.rgba, sa.c);
          id<MTLTexture> seed = plane();
          if (!ok) break;
          run.Dispatch(P_SEED, seed, ins[0].tex, nil, &sa, sizeof sa);
          id<MTLTexture> blurred = EncodeBlur(run, seed, In{0, 0}, n.sdx, n.sdy, n.sub, true);
          run.Free(seed);
          ShadowArgs a{n.sub, ReadAs(ins[0], lin), (int32_t)std::lround(n.dx),
                       (int32_t)std::lround(n.dy)};
          made.tex = plane();
          if (ok && blurred) run.Dispatch(P_CAST, made.tex, ins[0].tex, blurred, &a, sizeof a);
          if (blurred) run.Free(blurred);
          break;
        }
        case K_COLORMATRIX: {
          MatrixArgs a{n.sub, ReadAs(ins[0], lin), {0}};
          memcpy(a.m, n.matrix, sizeof a.m);
          made.tex = plane();
          if (ok) run.Dispatch(P_MATRIX, made.tex, ins[0].tex, nil, &a, sizeof a);
          break;
        }
        case K_TRANSFER: {
          TransferArgs a{};
          a.sub = n.sub;
          a.i0 = ReadAs(ins[0], lin);
          std::vector<float> tables;
          for (int c = 0; c < 4; c++) {
            const Transfer& t = n.funcs[c];
            a.type[c] = t.type;
            a.off[c] = (int32_t)tables.size();
            a.n[c] = (int32_t)t.values.size();
            a.p0[c] = t.p0;
            a.p1[c] = t.p1;
            a.p2[c] = t.p2;
            tables.insert(tables.end(), t.values.begin(), t.values.end());
          }
          if (tables.empty()) tables.push_back(0);
          made.tex = plane();
          if (ok) {
            run.Dispatch(P_TRANSFER, made.tex, ins[0].tex, nil, &a, sizeof a, tables.data(),
                         tables.size() * sizeof(float));
          }
          break;
        }
        case K_COMPOSITE: {
          CompositeArgs a{n.sub, ReadAs(ins[0], lin), ReadAs(ins[1], lin), n.op,
                          {n.k[0], n.k[1], n.k[2], n.k[3]}};
          made.tex = plane();
          if (ok) run.Dispatch(P_COMPOSITE, made.tex, ins[0].tex, ins[1].tex, &a, sizeof a);
          break;
        }
        case K_BLEND: {
          BlendArgs a{n.sub, ReadAs(ins[0], lin), ReadAs(ins[1], lin), n.mode};
          made.tex = plane();
          if (ok) run.Dispatch(P_BLEND, made.tex, ins[0].tex, ins[1].tex, &a, sizeof a);
          break;
        }
        case K_MERGE: {
          if (ins.empty()) {
            FloodArgs a{Sub{0, 0, 0, 0}, {0, 0, 0, 0}};
            made.tex = plane();
            if (ok) run.Dispatch(P_FLOOD, made.tex, nil, nil, &a, sizeof a);
            break;
          }
          id<MTLTexture> acc = nil;
          for (size_t k = 0; ok && k < ins.size(); k++) {
            id<MTLTexture> out = plane();
            if (!ok) break;
            MergeArgs a{n.sub, ReadAs(ins[k], lin), k == 0 ? 1 : 0};
            run.Dispatch(P_MERGE, out, ins[k].tex, acc ? acc : ins[k].tex, &a, sizeof a);
            if (acc) run.Free(acc);
            acc = out;
          }
          made.tex = acc;
          break;
        }
        case K_TILE: {
          // what is tiled is the input's subregion, the region's for a source
          int r = n.inputs[0];
          Sub from = r >= 0 ? graph.nodes[r].sub : Whole(W, H);
          TileArgs a{n.sub, ReadAs(ins[0], lin), from.x0, from.y0, from.x1 - from.x0,
                     from.y1 - from.y0};
          made.tex = plane();
          if (ok) run.Dispatch(P_TILE, made.tex, ins[0].tex, nil, &a, sizeof a);
          break;
        }
        case K_MORPHOLOGY: {
          // a negative radius is transparent, one of nothing leaves it as it
          // is (9.17, as Chrome reads it)
          if (n.rx < 0 || n.ry < 0) {
            FloodArgs a{Sub{0, 0, 0, 0}, {0, 0, 0, 0}};
            made.tex = plane();
            if (ok) run.Dispatch(P_FLOOD, made.tex, nil, nil, &a, sizeof a);
            break;
          }
          if (n.rx == 0 && n.ry == 0) {
            CopyArgs a{n.sub, ReadAs(ins[0], lin)};
            made.tex = plane();
            if (ok) run.Dispatch(P_COPY, made.tex, ins[0].tex, nil, &a, sizeof a);
            break;
          }
          id<MTLTexture> across = plane();
          if (!ok) break;
          MorphArgs h{Whole(W, H), ReadAs(ins[0], lin), 0, (int32_t)std::lround(n.rx),
                      n.dilate ? 1 : 0};
          run.Dispatch(P_MORPH, across, ins[0].tex, nil, &h, sizeof h);
          MorphArgs v{n.sub, In{0, 0}, 1, (int32_t)std::lround(n.ry), n.dilate ? 1 : 0};
          made.tex = plane();
          if (ok) run.Dispatch(P_MORPH, made.tex, across, nil, &v, sizeof v);
          run.Free(across);
          break;
        }
        case K_DISPLACE: {
          // `in` is moved in its own space, and the result is in it (9.13)
          made.linear = ins[0].alpha ? false : ins[0].linear;
          made.tex = plane();
          if (!ok) break;
          if (n.scaleX == 0 && n.scaleY == 0) {
            CopyArgs a{n.sub, ReadAs(ins[0], lin, true)};
            run.Dispatch(P_COPY, made.tex, ins[0].tex, nil, &a, sizeof a);
            break;
          }
          DisplaceArgs a{n.sub, ReadAs(ins[0], lin, true), ReadAs(ins[1], lin),
                         (float)n.scaleX, (float)n.scaleY, n.xc, n.yc};
          run.Dispatch(P_DISPLACE, made.tex, ins[0].tex, ins[1].tex, &a, sizeof a);
          break;
        }
        case K_CONVOLVE: {
          ConvolveArgs a{n.sub, ReadAs(ins[0], lin), n.ox, n.oy, n.tx, n.ty, n.edge,
                         n.preserveAlpha ? 1 : 0, (float)n.divisor, (float)n.bias};
          made.tex = plane();
          if (ok) {
            run.Dispatch(P_CONVOLVE, made.tex, ins[0].tex, nil, &a, sizeof a, n.kernel.data(),
                         n.kernel.size() * sizeof(float));
          }
          break;
        }
        case K_DIFFUSE:
        case K_SPECULAR: {
          LightArgs a{};
          a.sub = n.sub;
          a.i0 = ReadAs(ins[0], lin);
          a.specular = n.kind == K_SPECULAR ? 1 : 0;
          a.kind = n.light.kind;
          straight(n.rgba, a.c);
          a.ss = (float)n.surfaceScale;
          a.kd = (float)n.kd;
          a.ks = (float)n.ks;
          a.exp = (float)n.exp;
          const Light& l = n.light;
          if (l.kind == 1) {
            double az = l.azimuth * M_PI / 180, el = l.elevation * M_PI / 180;
            a.l[0] = (float)(std::cos(az) * std::cos(el));
            a.l[1] = (float)(std::sin(az) * std::cos(el));
            a.l[2] = (float)std::sin(el);
          } else {
            a.l[0] = (float)l.x;
            a.l[1] = (float)l.y;
            a.l[2] = (float)l.z;
          }
          if (l.kind == 3) {
            double d[3] = {l.px - l.x, l.py - l.y, l.pz - l.z};
            double len = std::sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
            if (!(len > 0)) len = 1;
            for (int k = 0; k < 3; k++) a.d[k] = (float)(d[k] / len);
          }
          a.cosCone = l.hasCone
                          ? (float)std::cos(std::min(90.0, std::fabs(l.cone)) * M_PI / 180)
                          : -2.0f;
          a.spotExp = (float)l.exponent;
          made.tex = plane();
          if (ok) run.Dispatch(P_LIGHTING, made.tex, ins[0].tex, nil, &a, sizeof a);
          break;
        }
        case K_TURBULENCE: {
          TurbulenceArgs a{};
          a.sub = n.sub;
          const double* m = graph.matrix;
          double det = m[0] * m[3] - m[1] * m[2];
          if (!det || n.octaves == 0) {
            made.tex = plane();
            if (!ok) break;
            FloodArgs f{Sub{0, 0, 0, 0}, {0, 0, 0, 0}};
            run.Dispatch(P_FLOOD, made.tex, nil, nil, &f, sizeof f);
            break;
          }
          double inv[6] = {m[3] / det, -m[1] / det, -m[2] / det, m[0] / det,
                           (m[2] * m[5] - m[3] * m[4]) / det,
                           (m[1] * m[4] - m[0] * m[5]) / det};
          // the noise repeats every 256 lattice cells of its first octave,
          // and so of every octave: the translation brought within a period,
          // in double, so float32 keeps its bits for the fraction
          if (n.bx > 0) {
            double period = 256 / n.bx;
            inv[4] = std::fmod(inv[4], period);
          }
          if (n.by > 0) {
            double period = 256 / n.by;
            inv[5] = std::fmod(inv[5], period);
          }
          for (int k = 0; k < 6; k++) a.m[k] = (float)inv[k];
          a.bx = (float)n.bx;
          a.by = (float)n.by;
          a.octaves = n.octaves;
          a.fractal = n.fractal ? 1 : 0;
          // kept, it is no plane of the run's: never freed into its spares
          made.pooled = false;
          made.tex = KeptNoiseFor(W, H, run.format, a, n.sel, n.grad);
          if (made.tex) break;
          made.tex = NewPlane(g, W, H, run.format);
          if (!made.tex) {
            ok = false;
            break;
          }
          run.Dispatch(P_TURBULENCE, made.tex, nil, nil, &a, sizeof a, n.sel.data(),
                       n.sel.size() * sizeof(int32_t), n.grad.data(),
                       n.grad.size() * sizeof(float));
          noises.push_back(KeptNoise{W, H, run.format, a, n.sel, n.grad, made.tex});
          break;
        }
        case K_IMAGE: {
          if (!imageTex[n.image]) {
            imageTex[n.image] = SurfaceTexture(g, images[n.image], W, H, &run.keep);
          }
          if (!imageTex[n.image]) {
            ok = false;
            break;
          }
          // what an feImage shows is sRGB, whatever its primitive's space
          made.linear = false;
          CopyArgs a{n.sub, In{0, 0}};
          made.tex = plane();
          if (ok) run.Dispatch(P_COPY, made.tex, imageTex[n.image], nil, &a, sizeof a);
          break;
        }
        default:
          ok = false;
      }
      if (!made.tex) ok = false;
      results[i] = made;
      release(n);
    }

    id<MTLBuffer> outBuf = nil;
    size_t stride = (size_t)W;
    size_t bytes = stride * 4 * (size_t)H;
    if (ok) {
      {
        std::lock_guard<std::mutex> lock(gPoolLock);
        if (gSpareOut && gSpareOut.length >= bytes && gSpareOut.length <= bytes * 2) {
          outBuf = gSpareOut;
          gSpareOut = nil;
        }
      }
      if (!outBuf) {
        outBuf = [g->device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
      }
      if (!outBuf) ok = false;
    }
    if (ok) {
      const Plane& last = results[count - 1];
      FinalArgs a{ReadAs(last, false), (int32_t)W, (int32_t)H, (int32_t)stride};
      [run.enc setComputePipelineState:g->pipes[P_FINAL]];
      [run.enc setTexture:last.tex atIndex:1];
      [run.enc setBytes:&a length:sizeof a atIndex:0];
      [run.enc setBuffer:outBuf offset:0 atIndex:1];
      id<MTLComputePipelineState> ps = g->pipes[P_FINAL];
      NSUInteger tw = ps.threadExecutionWidth;
      NSUInteger th = std::max<NSUInteger>(1, ps.maxTotalThreadsPerThreadgroup / tw);
      [run.enc dispatchThreadgroups:MTLSizeMake((W + tw - 1) / tw, (H + th - 1) / th, 1)
              threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    }
    [run.enc endEncoding];
    if (ok) {
      [cb commit];
      [cb waitUntilCompleted];
      if (cb.status != MTLCommandBufferStatusCompleted) ok = false;
    }
    GiveBack(run.held);
    if (!ok) return no();
    for (auto& k : noises) KeepNoise(std::move(k));

    // the bytes as an image, drawn as ctxDrawSurface draws a surface; the
    // buffer goes back to be the next run's once the image lets it go
    CGDataProviderRef provider = CGDataProviderCreateWithData(
        (void*)CFBridgingRetain(outBuf), outBuf.contents, bytes,
        [](void* info, const void*, size_t) {
          id<MTLBuffer> b = (id<MTLBuffer>)CFBridgingRelease(info);
          std::lock_guard<std::mutex> lock(gPoolLock);
          if (!gSpareOut || gSpareOut.length < b.length) gSpareOut = b;
        });
    CGColorSpaceRef cs = CGBitmapContextGetColorSpace(src.ctx);
    CGColorSpaceRef srgb = nullptr;
    if (!cs) cs = srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef image = CGImageCreate(
        (size_t)W, (size_t)H, 8, 32, stride * 4, cs,
        kCGImageAlphaPremultipliedFirst | (CGBitmapInfo)kCGBitmapByteOrder32Host, provider,
        nullptr, false, kCGRenderingIntentDefault);
    if (srgb) CGColorSpaceRelease(srgb);
    CGDataProviderRelease(provider);
    if (!image) return no();
    CGContextSaveGState(dst.ctx);
    // the base CTM is flipped; flip back around the destination rect so the
    // image lands upright
    CGContextTranslateCTM(dst.ctx, dx, dy + (double)H);
    CGContextScaleCTM(dst.ctx, 1, -1);
    CGContextDrawImage(dst.ctx, CGRectMake(0, 0, (double)W, (double)H), image);
    CGContextRestoreGState(dst.ctx);
    CGImageRelease(image);
  }
  return Napi::Boolean::New(env, true);
}

void InitFilterGraph(Napi::Env env, Napi::Object exports) {
  exports.Set("filterGraphPrimitives", Napi::Function::New(env, FilterGraphPrimitives));
  exports.Set("ctxDrawFilterGraph", Napi::Function::New(env, CtxDrawFilterGraph));
}
