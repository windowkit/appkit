'use strict';
// A family macOS would download is no family to match (fontAvailable):
// asking AppKit or CoreText for one by name, in a process with an NSApp, puts
// up "<app> needs to download the font …" and holds the call until someone
// answers it, so a page whose font stack named Hei stopped its process.
//
// Checked: fontAvailable answers for installed families and PostScript names
// in any case, and not for a name nobody has; and, for the first family the
// system's catalog of downloadable fonts lists that this machine lacks, that
// listFonts and fontByPostScriptName find none of it, and that matchFont of
// it, ahead of Menlo, in an app with a window, answers Menlo at once — in a
// child process, which is killed if the call is held. Exits 0 when every
// expectation held.

const { spawnSync } = require('child_process');
const fs = require('fs');
const { native: n } = require('..');

let failed = 0;
const ok = (cond, msg, ...rest) => {
  if (cond) return;
  console.error('font-download:', msg, ...rest);
  failed++;
};

if (process.argv[2] === '--match') {
  // the child: an app, a window, and the match the prompt would hold
  n.initApp();
  const win = n.createWindow2({ width: 160, height: 100, title: 'font-download', x: 40, y: 40 });
  n.showWindow(win, true);
  for (const t = Date.now(); Date.now() - t < 200; ) n.pump2();
  const font = n.matchFont({ families: [process.argv[3], 'Menlo'], size: 14 });
  process.stdout.write(n.fontMetrics(font).familyName);
  process.exit(0);
}

// --- installed names -----------------------------------------------------------

ok(n.fontAvailable('Menlo'), 'Menlo is installed');
ok(n.fontAvailable('menlo'), 'a family in any case');
ok(n.fontAvailable('Menlo-Regular'), 'a PostScript name');
ok(!n.fontAvailable('Appkit Nobody Has This'), 'a name nobody has');
ok(!n.fontAvailable(''), 'no name');

// --- a family the system would download -----------------------------------------

const catalog = '/System/Library/AssetsV2/com_apple_MobileAsset_Font8/com_apple_MobileAsset_Font8.xml';
let downloadable = null;
try {
  const xml = fs.readFileSync(catalog, 'utf8');
  const names = new Set();
  for (const m of xml.matchAll(/<key>FontFamilyName<\/key>\s*<string>([^<]+)<\/string>/g)) {
    names.add(m[1]);
  }
  downloadable = [...names].find((name) => !n.fontAvailable(name)) ?? null;
} catch {
  // no catalog on this machine
}

if (downloadable === null) {
  console.log('font-download: no downloadable family missing here; skipping the match');
} else {
  ok(n.listFonts({ family: downloadable }).length === 0, 'listFonts has no faces of', downloadable);
  ok(n.fontByPostScriptName(downloadable, 14) === null, 'nor fontByPostScriptName');
  const child = spawnSync(process.execPath, [__filename, '--match', downloadable], {
    encoding: 'utf8',
    timeout: 15000,
  });
  ok(child.signal === null, `matchFont of ${downloadable} was held (a download prompt?)`, child.signal);
  ok(child.stdout === 'Menlo', `matchFont of ${downloadable} moved on to Menlo`, child.stdout, child.stderr);
}

if (failed) process.exit(1);
console.log('font-download: ok', downloadable ? `(${downloadable})` : '');
