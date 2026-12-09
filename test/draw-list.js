'use strict';
// ctxDrawList(surface, list): a whole 2D command list in one call, for a
// chart's scatter of a few thousand translucent circles, where the per-call
// verbs cross into native a dozen times a point. Every command makes the
// CoreGraphics calls of the per-call verb of the same meaning, so the same
// drawing done both ways must come out byte for byte the same.
//
// Checked, each scene drawn once through the list and once through the
// verbs on two fresh surfaces and compared whole: fills nonzero and
// evenodd, strokes under dashes, caps, joins and a miter limit, quads and
// cubics, circles and arcs, whole ellipses and a turned partial one, clips
// both rules, global alpha, blend modes, save/restore, transform and
// setTransform, fillRect, strokeRect, clearRect, and the fill and stroke of
// each of 2000 translucent circles. Then the count it answers: all of a good
// list, and where an unknown opcode or a short tail stops it. Exits 0 when
// every expectation held.

const { native: n } = require('..');

let failed = 0;
const fail = (msg, ...rest) => {
  console.error('draw-list:', msg, ...rest);
  failed++;
};
const ok = (cond, msg, ...rest) => {
  if (!cond) fail(msg, ...rest);
};

const OP = {
  save: 0, restore: 1, setTransform: 2, transform: 3,
  beginPath: 4, moveTo: 5, lineTo: 6, quadTo: 7, curveTo: 8,
  closePath: 9, rect: 10, ellipse: 11,
  fill: 12, stroke: 13, clip: 14,
  fillColor: 15, strokeColor: 16,
  lineWidth: 17, lineCap: 18, lineJoin: 19, miterLimit: 20, lineDash: 21,
  globalAlpha: 22, blendMode: 23,
  fillRect: 24, strokeRect: 25, clearRect: 26,
};
const CAPS = ['butt', 'round', 'square'];
const JOINS = ['miter', 'round', 'bevel'];
const BLENDS = [
  'source-over', 'source-in', 'source-out', 'source-atop',
  'destination-over', 'destination-in', 'destination-out', 'destination-atop',
  'lighter', 'copy', 'xor', 'multiply', 'screen', 'overlay', 'darken',
  'lighten', 'color-dodge', 'color-burn', 'hard-light', 'soft-light',
  'difference', 'exclusion', 'hue', 'saturation', 'color', 'luminosity',
];

const W = 160;
const H = 120;
const SCALE = 2;

/** a scene's commands as [name, ...operands] → a Float64Array */
function encode(cmds) {
  const out = [];
  for (const [name, ...args] of cmds) {
    if (name === 'lineDash') {
      const [segs, offset] = args;
      out.push(OP.lineDash, segs.length, offset, ...segs);
    } else out.push(OP[name], ...args);
  }
  return new Float64Array(out);
}

/** the same commands through the per-call verbs */
function perCall(s, cmds) {
  for (const [name, ...a] of cmds) {
    switch (name) {
      case 'save': n.ctxSave(s); break;
      case 'restore': n.ctxRestore(s); break;
      // the verbs have no setTransform: from a fresh surface, the matrix
      // over the base one is a transform of it
      case 'setTransform': n.ctxTransform(s, ...a); break;
      case 'transform': n.ctxTransform(s, ...a); break;
      case 'beginPath': n.ctxBeginPath(s); break;
      case 'moveTo': n.ctxMoveTo(s, ...a); break;
      case 'lineTo': n.ctxLineTo(s, ...a); break;
      case 'quadTo': n.ctxQuadTo(s, ...a); break;
      case 'curveTo': n.ctxCurveTo(s, ...a); break;
      case 'closePath': n.ctxClosePath(s); break;
      case 'rect': n.ctxRect(s, ...a); break;
      case 'ellipse': {
        const [x, y, rx, ry, rot, start, end, ccw] = a;
        if (rx === ry && rot === 0) n.ctxArc(s, x, y, rx, start, end, !!ccw);
        else if (rot === 0 && Math.abs(end - start) >= 2 * Math.PI)
          n.ctxEllipse(s, x, y, rx, ry);
        else {
          // canvas's ellipse(), as react-x11 drew it before: a unit arc
          // under the ellipse's own matrix
          n.ctxSave(s);
          n.ctxTranslate(s, x, y);
          n.ctxRotate(s, rot);
          n.ctxScale(s, rx, ry);
          n.ctxArc(s, 0, 0, 1, start, end, !!ccw);
          n.ctxRestore(s);
        }
        break;
      }
      case 'fill': n.ctxFill(s, a[0] === 1); break;
      case 'stroke': n.ctxStroke(s); break;
      case 'clip': n.ctxClip(s, a[0] === 1); break;
      case 'fillColor': n.ctxSetFillColor(s, ...a); break;
      case 'strokeColor': n.ctxSetStrokeColor(s, ...a); break;
      case 'lineWidth': n.ctxSetLineWidth(s, a[0]); break;
      case 'lineCap': n.ctxSetLineCap(s, CAPS[a[0]]); break;
      case 'lineJoin': n.ctxSetLineJoin(s, JOINS[a[0]]); break;
      case 'lineDash': n.ctxSetLineDash(s, a[0], a[1]); break;
      case 'globalAlpha': n.ctxSetGlobalAlpha(s, a[0]); break;
      case 'blendMode': n.ctxSetBlendMode(s, BLENDS[a[0]]); break;
      case 'fillRect': n.ctxFillRect(s, ...a); break;
      case 'strokeRect': n.ctxStrokeRect(s, ...a); break;
      case 'clearRect': n.ctxClearRect(s, ...a); break;
      default: throw new Error(`no per-call verb for ${name}`);
    }
  }
}

const pixels = (s) => Buffer.from(n.ctxGetImageData(s, 0, 0, W * SCALE, H * SCALE));

/** draw `cmds` both ways; they must match each other byte for byte */
function same(label, cmds) {
  const a = n.createSurface(W * SCALE, H * SCALE, SCALE);
  const b = n.createSurface(W * SCALE, H * SCALE, SCALE);
  const list = encode(cmds);
  const ran = n.ctxDrawList(a, list);
  perCall(b, cmds);
  ok(ran === cmds.length, `${label}: ran ${ran} of ${cmds.length}`);
  const pa = pixels(a);
  const pb = pixels(b);
  let diff = 0;
  let first = -1;
  for (let i = 0; i < pa.length; i++)
    if (pa[i] !== pb[i]) {
      diff++;
      if (first < 0) first = i;
    }
  ok(diff === 0, `${label}: ${diff} bytes differ, first at pixel`, first >> 2);
  let inked = 0;
  for (let i = 3; i < pa.length; i += 4) if (pa[i]) inked++;
  ok(inked > 0, `${label}: drew nothing, so proved nothing`);
  n.releaseSurface?.(a);
  n.releaseSurface?.(b);
  return pa;
}

const scaled = ['setTransform', SCALE, 0, 0, SCALE, 0, 0];

same('fills', [
  scaled,
  ['fillColor', 0.9, 0.2, 0.1, 1],
  ['beginPath'],
  ['moveTo', 10, 10], ['lineTo', 70, 15], ['quadTo', 80, 60, 40, 70],
  ['curveTo', 20, 60, 0, 40, 10, 10], ['closePath'],
  ['fill', 0],
  // a ring both ways round: nonzero fills the hole, evenodd leaves it
  ['beginPath'], ['rect', 90, 10, 60, 50], ['rect', 105, 25, 30, 20],
  ['fillColor', 0.1, 0.4, 0.9, 0.7], ['fill', 1],
  ['beginPath'], ['rect', 90, 65, 60, 50], ['rect', 105, 80, 30, 20],
  ['fill', 0],
  // lineTo on an empty path is a moveTo
  ['beginPath'], ['lineTo', 10, 80], ['lineTo', 60, 85], ['lineTo', 30, 115],
  ['fillColor', 0.2, 0.7, 0.3, 0.5], ['fill', 0],
]);

same('strokes', [
  scaled,
  ['strokeColor', 0.1, 0.1, 0.6, 0.8],
  ...[0, 1, 2].flatMap((cap) => [
    ['lineCap', cap], ['lineJoin', cap], ['lineWidth', 6 + cap * 2],
    ['beginPath'],
    ['moveTo', 15 + cap * 50, 15], ['lineTo', 45 + cap * 50, 30],
    ['lineTo', 15 + cap * 50, 45],
    ['stroke'],
  ]),
  ['lineDash', [8, 4, 2, 4], 3], ['lineCap', 1], ['lineWidth', 3],
  ['beginPath'], ['moveTo', 10, 60], ['curveTo', 50, 40, 100, 100, 150, 60],
  ['stroke'],
  ['lineDash', [], 0], ['lineCap', 0], ['lineJoin', 0], ['lineWidth', 5],
  ['strokeRect', 20, 80, 50, 25],
  ['lineDash', [5, 5], 0],
  ['strokeRect', 90, 80, 50, 25],
]);

// a miter limit under the angle's own ratio cuts the point off, which is a
// bevel join: no per-call verb sets one, so it is checked against that
{
  const sharp = (join, limit) => [
    scaled,
    ['strokeColor', 0, 0, 0, 1], ['lineWidth', 10], ['lineJoin', join],
    ...(limit ? [['miterLimit', limit]] : []),
    ['beginPath'], ['moveTo', 20, 100], ['lineTo', 80, 10], ['lineTo', 140, 100],
    ['stroke'],
  ];
  const limited = same('bevel join', sharp(2, 0));
  const a = n.createSurface(W * SCALE, H * SCALE, SCALE);
  ok(n.ctxDrawList(a, encode(sharp(0, 1))) === 10, 'miter limit: ran it all');
  ok(pixels(a).equals(limited), 'miter limit 1: draws a bevel join');
  const mitered = n.createSurface(W * SCALE, H * SCALE, SCALE);
  n.ctxDrawList(mitered, encode(sharp(0, 0)));
  ok(!pixels(mitered).equals(limited), 'the default limit: draws a miter');
}

same('ellipses', [
  scaled,
  ['fillColor', 0.8, 0.3, 0.6, 0.6], ['strokeColor', 0, 0, 0, 1],
  ['lineWidth', 2],
  // a whole circle, a partial arc each way, a whole ellipse, a turned
  // partial one after a moveTo it joins with a line
  ['beginPath'], ['ellipse', 30, 30, 20, 20, 0, 0, Math.PI * 2, 0],
  ['fill', 0], ['stroke'],
  ['beginPath'], ['ellipse', 80, 30, 20, 20, 0, 0.3, 2.2, 0], ['stroke'],
  ['beginPath'], ['ellipse', 130, 30, 20, 20, 0, 0.3, 2.2, 1], ['stroke'],
  ['beginPath'], ['ellipse', 40, 85, 30, 15, 0, 0, Math.PI * 2, 0],
  ['fill', 0], ['stroke'],
  ['beginPath'], ['moveTo', 90, 110],
  ['ellipse', 120, 85, 30, 14, 0.6, 0.2, 4.5, 0],
  ['closePath'], ['fill', 0], ['stroke'],
]);

same('clips', [
  scaled,
  ['save'],
  ['beginPath'], ['ellipse', 40, 60, 35, 35, 0, 0, Math.PI * 2, 0],
  ['ellipse', 40, 60, 15, 15, 0, 0, Math.PI * 2, 0],
  ['clip', 1],
  ['fillColor', 0.1, 0.5, 0.2, 1], ['fillRect', 0, 0, W, H],
  ['restore'],
  ['save'],
  ['beginPath'], ['rect', 90, 20, 60, 80], ['rect', 100, 40, 40, 40],
  ['clip', 0],
  ['fillColor', 0.6, 0.1, 0.2, 1], ['fillRect', 0, 0, W, H],
  ['restore'],
  // outside every clip once restored
  ['fillColor', 0, 0, 1, 1], ['fillRect', 0, 110, W, 10],
]);

same('alpha, blend and transforms', [
  scaled,
  ['fillColor', 0.9, 0.6, 0.1, 1], ['fillRect', 10, 10, 140, 100],
  ['globalAlpha', 0.5],
  ['save'],
  ['transform', 0.8, 0.3, -0.3, 0.8, 60, 10],
  ['fillColor', 0.1, 0.3, 0.9, 1], ['fillRect', 0, 0, 50, 50],
  ['restore'],
  ['blendMode', 11],
  ['fillColor', 0.2, 0.8, 0.8, 1],
  ['beginPath'], ['ellipse', 100, 70, 40, 40, 0, 0, Math.PI * 2, 0],
  ['fill', 0],
  ['blendMode', 6], ['globalAlpha', 1],
  ['fillRect', 20, 80, 30, 30],
  ['blendMode', 0],
  ['clearRect', 120, 10, 30, 20],
]);

// a chart's scatter: a translucent circle each, filled and stroked
{
  let seed = 1;
  const rnd = () => ((seed = (seed * 16807) % 2147483647) / 2147483647);
  const cmds = [scaled, ['lineWidth', 1]];
  for (let i = 0; i < 2000; i++) {
    const x = rnd() * W;
    const y = rnd() * H;
    const r = 2 + rnd() * 4;
    cmds.push(
      ['fillColor', rnd(), rnd(), rnd(), 0.5],
      ['strokeColor', rnd(), rnd(), rnd(), 0.8],
      ['beginPath'], ['ellipse', x, y, r, r, 0, 0, Math.PI * 2, 0],
      ['fill', 0], ['stroke'],
    );
  }
  same('2000 translucent circles', cmds);
}

// the count: a run stops at an opcode it does not know, or one whose
// operands run past the end, having drawn what came before
{
  const s = n.createSurface(20, 20, 1);
  ok(n.ctxDrawList(s, new Float64Array([])) === 0, 'an empty list runs none');
  ok(n.ctxDrawList(s, new Float64Array([0, 1, 4, 99, 0, 1])) === 3,
     'an unknown opcode stops it');
  ok(n.ctxDrawList(s, new Float64Array([0, 1, 0.5])) === 2,
     'a fractional opcode stops it');
  ok(n.ctxDrawList(s, new Float64Array([4, 5, 1])) === 1,
     'operands past the end stop it');
  ok(n.ctxDrawList(s, new Float64Array([21, 3, 0, 1, 2])) === 0,
     'a dash whose lengths run past the end stops it');
  ok(n.ctxDrawList(s, new Float64Array([21, 0, 0, 4])) === 2,
     'a solid dash is two operands');
  ok(n.ctxDrawList(s, new Float64Array([23, 400, 4])) === 2,
     'an unknown blend mode is passed over, not stopped at');
  n.ctxDrawList(s, new Float64Array([15, 1, 0, 0, 1, 24, 0, 0, 5, 5, 0]));
  ok(n.ctxGetImageData(s, 2, 2, 1, 1)[3] === 255, 'what ran before the stop drew');
  let threw = false;
  try {
    n.ctxDrawList(s, [0, 1]);
  } catch {
    threw = true;
  }
  ok(threw, 'a plain array is refused');
}

if (failed) {
  console.error(`draw-list: ${failed} failed`);
  process.exit(1);
}
console.log('draw-list: ok');
