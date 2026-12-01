'use strict';
// fontFromData reads a face and installs nothing (windowkit/appkit#92):
// reading a font a caller holds as bytes must not make that file answer
// CoreText's name matching for the rest of the process.
//
// Checked: after `fontFromData`, `fontByPostScriptName` of the face's name is
// null, `listFonts({ family })` is empty and `matchFont({ families: [family] })`
// answers some other face; the handle still works — `cgFontWithSize` of its
// `cg` lays out at the face's own advances; and a second build with the same
// PostScript name gets a handle of its own, while name matching still finds
// neither. The face is built here, in memory, under a family no machine has
// installed. Exits 0 when every expectation held.

const { native: n } = require('..');

let failed = 0;
const fail = (msg, ...rest) => {
  console.error('font-from-data:', msg, ...rest);
  failed++;
};
const ok = (cond, msg, ...rest) => {
  if (!cond) fail(msg, ...rest);
};
const near = (a, b, tol = 0.01) => Math.abs(a - b) <= tol;

const { buildFace } = require('./build-face');

// --- reading installs nothing --------------------------------------------------

const family = 'Appkit Unregistered Test';
const postScriptName = 'AppkitUnregisteredTest-Regular';

// the name answers nothing before any bytes are read — else the rest proves nothing
ok(n.fontByPostScriptName(postScriptName, 14) === null, 'the test face is already installed');

const info = n.fontFromData(buildFace({ family, postScriptName, advances: [600, 400] }));
ok(info && info.cg, 'fontFromData reads the built face', info);
ok(info.familyName === family, 'it reports the family', info.familyName);
ok(info.postScriptName === postScriptName, 'and the PostScript name', info.postScriptName);
ok(info.weight === 400 && info.italic === false, 'and a regular weight, upright', info.weight, info.italic);

const unfound = (when) => {
  ok(n.fontByPostScriptName(postScriptName, 14) === null, `${when}: fontByPostScriptName finds the face`);
  const rows = n.listFonts({ family });
  ok(rows.length === 0, `${when}: listFonts lists the family`, rows);
  const matched = n.fontMetrics(n.matchFont({ families: [family], size: 14, weight: 400 })).postScriptName;
  ok(matched !== postScriptName, `${when}: matchFont answers the face for its family`, matched);
};
unfound('after fontFromData');

// --- the handle needs none of it -----------------------------------------------

const width = (cg, text) => n.createLayout({ spans: [{ text, font: n.cgFontWithSize(cg, 14) }] }).width;
ok(near(width(info.cg, 'A'), 8.4), "the handle lays 'A' out at its own advance", width(info.cg, 'A'));
ok(near(width(info.cg, 'AB'), 14), "and 'AB' at the two advances'", width(info.cg, 'AB'));

// --- a second build, the same PostScript name -----------------------------------

const other = n.fontFromData(buildFace({ family, postScriptName, advances: [300, 700] }));
ok(other && other.postScriptName === postScriptName, 'a second build with the same name reads', other);
ok(near(width(other.cg, 'A'), 4.2), 'its handle is its own', width(other.cg, 'A'));
ok(near(width(info.cg, 'A'), 8.4), 'and the first handle is unchanged', width(info.cg, 'A'));
unfound('after a second build');

if (failed) {
  console.error(`font-from-data: ${failed} expectation(s) failed`);
  process.exit(1);
}
console.log('font-from-data: ok');
