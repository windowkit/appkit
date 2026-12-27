'use strict';
// The current path through the text verbs. canvas keeps the path across a
// clip and across text, so a caller that clips to a rect draws its text with
// that rect still the context's path. CoreText draws a COLR glyph's layers by
// filling the context's path with the glyph added to it, so the whole rect
// took the layer's colour: a text in a clipped box came out on a solid ground
// of it. Outlines of one colour were not affected.
//
// Checked, for drawLayout, ctxDrawGlyphs and drawLayoutGradient: the glyph is
// drawn, nothing else of a rect left as the path is, and the path is still
// there after, for a fill to take. Exits 0 when every expectation held.

const { native: n } = require('..');

let failed = 0;
const fail = (msg, ...rest) => {
  console.error('text-path:', msg, ...rest);
  failed++;
};
const ok = (cond, msg, ...rest) => {
  if (!cond) fail(msg, ...rest);
};

// A COLR font made here: 'a' is one layer, a square from 100 to 600 units of
// 1000, in the palette's one colour, red.
const u16 = (...v) => v.flatMap((x) => [(x >> 8) & 0xff, x & 0xff]);
const u32 = (...v) => v.flatMap((x) => u16(x >>> 16, x & 0xffff));
const tag = (s) => [...s].map((c) => c.charCodeAt(0));
const utf16 = (s) => u16(...tag(s));

function colorFont() {
  // one contour of four on-curve points, clockwise
  const square = [
    ...u16(1, 100, 0, 600, 500, 3, 0),
    1, 1, 1, 1,
    ...u16(100, 0, 500, 0),
    ...u16(0, 500, 0, -500),
  ];
  while (square.length % 4) square.push(0);
  const names = ['Path Probe', 'Regular', 'Path Probe Regular', 'PathProbe-Regular'];
  const ids = [1, 2, 4, 6];
  let at = 0;
  const records = names.flatMap((s, i) => {
    const r = u16(3, 1, 0x409, ids[i], s.length * 2, at);
    at += s.length * 2;
    return r;
  });
  const tables = {
    // glyphs: .notdef, 'a', and the layer 'a' is drawn with
    COLR: [...u16(0, 1), ...u32(14, 20), ...u16(1, 1, 0, 1, 2, 0)],
    CPAL: [...u16(0, 1, 1, 1), ...u32(14), ...u16(0), 0, 0, 255, 255],
    'OS/2': [
      ...u16(4, 700, 400, 5, 0, 650, 600, 0, 75, 650, 600, 0, 350, 50, 250, 0),
      0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
      ...u32(1, 0, 0, 0),
      ...tag('TEST'),
      ...u16(0x40, 97, 97, 800, -200, 0, 800, 200),
      ...u32(1, 0),
      ...u16(500, 700, 0, 32, 1),
    ],
    cmap: [
      ...u16(0, 1, 3, 1),
      ...u32(12),
      ...u16(4, 32, 0, 4, 4, 1, 0),
      ...u16(97, 0xffff, 0, 97, 0xffff, 1 - 97, 1, 0, 0),
    ],
    glyf: [...square, ...square],
    head: [
      ...u32(0x00010000, 0x00010000, 0, 0x5f0f3cf5),
      ...u16(3, 1000),
      ...u32(0, 0, 0, 0),
      ...u16(0, 0, 1000, 800, 0, 8, 2, 0, 0),
    ],
    hhea: [...u32(0x00010000), ...u16(800, -200, 0, 700, 0, 0, 600, 1, 0, 0, 0, 0, 0, 0, 0, 3)],
    hmtx: u16(700, 0, 700, 100, 700, 100),
    loca: u16(0, 0, square.length / 2, square.length),
    maxp: [...u32(0x00010000), ...u16(3, 4, 1, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0)],
    name: [...u16(0, names.length, 6 + names.length * 12), ...records, ...names.flatMap(utf16)],
    post: [...u32(0x00030000, 0), ...u16(-100, 50), ...u32(0, 0, 0, 0, 0)],
  };
  const tags = Object.keys(tables).sort();
  let offset = 12 + tags.length * 16;
  const dir = [];
  const data = [];
  for (const t of tags) {
    const padded = [...tables[t]];
    while (padded.length % 4) padded.push(0);
    dir.push(...tag(t), ...u32(0, offset, tables[t].length));
    offset += padded.length;
    data.push(...padded);
  }
  return Buffer.from([...u32(0x00010000), ...u16(tags.length, 0, 0, 0), ...dir, ...data]);
}

const made = n.fontFromData(colorFont());
ok(made, 'CoreText reads the font made here');
const font = n.cgFontWithSize(made.cg, 40);

const W = 80;
const px = (s, x, y) => Array.from(n.ctxGetImageData(s, x, y, 1, 1));
const red = (p) => p[0] > 200 && p[1] < 60 && p[2] < 60 && p[3] === 255;

const layout = n.createLayout({ spans: [{ text: 'a', font }] }).handle;
const inked = n.createLayout({ spans: [{ text: 'a', font }] }).handle;
const glyph = n.fontShapeText(font, 'a').runs[0].glyphs;
const verbs = {
  drawLayout: (s) => n.drawLayout(s, layout, 20, 10),
  drawLayoutGradient: (s) =>
    n.drawLayoutGradient(s, inked, 20, 10, 0, 0, W, 0, [0, 1, 0, 0, 1, 1, 1, 0, 0, 1]),
  ctxDrawGlyphs: (s) => {
    n.ctxSetFillColor(s, 0, 0, 0, 1);
    n.ctxDrawGlyphs(s, [
      { font, glyphs: glyph, positions: Float64Array.from([20, 42]) },
    ]);
  },
};

for (const [name, draw] of Object.entries(verbs)) {
  const s = n.createSurface(W, W, 1);
  n.ctxSave(s);
  n.ctxBeginPath(s);
  n.ctxRect(s, 0, 0, W, 60);
  n.ctxClip(s);
  draw(s);
  ok(red(px(s, 32, 30)), `${name}: the glyph is drawn`, px(s, 32, 30));
  ok(px(s, 5, 5)[3] === 0, `${name}: the rest of the path is not`, px(s, 5, 5));
  n.ctxSetFillColor(s, 0, 1, 0, 1);
  n.ctxFill(s);
  ok(px(s, 5, 5)[1] === 255 && px(s, 5, 5)[3] === 255, `${name}: the path is still there`, px(s, 5, 5));
  n.ctxRestore(s);
}

if (failed) process.exit(1);
console.log('text-path: ok');
