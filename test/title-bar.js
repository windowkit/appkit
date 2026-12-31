'use strict';
// The title bar overlay, in pump mode: createWindow2's titleBar puts the
// content under the title bar with the window buttons centred in the height
// asked for, and they stay there through a resize and a change of title;
// setWindowTitleBar changes it on a live window; a press on a drag area goes
// out as window-drag-press and not as a press, one on a window button goes
// nowhere, and a double-click zooms. Exits 0 when every expectation held.

const assert = require('assert');
const { execFileSync } = require('child_process');
const { native } = require('..');

const fail = (msg, ...rest) => {
  console.error('title-bar:', msg, ...rest);
  process.exit(1);
};

native.initApp();
const events = [];
native.setBackendEventCallback((ev) => events.push(ev));

const settle = (ms) => {
  for (const deadline = Date.now() + ms; Date.now() < deadline; ) native.pump2();
};
const make = (titleBar) => {
  const win = native.createWindow2({
    width: 360,
    height: 240,
    title: 'title-bar',
    x: 120,
    y: 140,
    titleBar,
  });
  native.showWindow(win, false);
  settle(200);
  return win;
};
const bar = (win) => native.getWindowFrame(win).titleBar;
// as far in as they are down, and a point more; 16 tall, 20 apart
const centred = (height) => {
  const y = Math.floor((height - 16) / 2);
  return { x: y + 1, y, width: 54, height: 16 };
};
// macOS 26 draws other buttons; these numbers are the ones up to 15
const major = Number(execFileSync('sw_vers', ['-productVersion']).toString().split('.')[0]);
const expectBar = (win, height, what) => {
  const got = bar(win);
  assert.ok(got, `${what}: no titleBar`);
  assert.strictEqual(got.height, height, `${what}: height`);
  assert.ok(got.buttons, `${what}: no buttons`);
  if (major < 16) assert.deepStrictEqual(got.buttons, centred(height), what);
  else assert.ok(Math.abs(got.buttons.y + got.buttons.height / 2 - height / 2) <= 1, what);
};

try {
  native.pump2(); // one dequeue first: an event posted before the app's first is dropped

  // --- a window of its own title bar says nothing --------------------------
  const plain = make(undefined);
  assert.strictEqual(bar(plain), null);
  assert.strictEqual(native.getWindowFrame(plain).height, 240);
  native.destroyWindow2(plain);

  // --- the heights, and what keeps them ------------------------------------
  const system = make({ overlay: true });
  expectBar(system, 28, 'the system height');
  native.destroyWindow2(system);

  const win = make({ overlay: true, height: 40 });
  assert.strictEqual(native.getWindowFrame(win).height, 240, 'the content is what was asked');
  expectBar(win, 40, 'at creation');
  native.setWindowFrame(win, null, null, 500, 300);
  settle(300);
  expectBar(win, 40, 'after a resize');
  native.setWindowTitle(win, 'another title');
  settle(200);
  expectBar(win, 40, 'after a new title');

  events.length = 0;
  native.setWindowTitleBar(win, { overlay: true, height: 52 });
  settle(100);
  expectBar(win, 52, 'raised');
  const told = events.filter((ev) => ev.type === 'window-titlebar');
  assert.strictEqual(told.length, 1, 'one window-titlebar for one change');
  assert.strictEqual(told[0].titleBar.height, 52);

  events.length = 0;
  native.setWindowTitleBar(win, null);
  settle(200);
  assert.strictEqual(bar(win), null, 'back to the system bar');
  // the content keeps its size, and the frame grows around it
  assert.strictEqual(native.getWindowFrame(win).height, 300, 'the content is below the bar again');
  assert.ok(events.some((ev) => ev.type === 'window-titlebar' && ev.titleBar === null));
  native.setWindowTitleBar(win, { overlay: true, height: 40 });
  settle(200);
  expectBar(win, 40, 'and over it again');

  // --- presses --------------------------------------------------------------
  const press = (x, y, clicks = 1) => {
    events.length = 0;
    native.postMouseEvent(win, 'down', x, y, clicks);
    native.postMouseEvent(win, 'up', x, y, clicks);
    settle(150);
    return events.map((ev) => ev.type).filter((t) => /mousedown|mouseup|window-drag-press/.test(t));
  };

  // nothing declared yet: the whole bar moves the window, and only the bar
  assert.deepStrictEqual(press(200, 20), ['window-drag-press'], 'the bar, undeclared');
  assert.deepStrictEqual(press(200, 120), ['mousedown', 'mouseup'], 'below the bar');

  native.setWindowDragRegions(win, [
    { x: 0, y: 0, width: 500, height: 40, drag: true },
    { x: 100, y: 0, width: 80, height: 40, drag: false }, // a tab
    { x: 0, y: 200, width: 500, height: 40, drag: true }, // and a footer
  ]);
  assert.deepStrictEqual(press(300, 20), ['window-drag-press'], 'a drag area');
  assert.deepStrictEqual(press(140, 20), ['mousedown', 'mouseup'], 'a tab in the bar');
  assert.deepStrictEqual(press(300, 220), ['window-drag-press'], 'a drag area below the bar');
  const at = events.find((ev) => ev.type === 'window-drag-press');
  assert.strictEqual(at.x, 300);
  assert.strictEqual(at.y, 220);

  native.setWindowDragRegions(win, []);
  assert.deepStrictEqual(press(300, 20), ['mousedown', 'mouseup'], 'none declared');

  // a window button is AppKit's: the delegate refuses the close and says so
  const { buttons } = bar(win);
  assert.deepStrictEqual(press(buttons.x + 7, buttons.y + 8), [], 'a window button');
  assert.ok(events.some((ev) => ev.type === 'window-close-request'), 'and it was pressed');

  // --- the double-click -----------------------------------------------------
  let preference = '';
  try {
    preference = execFileSync('defaults', ['read', '-g', 'AppleActionOnDoubleClick'], {
      stdio: ['ignore', 'pipe', 'ignore'],
    }).toString().trim();
  } catch {} // unset: zoom
  native.setWindowDragRegions(win, null);
  assert.strictEqual(native.getWindowFrame(win).zoomed, false);
  press(300, 20, 2);
  settle(600);
  if (preference !== 'None' && preference !== 'Minimize') {
    assert.strictEqual(native.getWindowFrame(win).zoomed, true, 'a double-click zooms');
    expectBar(win, 40, 'zoomed');
  }

  // --- full screen ----------------------------------------------------------
  // the bar is AppKit's there, sliding in over the content, so there are no
  // buttons to keep clear of; the layout is back on the way out
  native.setWindowZoomed(win, false);
  native.activateApp();
  settle(600);
  const full = (on) => {
    events.length = 0;
    native.setWindowFullScreen(win, on);
    const done = () =>
      events.some((ev) => ev.type === 'window-fullscreen' && ev.phase === 'end');
    for (const deadline = Date.now() + 8000; Date.now() < deadline && !done(); ) {
      native.pump2();
    }
    assert.ok(done(), `full screen ${on} did not end`);
    settle(500);
    return events.filter((ev) => ev.type === 'window-titlebar').map((ev) => ev.titleBar);
  };
  const entering = full(true);
  assert.deepStrictEqual(bar(win), { height: 40, buttons: null }, 'in full screen');
  assert.deepStrictEqual(press(300, 20), ['mousedown', 'mouseup'], 'nothing to move there');
  assert.deepStrictEqual(entering.at(-1), { height: 40, buttons: null }, 'and said so');
  const leaving = full(false);
  expectBar(win, 40, 'out of full screen');
  assert.ok(leaving.at(-1).buttons, 'and said so');
  native.destroyWindow2(win);
} catch (e) {
  fail(e && e.stack ? e.stack : e);
}
console.log('title-bar OK');
process.exit(0);
