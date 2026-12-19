'use strict';
// The NSAccessibility mirror (accessibility.mm): a tree pushed with
// axUpdate, read back through the attribute API an AX client's requests land
// on — in-process, which needs no Accessibility permission. Exits 0 when
// every expectation held.
//
// Checked: the window's children are the mirror's top-level elements, an
// ignored element's children promoted in its place; roles, subroles,
// labels, values, ranges and states read as pushed; frames come back in
// screen coordinates (bottom-left) through the window, and follow it when it
// moves with no push; hit testing reaches the frontmost element; the focused
// element; actions advertised only where pushed, and each performed one
// crosses as `ax-action`; settable value and focus cross the same way; a
// text field's characters, selection, lines and the bounds of a range;
// a table's rows, columns and cells, and an outline's disclosure levels; a
// later update replacing fields and removing elements; axActive after a
// read; announce's answer; axClear. Then the same verbs from a worker
// (threaded mode), with the reads through their callback form.

const assert = require('assert');
const fs = require('fs');
const { Worker, isMainThread } = require('worker_threads');
const { native } = require('..');

const say = (s) => fs.writeSync(2, `accessibility: ${s}\n`);

// press 1, increment 2, decrement 4, setValue 8, focus 16, expand 128, select 256
const tree = (extra = {}) => ({
  root: [1, 20, 30],
  focused: 3,
  nodes: [
    // an unlabelled layout box: ignored, its children promoted
    { id: 1, parent: 0, children: [2, 3, 4, 5], role: 'AXGroup', ignored: true, x: 0, y: 0, width: 300, height: 200 },
    { id: 2, parent: 1, children: [], role: 'AXButton', label: 'Press me', actions: 1 | 16, focusable: true, x: 10, y: 10, width: 80, height: 24 },
    {
      id: 3, parent: 1, children: [], role: 'AXSlider', label: 'Volume', value: 40, min: 0, max: 100,
      valueDescription: '40 percent', actions: 2 | 4 | 8 | 16, focusable: true, focused: true,
      x: 100, y: 10, width: 120, height: 24,
    },
    { id: 4, parent: 1, children: [], role: 'AXCheckBox', subrole: 'AXSwitch', label: 'Notifications', value: 1, actions: 1, x: 10, y: 40, width: 40, height: 20 },
    {
      id: 5, parent: 1, children: [], role: 'AXTextArea', label: 'Note', value: 'one\ntwo', actions: 8 | 16,
      x: 10, y: 70, width: 200, height: 40,
      text: {
        editable: true, multiline: true, selectionStart: 5, selectionEnd: 5,
        lines: [
          { start: 0, length: 4, x: 12, y: 72, width: 30, height: 16, stops: [0, 8, 16, 24, 30] },
          { start: 4, length: 3, x: 12, y: 88, width: 24, height: 16, stops: [0, 8, 16, 24] },
        ],
      },
    },
    // a table: two rows of two cells, the first row headers
    { id: 20, parent: 0, children: [21, 24], role: 'AXTable', label: 'People', x: 0, y: 120, width: 200, height: 40 },
    { id: 21, parent: 20, children: [22, 23], role: 'AXRow', rowIndex: 0, x: 0, y: 120, width: 200, height: 20 },
    { id: 22, parent: 21, children: [], role: 'AXCell', header: true, columnIndex: 0, label: 'Name', x: 0, y: 120, width: 100, height: 20 },
    { id: 23, parent: 21, children: [], role: 'AXCell', header: true, columnIndex: 1, label: 'Age', x: 100, y: 120, width: 100, height: 20 },
    { id: 24, parent: 20, children: [25, 26], role: 'AXRow', rowIndex: 1, selected: true, actions: 256, x: 0, y: 140, width: 200, height: 20 },
    { id: 25, parent: 24, children: [], role: 'AXCell', columnIndex: 0, label: 'Ada', x: 0, y: 140, width: 100, height: 20 },
    { id: 26, parent: 24, children: [], role: 'AXCell', columnIndex: 1, label: '36', x: 100, y: 140, width: 100, height: 20 },
    // an outline: a parent row, expanded, and its child
    { id: 30, parent: 0, children: [31], role: 'AXOutline', label: 'Files', x: 200, y: 0, width: 100, height: 40 },
    { id: 31, parent: 30, children: [32], role: 'AXRow', subrole: 'AXOutlineRow', label: 'src', level: 0, expanded: true, actions: 128, x: 200, y: 0, width: 100, height: 20 },
    { id: 32, parent: 31, children: [], role: 'AXRow', subrole: 'AXOutlineRow', label: 'index.js', level: 1, x: 200, y: 20, width: 100, height: 20 },
    ...(extra.nodes ?? []),
  ],
  removed: extra.removed ?? [],
});

// Run the checks with `read(fn, ...args)` answering a read verb: inline in
// pump mode, through its callback on a worker.
async function check({ win, number, read, events, until, settle, label }) {
  const ids = (list) => list.map((e) => e.id);

  native.axUpdate(win, tree());
  await settle();

  // the tree a client sees: the ignored box gone, its children in its place
  assert.deepStrictEqual(ids(await read('axRead', win, 0, 'AXChildren').then((c) => c.filter((e) => e.id))), [2, 3, 4, 5, 20, 30], `${label}: window children`);
  assert.strictEqual(await read('axRead', win, 2, 'AXRole'), 'AXButton');
  assert.strictEqual(await read('axRead', win, 2, 'AXDescription'), 'Press me');
  assert.deepStrictEqual(await read('axRead', win, 2, 'AXParent'), { window: true }, `${label}: a promoted child's parent is the window`);
  assert.strictEqual(await read('axRead', win, 4, 'AXSubrole'), 'AXSwitch');
  assert.strictEqual(await read('axRead', win, 4, 'AXValue'), 1);
  assert.strictEqual(await read('axRead', win, 3, 'AXValue'), 40);
  assert.strictEqual(await read('axRead', win, 3, 'AXMinValue'), 0);
  assert.strictEqual(await read('axRead', win, 3, 'AXMaxValue'), 100);
  assert.strictEqual(await read('axRead', win, 3, 'AXValueDescription'), '40 percent');
  assert.strictEqual(await read('axRead', win, 3, 'AXFocused'), true);
  assert.deepStrictEqual(await read('axFocused', win), { id: 3 }, `${label}: focused element`);

  // frames: screen coordinates, through the window
  const content = native.windowState(number);
  const frame = await read('axRead', win, 2, 'AXFrame');
  const screenTop = (await read('listScreens'))[0].height;
  assert.strictEqual(frame.x, content.x + 10, `${label}: frame x`);
  assert.strictEqual(frame.width, 80);
  // bottom-left screen y of the element's bottom edge
  assert.strictEqual(frame.y, screenTop - (content.y + 10 + 24), `${label}: frame y`);

  // hit testing: the slider's middle
  assert.deepStrictEqual(await read('axHitTest', win, 150, 20), { id: 3 }, `${label}: hit test`);
  assert.deepStrictEqual(await read('axHitTest', win, 250, 30), { id: 32 }, `${label}: hit test in an outline`);

  // actions: only those pushed are advertised
  const button = await read('axNames', win, 2);
  assert.ok(button.actions.includes('AXPress'), `${label}: button presses`);
  assert.ok(!button.actions.includes('AXIncrement'), `${label}: button does not increment`);
  assert.ok(!button.actions.includes('AXPick'), `${label}: pick is a menu item's, not a button's`);
  assert.ok(!button.attributes.includes('AXNumberOfCharacters'), `${label}: button is not text`);
  const slider = await read('axNames', win, 3);
  assert.ok(slider.actions.includes('AXIncrement') && slider.actions.includes('AXDecrement'));
  assert.ok(slider.settable.includes('AXValue'), `${label}: slider value settable`);

  const seen = events.length;
  assert.strictEqual(await read('axPerform', win, 2, 'AXPress'), true);
  assert.strictEqual(await read('axPerform', win, 3, 'AXIncrement'), true);
  assert.strictEqual(await read('axSet', win, 3, 'AXValue', 55), true);
  assert.strictEqual(await read('axSet', win, 2, 'AXFocused', true), true);
  assert.strictEqual(await read('axPerform', win, 4, 'AXIncrement'), false, `${label}: unadvertised action refused`);
  await until(() => events.slice(seen).filter((e) => e.type === 'ax-action').length >= 4, 'four ax-actions');
  const actions = events.slice(seen).filter((e) => e.type === 'ax-action');
  assert.deepStrictEqual(actions.map((e) => [e.id, e.action]), [[2, 'press'], [3, 'increment'], [3, 'setValue'], [2, 'focus']]);
  assert.strictEqual(actions[2].value, 55);
  assert.ok(typeof actions[0].windowNumber === 'number' && actions[0].windowNumber > 0);

  // text
  assert.strictEqual(await read('axRead', win, 5, 'AXNumberOfCharacters'), 7);
  assert.deepStrictEqual(await read('axRead', win, 5, 'AXSelectedTextRange'), { location: 5, length: 0 });
  assert.strictEqual(await read('axRead', win, 5, 'AXInsertionPointLineNumber'), 1);
  assert.strictEqual(await read('axRead', win, 5, 'AXLineForIndex', 2), 0);
  assert.deepStrictEqual(await read('axRead', win, 5, 'AXRangeForLine', 1), { location: 4, length: 3 });
  assert.strictEqual(await read('axRead', win, 5, 'AXStringForRange', { location: 4, length: 3 }), 'two');
  const bounds = await read('axRead', win, 5, 'AXBoundsForRange', { location: 5, length: 2 });
  assert.strictEqual(bounds.x, content.x + 12 + 8, `${label}: bounds x from the stops`);
  assert.strictEqual(bounds.width, 16, `${label}: bounds width from the stops`);
  assert.ok((await read('axNames', win, 5)).settable.includes('AXSelectedTextRange'));
  const before = events.length;
  await read('axSet', win, 5, 'AXSelectedTextRange', { location: 1, length: 2 });
  await until(() => events.slice(before).some((e) => e.action === 'setSelection'), 'setSelection');
  const sel = events.slice(before).find((e) => e.action === 'setSelection');
  assert.deepStrictEqual([sel.start, sel.length], [1, 2]);

  // tables
  assert.deepStrictEqual(ids(await read('axRead', win, 20, 'AXRows')), [21, 24], `${label}: table rows`);
  assert.deepStrictEqual(ids(await read('axRead', win, 20, 'AXSelectedRows')), [24]);
  const columns = await read('axRead', win, 20, 'AXColumns');
  assert.strictEqual(columns.length, 2, `${label}: synthesized columns`);
  assert.deepStrictEqual(await read('axRead', win, 20, 'AXCellForColumnAndRow', [1, 1]), { id: 26 });
  assert.deepStrictEqual(await read('axRead', win, 26, 'AXColumnIndexRange'), { location: 1, length: 1 });
  assert.deepStrictEqual(await read('axRead', win, 26, 'AXRowIndexRange'), { location: 1, length: 1 });
  assert.deepStrictEqual(ids(await read('axRead', win, 26, 'AXColumnHeaderUIElements')), [23]);
  assert.strictEqual(await read('axRead', win, 24, 'AXIndex'), 1);

  // outlines
  assert.deepStrictEqual(ids(await read('axRead', win, 30, 'AXRows')), [31, 32], `${label}: outline rows flat`);
  assert.strictEqual(await read('axRead', win, 32, 'AXDisclosureLevel'), 1);
  assert.strictEqual(await read('axRead', win, 31, 'AXDisclosing'), true);
  assert.deepStrictEqual(await read('axRead', win, 32, 'AXDisclosedByRow'), { id: 31 });
  assert.deepStrictEqual(ids(await read('axRead', win, 31, 'AXDisclosedRows')), [32]);

  // a later update: a field replaced, an element gone
  native.axUpdate(win, {
    nodes: [{ id: 3, parent: 1, children: [], role: 'AXSlider', label: 'Volume', value: 60, min: 0, max: 100, actions: 2 | 4, x: 100, y: 10, width: 120, height: 24 }],
    removed: [4],
  });
  native.axUpdate(win, { nodes: [{ ...tree().nodes[0], children: [2, 3, 5] }] });
  await settle();
  assert.strictEqual(await read('axRead', win, 3, 'AXValue'), 60, `${label}: value replaced`);
  assert.ok(!(await read('axNames', win, 3)).settable.includes('AXValue'), `${label}: setValue withdrawn`);
  assert.deepStrictEqual(ids((await read('axRead', win, 0, 'AXChildren')).filter((e) => e.id)), [2, 3, 5, 20, 30]);

  // read lately, so active and listening
  assert.strictEqual(native.axActive(win), true, `${label}: active after reads`);
  assert.strictEqual(native.axListening(), true, `${label}: listening after reads`);
  assert.strictEqual(native.axAnnounce(win, 'Saved', false), true, `${label}: announce while listening`);

  native.axClear(win);
  await settle();
  assert.deepStrictEqual((await read('axRead', win, 0, 'AXChildren')).filter((e) => e.id), [], `${label}: cleared`);
}

if (isMainThread && !process.env.AX_THREADED) {
  (async () => {
    native.initApp();
    const events = [];
    native.setBackendEventCallback((ev) => events.push(ev));
    const win = native.createWindow2({ width: 300, height: 200, x: 120, y: 140, title: 'accessibility' });
    native.showWindow(win, false);
    for (let i = 0; i < 20; i++) native.pump2();
    const read = async (fn, ...args) => native[fn](...args);
    const settle = async () => native.pump2();
    const until = async (pred, what) => {
      for (let i = 0; i < 200 && !pred(); i++) {
        native.pump2();
        await new Promise((r) => setTimeout(r, 5));
      }
      if (!pred()) throw new Error(`timed out waiting for ${what}`);
    };
    await check({ win, number: native.windowNumber(win), read, events, until, settle, label: 'pump' });

    // the window moved, and nothing was pushed: the frame follows it
    native.axUpdate(win, tree());
    native.pump2();
    const at = native.axRead(win, 2, 'AXFrame');
    native.setWindowFrame(win, 220, 140, null, null);
    for (let i = 0; i < 10; i++) native.pump2();
    const moved = native.axRead(win, 2, 'AXFrame');
    assert.strictEqual(moved.x - at.x, 100, 'the frame follows a moved window');
    say('pump mode: ok');

    // the same from a worker
    const { spawnSync } = require('child_process');
    const r = spawnSync(process.execPath, [__filename], { env: { ...process.env, AX_THREADED: '1' }, stdio: 'inherit' });
    if (r.status !== 0) process.exit(1);
    say('ok');
    process.exit(0);
  })().catch((e) => {
    say(`FAIL ${e.stack}`);
    process.exit(1);
  });
} else if (isMainThread) {
  native.initApp();
  new Worker(__filename).on('error', (e) => say(`worker error ${e.stack}`));
  const code = native.runMain();
  process.exit(code === 0 ? 0 : 1);
} else {
  (async () => {
    const events = [];
    let waiters = [];
    native.connect((batch) => {
      events.push(...batch);
      waiters = waiters.filter((c) => !c());
    });
    const until = (pred, what, ms = 5000) =>
      new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`timed out waiting for ${what}`)), ms);
        const c = () => {
          if (!pred()) return false;
          clearTimeout(timer);
          resolve();
          return true;
        };
        if (!c()) waiters.push(c);
      });
    const win = native.createWindow2({ width: 300, height: 200, x: 120, y: 140, title: 'accessibility (worker)' });
    native.showWindow(win, false);
    await until(() => events.some((e) => e.type === 'window-created'), 'window-created');
    await new Promise((r) => setTimeout(r, 100));
    const read = (fn, ...args) =>
      fn === 'listScreens'
        ? Promise.resolve(native[fn](...args))
        : new Promise((resolve) => native[fn](...args, resolve));
    // a read's callback lands after every command queued before it
    const settle = () => read('axRead', win, 0, 'AXRole');
    const number = events.find((e) => e.type === 'window-created').windowNumber;
    await check({ win, number, read, events, until, settle, label: 'worker' });
    say('threaded mode: ok');
    native.requestExit(0);
  })().catch((e) => {
    say(`FAIL ${e.stack}`);
    native.requestExit(1);
  });
}
