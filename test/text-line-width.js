'use strict';
// A line's width leaves out the white space it ends on (`createLayout`'s
// `width`, and each line's). The space hangs past the line, as ntk measures
// it and as CSS has it; CoreText counts it in, so a paragraph ending in a
// space measured a space wider here than on X11, a box sized to it grew by
// one, and every wrapped line counted the space it broke at.
//
// Checked: text measures the same with one trailing space, several, a tab,
// a line break or none, and a no-break space it ends on is measured, as CSS
// measures it;
// each line of a wrapped paragraph is as wide as its words laid out alone; a
// line of nothing but spaces is 0 wide; a line ending in a no-break space is
// aligned by its width, right to left too; a word too wide for the line breaks
// between its clusters, and runs on whole where not even one fits, or always
// with `overflowWrap: 'normal'`; flush right still sets each line's
// ink against the edge; and nothing drawn changes. Exits 0 when every
// expectation held.

const { native: n } = require('..');

let failed = 0;
const fail = (msg, ...rest) => {
  console.error('text-line-width:', msg, ...rest);
  failed++;
};
const ok = (cond, msg, ...rest) => {
  if (!cond) fail(msg, ...rest);
};
const near = (a, b, eps = 1e-6) => Math.abs(a - b) <= eps;

const font = n.matchFont({ families: ['Arial'], size: 20 });
const layoutOf = (text, extra = {}) =>
  n.createLayout({ spans: [{ text, font }], ...extra });

// --- trailing space ------------------------------------------------------------

const bare = layoutOf('ab');
for (const text of ['ab ', 'ab   ', 'ab\t', 'ab\n', 'ab \n']) {
  const spaced = layoutOf(text);
  ok(near(spaced.width, bare.width), 'a trailing space is not measured', JSON.stringify(text), spaced.width, bare.width);
  ok(near(spaced.lines[0].width, bare.lines[0].width), 'nor in its line', JSON.stringify(text));
}
const blank = layoutOf('   ');
ok(near(blank.lines[0].width, 0) && near(blank.width, 0), 'a line of spaces is 0 wide', blank.width);

// --- a no-break space -------------------------------------------------------------
// is not white space a line hangs: CSS measures it wherever it stands, and
// CTLineGetTrailingWhitespaceWidth counted it in with the spaces.

const nbsp = layoutOf('\u00a0ab').width - bare.width;
ok(nbsp > 1, 'the face has a no-break space', nbsp);
ok(near(layoutOf('ab\u00a0').width, bare.width + nbsp, 0.01), 'a trailing no-break space is measured', layoutOf('ab\u00a0').width, bare.width + nbsp);
ok(near(layoutOf('ab\u00a0 ').width, bare.width + nbsp, 0.01), 'and a space after it still hangs', layoutOf('ab\u00a0 ').width);

// --- wrapped ---------------------------------------------------------------------

const text = 'alpha beta gamma delta epsilon';
const wrapped = layoutOf(text, { maxWidth: 120 });
ok(wrapped.lines.length >= 3, 'the paragraph wraps', wrapped.lines.length);
let widest = 0;
for (const line of wrapped.lines) {
  const words = text.slice(line.start, line.end).trimEnd();
  const alone = layoutOf(words).width;
  ok(near(line.width, alone, 1e-3), 'a wrapped line is as wide as its words', JSON.stringify(words), line.width, alone);
  widest = Math.max(widest, line.width);
}
ok(near(wrapped.width, widest), 'and the paragraph as its widest line');

const right = layoutOf(text, { maxWidth: 120, align: 1 });
for (const line of right.lines) {
  ok(Math.abs(line.x + line.width - 120) < 0.5, 'flush right sets the ink against the edge', line.x, line.width);
}

// a no-break space a line ends on is set against the edge too, measured as it
// is: CTLineGetPenOffsetForFlush hung it with the spaces, and react-x11 draws
// an inline box's end padding as one, so a right-aligned line with end padding
// was set a padding further right than its width (WPT's
// css-view-transitions/inline-with-offset-from-containing-block)
for (const align of [1, 0.5]) {
  for (const t of ['ab\u00a0', 'ab\u00a0\u00a0', 'ab\u00a0 ']) {
    const set = layoutOf(t, { maxWidth: 120, align });
    const line = set.lines[0];
    ok(near(line.x, align * (120 - line.width), 0.01), 'a line ending in a no-break space is aligned by its width', align, JSON.stringify(t), line.x, line.width);
  }
  for (const t of ['ab', 'ab ', 'ab  ']) {
    const line = layoutOf(t, { maxWidth: 120, align }).lines[0];
    ok(near(line.x, align * (120 - bare.width), 0.01), 'and one ending in spaces as before', align, JSON.stringify(t), line.x);
  }
}
const rtlNbsp = layoutOf('\u05e9\u05dc\u05d5\u05dd\u00a0', { maxWidth: 120, align: 1, rtl: true }).lines[0];
ok(near(rtlNbsp.x + rtlNbsp.width, 120, 0.01), 'right to left, the no-break space stays inside the edge', rtlNbsp.x, rtlNbsp.width);

// --- a word too wide for its line -------------------------------------------------
// breaks between its clusters where some of it fits, as ntk breaks it. Where not
// even its first cluster fits, CoreText gave the line that one cluster anyway,
// and at a width of 1 — how a layout is asked for its longest word — a word came
// out a letter a line. It runs on to the next place a line may break instead, as
// ntk lets it and as CSS has it.

const glued = layoutOf('ab\u00a0cd', { maxWidth: 1 });
ok(glued.lines.length === 1, 'a word with no break in it is one line', glued.lines.length);
ok(near(glued.width, layoutOf('ab\u00a0cd').width), 'as wide as it is');
const each = layoutOf('ab cdef', { maxWidth: 1 });
ok(each.lines.length === 2, 'a line a word', each.lines.length);
ok(near(each.width, layoutOf('cdef').width), 'and the paragraph as its longest word', each.width);
const split = layoutOf('abcdefghijklmnop', { maxWidth: 40 });
ok(split.lines.length > 1, 'a word part of which fits still breaks inside it', split.lines.length);
for (const line of split.lines) {
  ok(line.width <= 40 + 1e-6, 'each piece fits', line.width);
}

// `overflowWrap: 'normal'` cuts no word, as CSS's `overflow-wrap: normal` and
// ntk's option of the name: a word wider than the line runs on past its end,
// whole, wherever its first cluster fits — CoreText cut "target1" in a 30px
// line after "targ" (WPT's css-anchor-position/position-anchor-001)
const linesOf = (t, maxWidth, extra = {}) =>
  layoutOf(t, { maxWidth, ...extra }).lines.map((l) => t.slice(l.start, l.end));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const whole = { overflowWrap: 'normal' };
ok(same(linesOf('abcdefghijklmnop', 40, whole), ['abcdefghijklmnop']), 'a word too wide is not cut', linesOf('abcdefghijklmnop', 40, whole));
ok(same(linesOf('ab abcdefghijklmnop cd', 40, whole), ['ab ', 'abcdefghijklmnop ', 'cd']), 'and goes on a line of its own', linesOf('ab abcdefghijklmnop cd', 40, whole));
ok(same(linesOf('ab\u00a0abcdefghij cd', 40, whole), ['ab\u00a0abcdefghij ', 'cd']), 'a no-break space joins it to what is before it', linesOf('ab\u00a0abcdefghij cd', 40, whole));
ok(same(linesOf('ab cd ef gh', 40, whole), linesOf('ab cd ef gh', 40)), 'words that fit break where they did', linesOf('ab cd ef gh', 40, whole));
ok(same(linesOf('ab cdef', 1, whole), ['ab ', 'cdef']), 'and at a width of 1 it is a word a line', linesOf('ab cdef', 1, whole));
ok(same(linesOf('abcdefghijklmnop', 40, { overflowWrap: 'break-word' }), linesOf('abcdefghijklmnop', 40)), "'break-word' is the default");

// --- drawn -------------------------------------------------------------------------

const pixels = (layout) => {
  const s = n.createSurface(80, 40, 1);
  n.ctxClearRect(s, 0, 0, 80, 40);
  n.ctxSetFillColor(s, 0, 0, 0, 1);
  n.drawLayout(s, layout.handle, 2, 4);
  const out = Buffer.from(n.ctxGetImageData(s, 0, 0, 80, 40));
  n.releaseSurface(s);
  return out;
};
ok(pixels(layoutOf('ab ')).equals(pixels(bare)), 'a trailing space draws nothing');

if (failed) {
  console.error(`text-line-width: ${failed} expectation(s) failed`);
  process.exit(1);
}
console.log('text-line-width: ok');
