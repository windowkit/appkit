'use strict';
// ctxDrawFilterGraph: an SVG filter graph run by Metal and drawn into a
// surface (react-x11-components' docs/prd-svg-filters-gpu.md), and
// filterGraphPrimitives, what it runs.
//
// Checked here against numbers worked out on the CPU, as runFilter
// (react-x11-components' src/html/css/svg-filter.ts) works them out: a flood
// in sRGB and in linear RGB and cut to its subregion, an offset, a colour
// matrix, a composite with SourceAlpha, a merge's order, a blur's weights
// both under and past a deviation of 2, a displacement by a flood map,
// feTurbulence against the reference code (a lattice handed in, a seed, and
// a translation far from the origin), a specular light over a flat surface,
// an feImage, the destination's transform, and the graphs it answers false
// to, drawing nothing. The differential against runFilter itself over random
// graphs is an opt-in run beside react-x11-components (the PR that brings
// this has its numbers). The timing line is a report, not an expectation.
// Exits 0 when every expectation held, and skips where there is no Metal
// device.

const { native: n } = require('..');

let failed = 0;
const fail = (msg, ...rest) => {
  console.error('filter-graph:', msg, ...rest);
  failed++;
};
const ok = (cond, msg, ...rest) => { if (!cond) fail(msg, ...rest); };

if (typeof n.ctxDrawFilterGraph !== 'function' || typeof n.filterGraphPrimitives !== 'function') {
  console.error('filter-graph: no ctxDrawFilterGraph');
  process.exit(1);
}
const primitives = n.filterGraphPrimitives();
if (!primitives.length) {
  console.log('filter-graph: skipped, no Metal device');
  process.exit(0);
}
for (const k of ['feturbulence', 'fedisplacementmap', 'fespecularlighting', 'fediffuselighting',
  'fecolormatrix', 'fecomposite', 'feflood', 'feoffset', 'femerge', 'fegaussianblur']) {
  ok(primitives.includes(k), `primitives lacks ${k}`);
}

const W = 64;
const H = 48;
const pixels = (s, w = W, h = H) => new Uint8Array(n.ctxGetImageData(s, 0, 0, w, h));
const at = (px, x, y, w = W) => Array.from(px.subarray((y * w + x) * 4, (y * w + x) * 4 + 4));
const near = (a, b, tol = 2) => a.every((v, i) => Math.abs(v - b[i]) <= tol);

/** An opaque source: a gradient, a translucent band and a transparent
 *  corner. */
function source() {
  const s = n.createSurface(W, H, 1);
  const data = new Uint8ClampedArray(W * H * 4);
  for (let y = 0; y < H; y++) {
    for (let x = 0; x < W; x++) {
      const i = (y * W + x) * 4;
      data[i] = (x * 255) / (W - 1);
      data[i + 1] = (y * 255) / (H - 1);
      data[i + 2] = 96;
      data[i + 3] = x < 8 && y < 8 ? 0 : y >= 40 ? 128 : 255;
    }
  }
  n.ctxPutImageData(s, Buffer.from(data.buffer), W, H, 0, 0);
  return { s, data: new Uint8ClampedArray(n.ctxGetImageData(s, 0, 0, W, H)) };
}
const src = source();

/** The graph drawn into a fresh surface; its pixels, or null where it
 *  answered false (and then the surface is checked to be untouched). */
function draw(primitives, extra = {}, images) {
  const dst = n.createSurface(W, H, 1);
  const graph = { width: W, height: H, matrix: [1, 0, 0, 1, 0, 0], primitives, ...extra };
  const drew = n.ctxDrawFilterGraph(dst, src.s, graph, 0, 0, images);
  const px = pixels(dst);
  if (!drew) {
    ok(px.every((v) => v === 0), 'a graph answered false yet drew');
    return null;
  }
  return px;
}
const full = [0, 0, W, H];

// a flood, in sRGB and in linear RGB, cut to its subregion
{
  const rgba = [0.8 * 0.5, 0.2 * 0.5, 0.4 * 0.5, 0.5]; // premultiplied
  const px = draw([{ kind: 'feflood', inputs: [], sub: [10, 5, 20, 10], space: 'srgb', params: { rgba } }]);
  ok(px && near(at(px, 15, 8), [204, 51, 102, 128]), 'flood colour', px && at(px, 15, 8));
  ok(px && at(px, 9, 8)[3] === 0 && at(px, 30, 8)[3] === 0 && at(px, 15, 15)[3] === 0, 'flood outside its subregion');
  // in linear RGB and back: the same sRGB colour
  const lin = draw([{ kind: 'feflood', sub: full, space: 'linear', params: { rgba } }]);
  ok(lin && near(at(lin, 15, 8), [204, 51, 102, 128]), 'linear flood colour', lin && at(lin, 15, 8));
}

// an offset: what is moved off the region is gone, what is moved in is nothing
{
  const px = draw([{ kind: 'feoffset', inputs: ['SourceGraphic'], sub: full, space: 'srgb', params: { dx: 5, dy: -3 } }]);
  ok(px && near(at(px, 20, 10), at(src.data, 15, 13), 1), 'offset moves the source', px && at(px, 20, 10));
  ok(px && at(px, 2, 20)[3] === 0, 'offset leaves nothing behind');
  ok(px && at(px, 20, H - 1)[3] === 0, 'offset reads nothing past the region');
}

// a colour matrix: an invert over straight colour, in sRGB
{
  const invert = [-1, 0, 0, 0, 1, 0, -1, 0, 0, 1, 0, 0, -1, 0, 1, 0, 0, 0, 1, 0];
  const px = draw([{ kind: 'fecolormatrix', inputs: ['SourceGraphic'], sub: full, space: 'srgb', params: { matrix: invert } }]);
  const s = at(src.data, 30, 20);
  ok(px && near(at(px, 30, 20), [255 - s[0], 255 - s[1], 255 - s[2], s[3]]), 'colour matrix invert', px && at(px, 30, 20), s);
  const half = at(src.data, 30, 44);
  ok(px && near(at(px, 30, 44), [255 - half[0], 255 - half[1], 255 - half[2], half[3]]), 'colour matrix over translucent pixels');
}

// a composite: a flood in the source's alpha
{
  const px = draw([
    { kind: 'feflood', sub: full, space: 'srgb', params: { rgba: [0, 0, 1, 1] } },
    { kind: 'fecomposite', inputs: [0, 'SourceAlpha'], sub: full, space: 'srgb', params: { op: 'in' } },
  ]);
  ok(px && near(at(px, 30, 20), [0, 0, 255, 255]), 'flood in the source alpha', px && at(px, 30, 20));
  ok(px && near(at(px, 30, 44), [0, 0, 255, 128]), 'flood in a translucent alpha', px && at(px, 30, 44));
  ok(px && at(px, 3, 3)[3] === 0, 'flood in no alpha is nothing');
}

// a merge: the later node over the earlier
{
  const px = draw([
    { kind: 'feflood', sub: full, space: 'srgb', params: { rgba: [1, 0, 0, 1] } },
    { kind: 'feflood', sub: [0, 0, 32, H], space: 'srgb', params: { rgba: [0, 0.5, 0, 0.5] } },
    { kind: 'femerge', inputs: [0, 1], sub: full, space: 'srgb', params: {} },
  ]);
  ok(px && near(at(px, 10, 10), [128, 128, 0, 255]), 'merge: green half over red', px && at(px, 10, 10));
  ok(px && near(at(px, 50, 10), [255, 0, 0, 255]), 'merge: red where green is not');
}

// a blur: a white dot's weights, three boxes at a deviation of 2 or more and
// the Gaussian's under it, as react-x11-components' blurPass makes them
function blurLine(sigma, len, at) {
  let line = new Float64Array(len);
  line[at] = 1;
  if (sigma >= 2) {
    const d = Math.floor((sigma * 3 * Math.sqrt(2 * Math.PI)) / 4 + 0.5);
    const half = d >> 1;
    const windows = d % 2 === 1 ? [[-half, half], [-half, half], [-half, half]]
      : [[-half, half - 1], [-half + 1, half], [-half, half]];
    for (const [lo, hi] of windows) {
      const out = new Float64Array(len);
      for (let i = 0; i < len; i++) {
        let sum = 0;
        for (let k = Math.max(0, i + lo); k <= Math.min(len - 1, i + hi); k++) sum += line[k];
        out[i] = sum / (hi - lo + 1);
      }
      line = out;
    }
    return line;
  }
  const reach = Math.ceil(3 * sigma);
  const w = [];
  let total = 0;
  for (let k = -reach; k <= reach; k++) { w.push(Math.exp(-(k * k) / (2 * sigma * sigma))); total += w[w.length - 1]; }
  const out = new Float64Array(len);
  for (let i = 0; i < len; i++) {
    let sum = 0;
    for (let j = Math.max(0, i - reach); j <= Math.min(len - 1, i + reach); j++) sum += line[j] * (w[j - i + reach] / total);
    out[i] = sum;
  }
  return out;
}
for (const sigma of [1.2, 3]) {
  const dot = [
    { kind: 'feflood', sub: [30, 20, 1, 1], space: 'srgb', params: { rgba: [1, 1, 1, 1] } },
    { kind: 'fegaussianblur', inputs: [0], sub: full, space: 'srgb', params: { sdx: sigma, sdy: 0 } },
  ];
  const px = draw(dot, { precision: 'float' });
  const want = blurLine(sigma, W, 30);
  let worst = 0;
  for (let x = 0; x < W; x++) worst = Math.max(worst, Math.abs(at(px, x, 20)[3] - want[x] * 255));
  ok(px && worst <= 1, `blur of ${sigma}: weights off by ${worst.toFixed(2)}`);
  ok(px && at(px, 30, 19)[3] === 0, `blur of ${sigma} across only`);
}

// a displacement by a flood: grey moves nothing, full red moves half the
// scale (9.13)
{
  const grey = draw([
    { kind: 'feflood', sub: full, space: 'srgb', params: { rgba: [0.5, 0.5, 0.5, 1] } },
    { kind: 'fedisplacementmap', inputs: ['SourceGraphic', 0], sub: full, space: 'srgb', params: { scale: 20, xc: 'R', yc: 'G' } },
  ]);
  ok(grey && near(at(grey, 30, 20), at(src.data, 30, 20), 1), 'a grey map moves nothing', grey && at(grey, 30, 20));
  const red = draw([
    { kind: 'feflood', sub: full, space: 'srgb', params: { rgba: [1, 0.5, 0.5, 1] } },
    { kind: 'fedisplacementmap', inputs: ['SourceGraphic', 0], sub: full, space: 'srgb', params: { scale: 10, xc: 0, yc: 1 } },
  ]);
  ok(red && near(at(red, 30, 20), at(src.data, 35, 20), 1), 'a red map moves by half the scale', red && at(red, 30, 20), at(src.data, 35, 20));
  ok(red && at(red, W - 2, 20)[3] === 0, 'a displacement reads nothing past the region');
}

// feTurbulence, against Filter Effects 1, 9.21's reference code
function lattice(seedv) {
  const BSize = 256; const RAND_m = 2147483647; const RAND_a = 16807; const RAND_q = 127773; const RAND_r = 2836;
  let s = Math.round(seedv);
  if (s <= 0) s = -(s % (RAND_m - 1)) + 1;
  if (s > RAND_m - 1) s = RAND_m - 1;
  const random = (v) => { v = RAND_a * (v % RAND_q) - RAND_r * Math.floor(v / RAND_q); if (v <= 0) v += RAND_m; return v; };
  const sel = new Array(514).fill(0);
  const g = [0, 1, 2, 3].map(() => Array.from({ length: 514 }, () => [0, 0]));
  for (let k = 0; k < 4; k++) {
    for (let i = 0; i < BSize; i++) {
      sel[i] = i;
      for (let j = 0; j < 2; j++) { s = random(s); g[k][i][j] = ((s % (BSize + BSize)) - BSize) / BSize; }
      const l = Math.hypot(g[k][i][0], g[k][i][1]);
      g[k][i][0] /= l;
      g[k][i][1] /= l;
    }
  }
  for (let i = BSize - 1; i > 0; i--) { const k = sel[i]; s = random(s); const j = s % BSize; sel[i] = sel[j]; sel[j] = k; }
  for (let i = 0; i < BSize + 2; i++) { sel[BSize + i] = sel[i]; for (let k = 0; k < 4; k++) g[k][BSize + i] = [...g[k][i]]; }
  const grad = [];
  for (let k = 0; k < 4; k++) for (let b = 0; b < 514; b++) grad.push(g[k][b][0], g[k][b][1]);
  return { sel, grad };
}
function turbulenceAt(lat, p, m, x, y) {
  const det = m[0] * m[3] - m[1] * m[2];
  const inv = [m[3] / det, -m[1] / det, -m[2] / det, m[0] / det, (m[2] * m[5] - m[3] * m[4]) / det, (m[1] * m[4] - m[0] * m[5]) / det];
  const px = x + 0.5; const py = y + 0.5;
  const ux = inv[0] * px + inv[2] * py + inv[4];
  const uy = inv[1] * px + inv[3] * py + inv[5];
  const { sel, grad } = lat;
  const out = [0, 0, 0, 0];
  for (let ch = 0; ch < 4; ch++) {
    let sum = 0; let fx = p.bx; let fy = p.by; let ratio = 1;
    for (let o = 0; o < p.octaves; o++) {
      let t = ux * fx + 4096; let w = Math.trunc(t);
      const bx0 = w & 255; const bx1 = (bx0 + 1) & 255; const rx0 = t - w; const rx1 = rx0 - 1;
      t = uy * fy + 4096; w = Math.trunc(t);
      const by0 = w & 255; const by1 = (by0 + 1) & 255; const ry0 = t - w; const ry1 = ry0 - 1;
      const i = sel[bx0]; const j = sel[bx1];
      const G = ch * 1028;
      const q = (k) => G + sel[k] * 2;
      const sx = rx0 * rx0 * (3 - 2 * rx0); const sy = ry0 * ry0 * (3 - 2 * ry0);
      let u = rx0 * grad[q(i + by0)] + ry0 * grad[q(i + by0) + 1];
      let v = rx1 * grad[q(j + by0)] + ry0 * grad[q(j + by0) + 1];
      const a = u + sx * (v - u);
      u = rx0 * grad[q(i + by1)] + ry1 * grad[q(i + by1) + 1];
      v = rx1 * grad[q(j + by1)] + ry1 * grad[q(j + by1) + 1];
      const b = u + sx * (v - u);
      const nn = a + sy * (b - a);
      sum += (p.fractal ? nn : Math.abs(nn)) / ratio;
      fx *= 2; fy *= 2; ratio *= 2;
    }
    out[ch] = Math.min(1, Math.max(0, p.fractal ? (sum + 1) / 2 : sum));
  }
  return out;
}
/** A turbulence's pixels against the reference code's, and how far apart,
 *  inside `sub` and transparent outside it. */
function checkTurbulence(label, p, m, given, sub = full) {
  const lat = lattice(p.seed);
  const params = given ? { ...p, ...lat } : p;
  const px = draw([{ kind: 'feturbulence', inputs: [], sub, space: 'srgb', params }], { matrix: m, precision: 'float' });
  let worst = 0;
  for (let y = 0; y < H; y += 3) {
    for (let x = 0; x < W; x += 3) {
      const inside = x >= sub[0] && y >= sub[1] && x < sub[0] + sub[2] && y < sub[1] + sub[3];
      const c = inside ? turbulenceAt(lat, p, m, x, y) : [0, 0, 0, 0];
      const got = at(px, x, y);
      // compared premultiplied, where the plane is made
      for (let k = 0; k < 4; k++) {
        const want = (k === 3 ? c[3] : c[k] * c[3]) * 255;
        const have = k === 3 ? got[3] : (got[k] * got[3]) / 255;
        worst = Math.max(worst, Math.abs(want - have));
      }
    }
  }
  ok(px && worst <= 2, `${label}: off by ${worst.toFixed(2)}`);
}
const TURBULENCES = [
  ['turbulence, lattice given', { bx: 0.05, by: 0.03, octaves: 4, fractal: false, seed: 7 }, [1.5, 0, 0, 1.5, -20, 10], true],
  ['fractal noise, by seed', { bx: 0.08, by: 0.08, octaves: 3, fractal: true, seed: 2 }, [1, 0.2, -0.1, 1, 0, 0], false],
  ['turbulence far from the origin', { bx: 0.02, by: 0.02, octaves: 4, fractal: false, seed: 0 }, [2, 0, 0, 2, -20000, -50000], true],
];
for (const [label, p, m, given] of TURBULENCES) checkTurbulence(label, p, m, given);
// a turbulence is kept by every number it is made from: each again, the
// other way round, from what was kept, and each one that differs from a
// kept one only in its seed, its translation, its subregion or its
// frequency made anew
for (const [label, p, m, given] of TURBULENCES.slice().reverse()) {
  checkTurbulence(`${label}, again`, p, m, given);
}
{
  const [, p, m] = TURBULENCES[1];
  checkTurbulence('another seed', { ...p, seed: 3 }, m, false);
  checkTurbulence('another translation', p, [m[0], m[1], m[2], m[3], m[4] + 1, m[5]], false);
  checkTurbulence('another subregion', p, m, false, [4, 4, 30, 20]);
  checkTurbulence('another frequency', { ...p, bx: 0.09 }, m, false);
  checkTurbulence('the first, again', p, m, false);
}

// a specular light over a flat, opaque surface: N is (0, 0, 1) everywhere
{
  const az = 30; const el = 45;
  const L = [Math.cos((az * Math.PI) / 180) * Math.cos((el * Math.PI) / 180), Math.sin((az * Math.PI) / 180) * Math.cos((el * Math.PI) / 180), Math.sin((el * Math.PI) / 180)];
  const Hv = [L[0], L[1], L[2] + 1];
  const nh = Hv[2] / Math.hypot(...Hv);
  const k = 1.5 * Math.pow(nh, 4);
  const c = [1, 0.6, 0.2].map((v) => Math.min(1, k * v));
  const a = Math.max(...c);
  const px = draw([
    { kind: 'feflood', sub: full, space: 'srgb', params: { rgba: [0, 0, 0, 1] } },
    { kind: 'fespecularlighting', inputs: [0], sub: full, space: 'srgb', params: { rgba: [1, 0.6, 0.2, 1], surfaceScale: 3, ks: 1.5, exp: 4, light: { kind: 'distant', azimuth: az, elevation: el } } },
  ]);
  const want = [c[0] / a, c[1] / a, c[2] / a, a].map((v) => Math.round(v * 255));
  ok(px && near(at(px, 30, 20), want), 'specular light over a flat surface', px && at(px, 30, 20), want);
  const diffuse = draw([
    { kind: 'feflood', sub: full, space: 'srgb', params: { rgba: [0, 0, 0, 1] } },
    { kind: 'fediffuselighting', inputs: [0], sub: full, space: 'srgb', params: { rgba: [1, 1, 1, 1], kd: 1, light: { kind: 'distant', azimuth: 0, elevation: 30 } } },
  ]);
  ok(diffuse && near(at(diffuse, 30, 20), [128, 128, 128, 255]), 'diffuse light at 30 degrees', diffuse && at(diffuse, 30, 20));
}

// an feImage, drawn from the surfaces handed in
{
  const img = n.createSurface(W, H, 1);
  n.ctxSetFillColor(img, 0, 1, 0, 1);
  n.ctxFillRect(img, 0, 0, W, H);
  const px = draw([{ kind: 'feimage', sub: [0, 0, 32, H], space: 'linear', params: { image: 0 } }], {}, [img]);
  ok(px && near(at(px, 10, 10), [0, 255, 0, 255]) && at(px, 40, 10)[3] === 0, 'feimage', px && at(px, 10, 10));
}

// drawn under the destination's transform, with its corner at (dx, dy)
{
  const dst = n.createSurface(W, H, 1);
  n.ctxTranslate(dst, 10, 6);
  n.ctxDrawFilterGraph(dst, src.s, { width: 16, height: 16, primitives: [
    { kind: 'feflood', sub: [0, 0, 16, 16], space: 'srgb', params: { rgba: [1, 0, 0, 1] } },
  ] }, 4, 2);
  const px = pixels(dst);
  ok(at(px, 14, 8)[3] === 255 && at(px, 13, 8)[3] === 0 && at(px, 29, 23)[3] === 255 && at(px, 30, 23)[3] === 0,
    'drawn at (dx, dy) under the transform');
}

// what it answers false to, drawing nothing
const flood = { kind: 'feflood', sub: full, space: 'srgb', params: { rgba: [1, 0, 0, 1] } };
for (const [label, prims, extra] of [
  ['a primitive it does not have', [{ kind: 'fespotlight', sub: full, params: {} }]],
  ['BackgroundImage', [{ kind: 'feoffset', inputs: ['BackgroundImage'], sub: full, params: {} }]],
  ['an input after itself', [{ kind: 'feoffset', inputs: [0], sub: full, params: {} }]],
  ['a colour matrix of 19', [{ kind: 'fecolormatrix', inputs: [null], sub: full, params: { matrix: new Array(19).fill(0) } }]],
  ['a kernel past its limit', [{ kind: 'feconvolvematrix', inputs: [null], sub: full, params: { ox: 40, oy: 40, kernel: new Array(1600).fill(1) } }]],
  ['an feImage it was not handed', [{ kind: 'feimage', sub: full, params: { image: 0 } }]],
  ['a NaN', [{ kind: 'feoffset', inputs: [null], sub: full, params: { dx: NaN } }]],
  ['a precision it does not have', [flood], { precision: 'double' }],
  ['a region past a texture', [flood], { width: 20000 }],
]) {
  ok(draw(prims, extra) === null, `${label} answers false`);
}

// a FreeHand-sized group at a display scale of 1: turbulence displacing the
// source (a report)
{
  const w = 2198; const h = 1172;
  const big = n.createSurface(w, h, 1);
  n.ctxSetFillColor(big, 0.1, 0.1, 0.1, 1);
  for (let i = 0; i < 400; i++) n.ctxFillRect(big, (i * 97) % w, (i * 53) % h, 30, 4);
  const dst = n.createSurface(w, h, 1);
  const graph = { width: w, height: h, matrix: [1, 0, 0, 1, -50, -1500], primitives: [
    { kind: 'feturbulence', sub: [0, 0, w, h], space: 'linear', params: { bx: 0.02, by: 0.02, octaves: 4, seed: 3 } },
    { kind: 'fedisplacementmap', inputs: ['SourceGraphic', 0], sub: [0, 0, w, h], space: 'linear', params: { scale: 8, xc: 'R', yc: 'G' } },
  ] };
  n.ctxDrawFilterGraph(dst, big, graph, 0, 0);
  const times = [];
  for (let i = 0; i < 8; i++) {
    const t = process.hrtime.bigint();
    n.ctxDrawFilterGraph(dst, big, graph, 0, 0);
    times.push(Number(process.hrtime.bigint() - t) / 1e6);
  }
  times.sort((a, b) => a - b);
  console.log(`filter-graph: ${w}x${h} turbulence > displacement, ${times[4].toFixed(1)}ms a frame`);
  // and run by turns with a small graph, as a page of filters of several
  // sizes runs them: the planes of each size are kept for the next
  const small = { width: 70, height: 291, matrix: [1, 0, 0, 1, 0, 0], primitives: graph.primitives.map((q) => ({ ...q, sub: [0, 0, 70, 291] })) };
  const turns = [];
  for (let i = 0; i < 8; i++) {
    const t = process.hrtime.bigint();
    n.ctxDrawFilterGraph(dst, big, graph, 0, 0);
    n.ctxDrawFilterGraph(dst, big, small, 0, 0);
    turns.push(Number(process.hrtime.bigint() - t) / 1e6);
  }
  turns.sort((a, b) => a - b);
  console.log(`filter-graph: the same by turns with 70x291, ${turns[4].toFixed(1)}ms a pair`);
}

if (failed) {
  console.error(`filter-graph: ${failed} failed`);
  process.exit(1);
}
console.log('filter-graph: ok');
