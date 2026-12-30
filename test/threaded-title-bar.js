'use strict';
// The title bar overlay from a worker (threaded mode): the geometry arrives
// as window-titlebar after window-created, and drag areas set from here are
// answered on the UI thread, so a press on one reaches the worker as
// window-drag-press. Exits 0 when every expectation held.

const assert = require('assert');
const fs = require('fs');
const { Worker, isMainThread } = require('worker_threads');
const { native } = require('..');

// a worker's console goes through the parked main thread's loop
const say = (s) => fs.writeSync(2, `threaded-title-bar: ${s}\n`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

if (isMainThread) {
  native.initApp();
  new Worker(__filename).on('error', () => {});
  const code = native.runMain();
  if (code !== 0) say(`FAIL: runMain returned ${code}`);
  else say('OK');
  process.exit(code === 0 ? 0 : 1);
} else {
  run().then(
    () => native.requestExit(0),
    (e) => {
      say(`FAIL ${e && e.stack ? e.stack : e}`);
      native.requestExit(1);
    },
  );
}

async function run() {
  const events = [];
  native.connect((batch) => events.push(...batch));
  const until = async (pred, what, ms = 5000) => {
    for (const deadline = Date.now() + ms; Date.now() < deadline; ) {
      const hit = events.find(pred);
      if (hit) return hit;
      await sleep(20);
    }
    throw new Error(`timed out waiting for ${what}: ${events.map((ev) => ev.type)}`);
  };

  const win = native.createWindow2({
    width: 360,
    height: 240,
    title: 'threaded-title-bar',
    x: 140,
    y: 160,
    titleBar: { overlay: true, height: 40 },
  });
  const told = await until((ev) => ev.type === 'window-titlebar', 'the geometry');
  assert.strictEqual(told.handle, win, 'it names the window');
  assert.strictEqual(told.titleBar.height, 40);
  assert.ok(told.titleBar.buttons.width > 0);
  const at = events.findIndex((ev) => ev.type === 'window-created');
  assert.ok(at >= 0 && at < events.indexOf(told), 'after window-created');

  native.setWindowDragRegions(win, [{ x: 0, y: 0, width: 360, height: 40, drag: true }]);
  native.showWindow(win, false);
  await until((ev) => ev.type === 'window-shown', 'the window');
  await sleep(200);
  assert.deepStrictEqual(native.getWindowFrame(win).titleBar, told.titleBar);

  const press = async (x, y) => {
    events.length = 0;
    native.postMouseEvent(win, 'down', x, y);
    native.postMouseEvent(win, 'up', x, y);
    await sleep(300);
    return events.map((ev) => ev.type).filter((t) => /mousedown|mouseup|window-drag-press/.test(t));
  };
  assert.deepStrictEqual(await press(200, 20), ['window-drag-press']);
  assert.deepStrictEqual(await press(200, 120), ['mousedown', 'mouseup']);

  events.length = 0;
  native.setWindowTitleBar(win, null);
  const off = await until((ev) => ev.type === 'window-titlebar', 'the change');
  assert.strictEqual(off.titleBar, null);
  native.destroyWindow2(win);
}
