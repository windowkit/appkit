'use strict';
// ctxDrawList against the per-call verbs: a chart's scatter of translucent
// circles, each filled and stroked, onto a 2x surface. The list side counts
// encoding its Float64Array as well as the one call; the per-call side
// makes the verbs react-x11's context makes for a point. Runs alternate,
// list then verbs then list, so drift in the machine lands on both alike.
//
// Twice: on the surface, as a chart draws, and then every point moved far
// off it, where CoreGraphics builds each path and clips it away before any
// rasterising — what is left there is the calling and the path building,
// the part a list can save.
//
//   node bench/draw-list.js [points=3000] [rounds=30]

const { native: n } = require('..');

const POINTS = Number(process.argv[2]) || 3000;
const ROUNDS = Number(process.argv[3]) || 30;
const W = 800;
const H = 400;
const SCALE = 2;
const TAU = Math.PI * 2;

let seed = 7;
const rnd = () => ((seed = (seed * 16807) % 2147483647) / 2147483647);
const onSurface = [];
for (let i = 0; i < POINTS; i++) {
  onSurface.push({
    x: rnd() * W, y: rnd() * H, r: 3 + rnd() * 3,
    f: [rnd(), rnd(), rnd(), 0.4], s: [rnd(), rnd(), rnd(), 0.9],
  });
}
const offSurface = onSurface.map((p) => ({ ...p, x: p.x + 1e5 }));
let pts = onSurface;

const s = n.createSurface(W * SCALE, H * SCALE, SCALE);
n.ctxScale(s, SCALE, SCALE);
n.ctxSetLineWidth(s, 1);

function perCall() {
  n.ctxClearRect(s, 0, 0, W, H);
  for (const p of pts) {
    n.ctxSetFillColor(s, p.f[0], p.f[1], p.f[2], p.f[3]);
    n.ctxSetStrokeColor(s, p.s[0], p.s[1], p.s[2], p.s[3]);
    n.ctxBeginPath(s);
    n.ctxArc(s, p.x, p.y, p.r, 0, TAU, false);
    n.ctxFill(s, false);
    n.ctxStroke(s);
  }
}

// 1 opcode + 5 for each colour, 1 begin, 9 ellipse, 2 fill, 1 stroke
const PER_POINT = 5 + 5 + 1 + 9 + 2 + 1;
const buf = new Float64Array(5 + POINTS * PER_POINT);
function list() {
  let i = 0;
  buf[i++] = 26; buf[i++] = 0; buf[i++] = 0; buf[i++] = W; buf[i++] = H;
  for (const p of pts) {
    buf[i++] = 15; buf[i++] = p.f[0]; buf[i++] = p.f[1]; buf[i++] = p.f[2]; buf[i++] = p.f[3];
    buf[i++] = 16; buf[i++] = p.s[0]; buf[i++] = p.s[1]; buf[i++] = p.s[2]; buf[i++] = p.s[3];
    buf[i++] = 4;
    buf[i++] = 11; buf[i++] = p.x; buf[i++] = p.y; buf[i++] = p.r; buf[i++] = p.r;
    buf[i++] = 0; buf[i++] = 0; buf[i++] = TAU; buf[i++] = 0;
    buf[i++] = 12; buf[i++] = 0;
    buf[i++] = 13;
  }
  n.ctxDrawList(s, buf.subarray(0, i));
}

const time = (fn) => {
  const t = process.hrtime.bigint();
  fn();
  return Number(process.hrtime.bigint() - t) / 1e6;
};

for (let i = 0; i < 3; i++) {
  perCall();
  list();
}

const stats = (xs) => {
  const v = [...xs].sort((p, q) => p - q);
  return { min: v[0], med: v[v.length >> 1], max: v[v.length - 1] };
};
const fmt = ({ min, med, max }) =>
  `median ${med.toFixed(2)} ms  (min ${min.toFixed(2)}, max ${max.toFixed(2)})`;
function run(label) {
  const a = [];
  const b = [];
  for (let r = 0; r < ROUNDS; r++) {
    // alternate which goes first, too
    if (r % 2) {
      b.push(time(perCall));
      a.push(time(list));
    } else {
      a.push(time(list));
      b.push(time(perCall));
    }
  }
  const sa = stats(a);
  const sb = stats(b);
  console.log(`${POINTS} translucent circles ${label}, fill + stroke, ${ROUNDS} interleaved rounds`);
  console.log(`  per-call verbs: ${fmt(sb)}`);
  console.log(`  ctxDrawList:    ${fmt(sa)}`);
  console.log(
    `  saved ${(sb.med - sa.med).toFixed(2)} ms a frame (${((1 - sa.med / sb.med) * 100).toFixed(1)}%),` +
      ` ranges ${sa.max < sb.min ? 'separated' : 'overlap'}`,
  );
}

pts = onSurface;
run('on the surface');
pts = offSurface;
run('off the surface');
