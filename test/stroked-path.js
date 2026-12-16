'use strict';
// ctxStrokedPath(surface): the current path replaced by the outline its
// stroke covers, under the line state in force. CoreGraphics strokes only in
// a colour, so react-x11's context drew canvas's strokeStyle = gradient —
// every SVG stroke="url(#g)" — in black; this is the half of a gradient
// stroke CoreGraphics has, and fillLinearGradient through the path the rest.
//
// Checked: a 12px-wide line's outline filled with a red-to-blue gradient is
// red at its start and blue at its end, and nothing is drawn off the line;
// a round cap's outline reaches past the end where a butt cap's does not; a
// dash leaves its gaps; and an empty path, and the outline of a zero-length
// line under a butt cap, fill nothing. Exits 0 when every
// expectation held.

const { native: n } = require('..');

let failed = 0;
const fail = (msg, ...rest) => {
  console.error('stroked-path:', msg, ...rest);
  failed++;
};
const ok = (cond, msg, ...rest) => {
  if (!cond) fail(msg, ...rest);
};

const W = 100;
const px = (s, x, y) => Array.from(n.ctxGetImageData(s, x, y, 1, 1));
const near = (a, b, tol = 30) => a.every((v, i) => Math.abs(v - b[i]) <= tol);
const STOPS = [0, 1, 0, 0, 1, 1, 0, 0, 1, 1];

/** a horizontal line from 10 to 90 at y 50, 12 wide, filled with a gradient */
function line(setup) {
  const s = n.createSurface(W, W, 1);
  n.ctxSetLineWidth(s, 12);
  setup?.(s);
  n.ctxBeginPath(s);
  n.ctxMoveTo(s, 10, 50);
  n.ctxLineTo(s, 90, 50);
  n.ctxStrokedPath(s);
  n.ctxFillLinearGradient(s, 10, 0, 90, 0, STOPS);
  return s;
}

{
  const s = line();
  ok(near(px(s, 12, 50), [255, 0, 0, 255]), 'red at the start', px(s, 12, 50));
  ok(near(px(s, 88, 50), [0, 0, 255, 255]), 'blue at the end', px(s, 88, 50));
  ok(px(s, 50, 52)[3] === 255, 'inside the line is covered', px(s, 50, 52));
  ok(px(s, 50, 60)[3] === 0, 'past the width is not', px(s, 50, 60));
  ok(px(s, 5, 50)[3] === 0, 'a butt cap stops at the end', px(s, 5, 50));
}
{
  const s = line((s) => n.ctxSetLineCap(s, 'round'));
  ok(px(s, 6, 50)[3] > 200, 'a round cap reaches past the end', px(s, 6, 50));
}
{
  const s = line((s) => n.ctxSetLineDash(s, [10, 10], 0));
  ok(px(s, 15, 50)[3] === 255, 'a dash is drawn', px(s, 15, 50));
  ok(px(s, 25, 50)[3] === 0, 'its gap is not', px(s, 25, 50));
}
{
  const s = n.createSurface(W, W, 1);
  n.ctxBeginPath(s);
  n.ctxStrokedPath(s);
  n.ctxFillLinearGradient(s, 0, 0, W, 0, STOPS);
  ok(px(s, 50, 50)[3] === 0, 'an empty path stays empty', px(s, 50, 50));
}

{
  const s = n.createSurface(W, W, 1);
  n.ctxSetLineWidth(s, 12);
  n.ctxBeginPath(s);
  n.ctxMoveTo(s, 50, 50);
  n.ctxLineTo(s, 50, 50);
  n.ctxStrokedPath(s);
  n.ctxFillLinearGradient(s, 0, 0, W, 0, STOPS);
  ok(px(s, 10, 10)[3] === 0, 'a zero-length line fills nothing', px(s, 10, 10));
}

if (failed) process.exit(1);
console.log('stroked-path: ok');
