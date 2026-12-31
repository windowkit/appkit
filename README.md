# @windowkit/appkit

A **retained-mode AppKit backend for Node.js**: Core Animation (CALayer)
layer trees, CoreText layout and drawing, IOSurface presentation, NSMenu,
native control bezels and the privacy (TCC) authorizations. It is the macOS
half of [react-x11][react-x11].
Instead of immediate-mode draw calls, you build a persistent tree of layers, mutate their
properties, and let the macOS WindowServer composite on the GPU — with implicit animations
and correct retina handling for free.

Built as a drawing-backend experiment for [react-x11]-style reconcilers: React elements map
1:1 to layers, and `commitUpdate` becomes `layer.set(props)`.

```bash
npm install   # builds the native addon (macOS only, needs Xcode CLT)
npm run demo  # hover/click the cards; press "q" to quit
```

## What the demo shows

- **CALayer tree** — frame/bounds/position, backgroundColor, cornerRadius, borderWidth,
  shadows, opacity, zPosition, `masksToBounds` clipping
- **Implicit animations** — hover/click a card: plain `layer.set({...})` property changes
  animate at 0.25s automatically
- **CATransaction** — the orange ball tweens over 1.1s with easeInEaseOut just by grouping
  a `position` change in a transaction
- **Explicit CABasicAnimation** — the spinner runs two infinite animations
  (`transform.rotation.z` + `strokeEnd`) entirely in the render server; they stay smooth
  even if the JS thread stalls
- **CATextLayer** — retina-crisp text composited by the WindowServer
- **CoreText** — glyphs measured (`CTLine`) and rasterized (`CTFramesetter` → `CGImage`)
  then set as `layer.contents`, i.e. the glyph-atlas path
- **CAGradientLayer + layer.mask** — the footer is a gradient masked by a text layer
- **CAShapeLayer** — CGPath commands, stroke/fill, dash patterns, animatable `strokeEnd`
- **Hit testing** — native `-[CALayer hitTest:]` mapped back to JS wrapper objects
- **Events** — mouse/keyboard from the NSApp event pump delivered to a JS callback
- **Native controls** — push buttons (incl. accent-filled default), checkboxes, radios,
  popup buttons, sliders, and switches rendered by AppKit itself and composited as layer
  contents; fully interactive (pressed states, toggles, slider drag) and re-renderable in
  dark/light appearance (the "Light / Dark" button flips all of them live)

## How it runs

Node's main thread *is* the process main thread on macOS, so the addon owns
`NSApplication` directly. In pump mode, the default, nobody calls `[NSApp run]`; instead JS
drives an event pump (`nextEventMatchingMask:` with `distantPast`) off a `setInterval`.
Core Animation animations execute in the render server, so their smoothness is
independent of the pump cadence — the JS timer only affects input latency. Threaded mode
(below) turns this around: the main thread stays in `[NSApp run]` and JS moves to a
Worker.

The window uses a **layer-hosting** `NSView` (we own the whole CALayer tree) with
`isFlipped = YES`, which makes AppKit give the hosted layer a top-left origin
(`geometryFlipped`) — coordinates match what a UI toolkit expects. Two flip gotchas are
handled in native code: `hitTest:` still takes bottom-up points, and
`renderInContext:` ignores `geometryFlipped` entirely (snapshots therefore capture the
window's real composited pixels via `CGWindowListCreateImage`, which needs no
screen-recording permission for the process's own windows).

## Threaded mode: AppKit on the main thread, JS on a worker

Pump mode has two costs. Input waits for the next tick, up to 8 ms. And every modal loop
AppKit runs — live resize, menu tracking, a drag, `runModal` — runs *inside* `pump2()`,
so timers, sockets and even microtasks wait for the gesture to end (a drag once held a
25 ms interval for 31 s, sidorares/react-x11#484). Threaded mode (windowkit/appkit#49)
swaps the roles: the process main thread parks in a real `[NSApp run]` for the life of the
app, and the renderer's JS runs on a `worker_threads` Worker, which no AppKit loop can
reach. Pump mode stays the default; calling `runMain()` is the switch.

```js
// main.js — the process main thread
const { Worker } = require('node:worker_threads');
const { native } = require('@windowkit/appkit');
native.initApp();
new Worker('./renderer.js');
const code = native.runMain(); // returns when the run ends
process.exit(code ?? 0);       // only this thread may end the process

// renderer.js — the worker
const { native } = require('@windowkit/appkit');
native.connect((batch) => {
  for (const ev of batch) {
    if (ev.type === 'signal') process.emit(ev.signal); // SIGINT never reaches a Worker
    else route(ev);
  }
});
// ...and when the app is done:
native.requestExit(0);
```

| verb | |
| --- | --- |
| `runMain()` | The process main thread only. Returns the code `requestExit` gave; `null` when the connected environment ended without asking (its own `process.exit`, which in a Worker ends only the worker, or an uncaught error); `128 + n` for a signal with nobody connected to hear it. |
| `connect(onEvents)` | From the renderer's thread, one environment at a time. `onEvents(batch)` gets an array of the same event objects pump mode's callback gets one by one. |
| `requestExit(code)` | Any thread. Ends the run; `runMain` returns `code`. |
| `threaded()` | `runMain` is running. |
| `windowState(windowNumber)` | `getWindowFrame`'s shape for a `createWindow2` window, from the published copy (below); `null` for no such window. Any thread, either mode. |
| `activationPolicy()` | The published activation policy. |
| `pingUI(tag)`, `postModalLoop('menu' \| 'modal', ms)` | Test hooks: a command answered by `ui-pong { tag, mode, drained }` from the UI thread, and a pop-up menu's tracking or an `NSAlert`'s `runModal`, ended by a timer and bracketed by `modal-loop-begin` / `modal-loop-end`. |

**Events out.** Every producer builds a plain record (never a JS object off its thread).
With the channel open, records are appended to one queue, and the first append after a
delivery makes one threadsafe call. The worker takes the whole queue as one batch, so a
worker busy for 200 ms gets what it missed together. Consecutive `mousemove` in one window
folds to the latest position before it crosses. Whatever is emitted before `connect` —
the launch's URL, input that arrived while the worker started — is the first batch. A
delivery runs in a callback scope, so a microtask queued inside `onEvents` runs right
after it. An exception thrown from `onEvents`, or from any callback the bridge answers
through, is that environment's uncaught exception: `process.on('uncaughtException')` sees
it, and with no handler the worker ends, and with it the run. The channel holds the
worker's loop open while any window or status item
exists, and lets it go when none does, so an app with nothing on screen can end.

**Commands in.** The command queue is a version-0 `CFRunLoopSource` on the main run loop, in
`kCFRunLoopCommonModes`, so it is drained during menu tracking (`NSEventTrackingRunLoopMode`),
`runModal` (`NSModalPanelRunLoopMode`) and live resize too. Each drain applies its
batch inside one `CATransaction` with implicit actions off. A command that starts a modal
loop runs from a run-loop callout of its own once its drain is done, so the rest of the
batch never waits behind the gesture.

**The verbs from a worker** (windowkit/appkit#51). The verbs are the same in both modes.
Each runs inline on the main thread, as it always has, and is queued from any other
thread. From a worker, what changes is the shape of what a verb returns, because JS never
waits on the UI thread (`test/threaded-verbs.js` covers each row):

| from a worker | verbs |
| --- | --- |
| unchanged, on the calling thread | surfaces and video surfaces, every `ctx*` (`ctxDrawSymbol` included), layouts and fonts, `symbolSize`, `pasteboardTypeForMIME`, `pasteboardTypeInfo`, `contentTypeFor`, `colorSpace`, `lastInputMs`, `axActive`, `axListening`, `axAnnounce` (its answer; the post is queued) |
| a command, answering nothing | `initApp`, `setActivationPolicy`, `setAppName`, `activateApp`, `showWindow`, `hideWindow`, `setWindowFrame`, `setWindowTitle`, `setWindowTitleBar`, `setWindowDragRegions`, `setWindowMinMax`, `setWindowFullScreen`, `setWindowZoomed`, `setWindowMiniaturized`, `setWindowIgnoresMouseEvents`, `invalidateWindowShadow`, `destroyWindow2`, `setCursor`, `setCursorImage`, `setMainMenu`, `setDockMenu`, `setDockBadge`, `cancelUserAttention`, `setStatusItem`, `setStatusItemMenu`, `removeStatusItem`, `registerDropTypes`, `setDropResponse`, `pasteboardWriteText`, `pasteboardWrite`, `pasteboardClear`, `cancelPanel`, `cancelPopUpMenu`, `axUpdate`, `axFocusChanged`, `axClear`; the test posts `postMouseEvent`, `postKeyEvent`, `postAppleEvent`, `postAccessibilityDisplayChange` |
| a handle at the call | `createWindow2`, followed by `window-created { handle, windowNumber }`; every event about the window, input included, carries `handle`, so `ev.handle === win` |
| | `windowRootLayer`, allocated with the window |
| | `createStatusItem`: its clicks carry the handle, and it is held until `removeStatusItem` |
| | `requestUserAttention`: a bridge id |
| | `openPanel` / `savePanel`: the answer through the callback, as before |
| | `popUpMenu`: the menu opens from a callout of its own, and answers through the callback |
| the published copy | `getWindowFrame`, `windowIsVisible`, `windowNumber` (all `null` until the window is made), `listScreens`, `accessibilityDisplayOptions`, `activationPolicy`, `appInfo`, `pasteboardChangeCount` |
| a callback, the last argument | `pasteboardReadText`, `snapshotWindow`, `snapshotStatusItem`, `windowNumberAtPoint`, `mainMenuInfo`, `dockMenuInfo`, `statusItemInfo`, `activateMenuItem`, `activateDockMenuItem`, `activateStatusItemMenuItem`, `popUpMenuInfo`, `activatePopUpMenuItem`, `clickStatusItem`, `axRead`, `axNames`, `axPerform`, `axSet`, `axHitTest`, `axFocused`, `dragItems`, `dragItemData`, `dragItemString`, `postDragEvent`. On the main thread each still answers synchronously when no callback is given. |
| events | `beginDrag`: `drag-session-began`, or `drag-session-ended` with nothing dropped. Its `provide` is a TypeError; give every value up front. |

A few verbs behave differently from a worker:
- **`setDropResponse`** cannot answer the `draggingEntered:` that is running as its event
  crosses. It sets the standing answer for what follows. To make up for it, a drop carries
  `items: [{ types, strings }]`, its text and URL representations read in.
- **An app-modal panel** can be cancelled with `cancelPanel`, because the queue drains
  inside `runModal`.
- **`sampleScreenColor` and a location permission request** make their AppKit calls on the
  UI thread.
- **`pump2` and the first-generation API** (`createWindow`, `pump`, `setEventCallback`,
  `closeWindow`, `windowScale`, `windowContentSize`, `hitTest`, `drawControl`,
  `appearanceIsDark`) throw off the main thread.

**Frames from a worker** (windowkit/appkit#52). Pixels stay on the renderer's thread:
drawing into surfaces, CoreText and `ctxGetImageData` all work there. Layer changes go to
the UI thread, a frame at a time (`test/threaded-frames.js`):

- **One batch per frame.** Between `txBegin` and `txCommit` on a worker, the layer verbs
  record into that thread's frame batch. These are `createLayer` and its kinds, `set*Props`,
  `addSublayer`, `removeFromSuperlayer`, `addAnimation`, `removeAnimation` and
  `removeAllAnimations`, `setContentsImage`, `setLayerContentsIOSurface` and `surfaceToLayer`.
  The outermost `txCommit` posts the batch as one command. The UI thread applies it in the
  order it was recorded, in one commit, with `txBegin`'s options (`disableActions`,
  `duration`, `timing`) as pump mode would have them. A layer verb outside any `txBegin` is a
  command of its own, with actions on, as in pump mode's implicit transaction.
- **Layers are handles answered at the call.** The `CALayer` is made on the UI thread when
  the frame applies, so no layer is touched by two threads. `addAnimation` still answers its
  duration at the call, and `presentationValue` takes a callback.
- **Buffers change hands by event.** `surfaceToLayer` takes the bitmap at the call, so later
  drawing does not reach the frame already posted. `setLayerContentsIOSurface` flips when
  the frame applies. The renderer must not draw into the buffer the flip replaced until
  either `surface-released { id }` names it, sent once the frame has been committed, or
  `surfaceIsInUse(surface)` answers false.

**The live-resize handshake** (windowkit/appkit#53). In pump mode a resize stays in step for
free: `window-resize` runs the renderer inside `windowDidResize:` itself, so the new frame
commits with the moved edge. From a worker the frame comes back later, and without a
handshake the edge moves first while the content catches up a frame or more behind.
`setResizeHandshake(win, { waitMs })` turns the handshake on (`0`, the default, is off):

- When the window's size changes, whether by a live resize or `setWindowFrame`, the UI thread
  sends `window-resize`.
- It then waits, never longer than `waitMs`, for a frame batch committed with that size:
  `txCommit({ width, height })`, the renderer echoing the event's size.
- It applies that batch inline, so the frame lands in the same transaction as the new
  window size.
- Each wait is reported as `resize-handshake { width, height, live, waited, met }`.
- A live resize is bracketed by `window-live-resize { phase: 'begin' | 'end' }`, in both
  modes (windowkit/appkit#63). AppKit calls nothing when the pointer stops or lifts, so the
  end is how a renderer knows to run the measured layout it deferred during the drag. The
  published window state (`getWindowFrame`, `windowState`) carries `liveResize` too.

**Window states.** What the title bar's buttons do to a window can be asked for and is
reported back:

- `setWindowFullScreen(win, on)` takes a window into a full-screen Space of its own and back,
  as the green button does. The transition is bracketed by
  `window-fullscreen { fullscreen, phase: 'begin' | 'end' }`. The begin comes before the
  animation, so a renderer can take its window chrome away while the window grows rather
  than after it; a transition AppKit could not finish ends with the state it started from.
  AppKit drops a toggle during a transition, so one asked for then is applied when it ends.
  A transition is also a live resize, and comes inside `window-live-resize`'s two ends.
- `setWindowZoomed(win, on)` zooms to the standard frame and back (the green button with
  Option held). AppKit sends nothing for a zoom but the resize, so read it back then.
- `setWindowMiniaturized(win, on)` minimizes to the Dock and back, reported as
  `window-miniaturize { miniaturized }`.
- The published window state carries `fullscreen`, `zoomed` and `miniaturized`.
  `fullscreen` says the target from a transition's begin; `zoomed` is false while full screen.

JS never waits on the UI thread, so the worst case is the deadline. A frame that misses it
shows the last frame at the new size, with the root layer's `backgroundColor` in the newly
exposed edge. The deadline is a strict dispatch timer (`DISPATCH_TIMER_STRICT`, zero
leeway), not a plain timed wait. Under a lower-QoS task policy, as on a CI runner or under
`taskpolicy -c utility`, the kernel coalesces timers: a 15 ms timed wait woke only when the
worker's own 60 ms timer fired.

Measured by `test/threaded-resize.js` on an M1 Pro, with 3 ms of layout per frame and a
50 ms budget:

| | met | waited, p50 |
| --- | --- | --- |
| 20 `setWindowFrame` steps | 20 of 20 | 3.07 ms |
| a live resize (AppKit's own tracking, driven by posted mouse events) | 28 of 28 | 3.11 ms |
| a frame 60 ms late against a 15 ms budget | no | stopped at the deadline, ~16 ms |

**Control bezels** (windowkit/appkit#54). The NSCell or NSControl behind a bezel is made
on the UI thread. Called from a worker, they used to draw correct pixels and then crash the
process at exit.
- `measureControl(params, cb)` answers `cb({ width, height })`.
- `drawControlIntoSurface(surface, params, cb)` draws straight into the worker's surface,
  with nothing copied, and `cb()` says it is done; until then the renderer leaves the
  surface alone.

On the main thread without a callback both answer in the call, as before. Off it, a call
without a callback is a TypeError.

**Published state.** The UI thread keeps a copy, under a lock, of what a renderer reads
back synchronously: each window's content rect, visibility, occlusion, key state and
scale; the screen list; the accessibility display options; the activation policy; and the
pasteboard's change count, polled every 250 ms since another app's write announces
nothing. While `runMain` runs, `listScreens`, `accessibilityDisplayOptions` and
`pasteboardChangeCount` answer from it when called off the main thread. On the main
thread they still ask AppKit live, as in pump mode.

A copy that changes with no event after it is a renderer left waiting, so `showWindow`
sends `window-shown { handle }` once the window is on screen and published. AppKit's own
notifications usually say as much, since the window moves as it is ordered in, but a
window taller than its screen is constrained, resized and moved before it is visible, and
nothing after that says it is shown. A worker that holds the frames of a window it cannot
see waited on that window for good.

**Exit and signals.** Before the run stops, menu tracking is cancelled and an app-modal
loop stopped, since `[NSApp stop:]` only ends the innermost loop. A drag session or a live
resize cannot be ended from code, so the exit waits for the button to come up. While the run lasts,
SIGINT, SIGTERM and SIGHUP are ignored as signals and read through a
`DISPATCH_SOURCE_TYPE_SIGNAL`, each arriving as `signal { signal: 'SIGINT' }`.
`applicationShouldTerminate:` answers Cancel and sends `app-quit-request`, as in pump mode.
A worker's `console.log` and `process.stdout` are forwarded through the main thread's event
loop, which is parked, so write with `fs.writeSync(1, …)` on the worker. `process.exit`
there ends only the worker; ending the app is `requestExit`.

Measured by `test/threaded.js` on an M1 Pro, macOS 15.2, Node 26:

| | |
| --- | --- |
| command + event round trip | 0.06 ms p50, 0.10 ms p95 |
| a microtask queued inside a delivery | ran 0.01 ms later, p50 |
| commands sent during a pop-up menu's tracking | 65 of 65 applied inside `NSEventTrackingRunLoopMode`; the worker's 5 ms timer's worst gap 8.7 ms |
| commands sent during an `NSAlert`'s `runModal` | 80 of 80 applied inside `NSModalPanelRunLoopMode`; worst gap 7.1 ms |

## API sketch

```js
const ca = require('@windowkit/appkit');
const { app, Window, Layer, TextLayer, GradientLayer, ShapeLayer,
        transaction, withoutAnimations } = ca;

const win = new Window({ width: 800, height: 560, title: 'hi' });

const card = new Layer();
card.set({
  frame: [32, 108, 228, 128],           // top-left origin, points (not pixels)
  backgroundColor: [0.98, 0.42, 0.36, 1],
  cornerRadius: 14,
  shadowOpacity: 0.5, shadowRadius: 12, shadowOffset: [0, 6],
});
win.root.add(card);

// implicit animation: just set the property
card.set({ backgroundColor: [0.36, 0.65, 0.98, 1] });

// batched, with custom duration/curve
transaction(() => card.set({ position: [400, 300] }),
            { duration: 1.1, timing: 'easeInEaseOut' });

// no animation (e.g. initial tree construction, reconciler commits)
withoutAnimations(() => card.set({ opacity: 0.5 }));

// explicit animation on any animatable keyPath — from/to, keyframes ('values') or a
// spring ('spring'); a curve by name or by control points; see "Animations"
card.animate('transform.rotation.z',
             { from: 0, to: Math.PI * 2, duration: 1, repeat: Infinity, timing: 'linear' });
card.animate('transform.translation.y',
             { values: [0, -6, 6, -6, 0], duration: 0.3, timing: [0.33, 1, 0.68, 1], id: 'shake' });

// a transform as a whole matrix, CSS's matrix(a, b, c, d, e, f) or matrix3d(…) —
// y grows down, as in CSS; see "Transforms as matrices"
card.set({ transform: { matrix: [0.87, 0.5, -0.5, 0.87, 0, 0] } });

// text, two ways
const label = new TextLayer();
label.set({ frame: [0, 14, 228, 22], contentsScale: win.scale })
     .text({ string: 'hello', fontName: 'HelveticaNeue', fontSize: 15,
             color: [1, 1, 1, 1], align: 'center' });
card.add(label);

const glyphs = ca.text.render({ text: 'CoreText', fontName: 'Menlo',
                                fontSize: 13, color: [1, 1, 1, 1], scale: win.scale });
new Layer().set({ frame: [10, 10, glyphs.width, glyphs.height] }).setImage(glyphs);
ca.text.measure({ text: 'CoreText', fontName: 'Menlo', fontSize: 13 });
// -> { width, ascent, descent, leading }

// masks, gradients, shapes
const g = new GradientLayer();
g.gradient({ colors: [[1, 0, 0, 1], [0, 0, 1, 1]], startPoint: [0, 0.5], endPoint: [1, 0.5] });
g.set({ mask: someTextLayer });

const shape = new ShapeLayer();
shape.shape({ path: [['move', 0, 0], ['line', 50, 80], ['arc', 25, 25, 20, 0, Math.PI, false]],
              strokeColor: [1, 1, 1, 1], lineWidth: 4, lineCap: 'round', fillColor: null });

// input + hit testing
app.onEvent((ev) => {          // mousedown/up/move/drag, wheel, keydown/up
  const layer = win.hitTest(ev.x, ev.y);   // deepest Layer wrapper or null
});

app.run({ onTick: () => { if (!win.visible) process.exit(0); } });

win.snapshot('/tmp/out.png'); // real composited pixels of the window
```

## Animations

Core Animation runs an animation in the render server: the pump's cadence and a busy JS
thread do not touch it. The verbs here are shaped for a renderer that keeps its own model
of what is animating and hands over only the pixels — the layer's model value set under
`disableActions`, an explicit animation carrying the presentation from where it was to
where the model now is (react-x11's
[animation design](https://github.com/sidorares/react-x11/blob/master/docs/architecture/animation.md),
[#29](https://github.com/windowkit/appkit/issues/29)).

```js
// the model goes straight to its target, with no implicit animation…
withoutAnimations(() => card.set({ opacity: 1 }));
// …and an explicit one carries the pixels there
card.animate('opacity', { from: 0, to: 1, duration: 0.2, timing: [0.33, 1, 0.68, 1], id: 'fade' });
// native.addAnimation(layer, keyPath, opts, key) is the same call, and returns the
// duration in seconds — a spring's settling time
```

Three kinds, told apart by which option is present:

| options                                                  | animation             |                                                                                                   |
| -------------------------------------------------------- | --------------------- | ------------------------------------------------------------------------------------------------- |
| `{ from, to, duration }`                                 | `CABasicAnimation`    | `duration` defaults to 0.25s                                                                      |
| `{ values, keyTimes?, timings?, calculationMode? }`      | `CAKeyframeAnimation` | `keyTimes` one per value in 0..1, never decreasing (evenly spaced when omitted); `timings` one curve per segment; `calculationMode` `linear` (default), `discrete`, `paced`, `cubic`, `cubicPaced` |
| `{ spring: { mass, stiffness, damping, initialVelocity } \| true, from, to }` | `CASpringAnimation` | CA's defaults for what is omitted (`true` is all of them); the duration is the settling time unless a `duration` cuts it short |

A value — `from`, `to`, an entry of `values` — is a number, a point `[x, y]`, a colour
`[r, g, b, a]` in sRGB like every colour in this API, or a transform `{ matrix }` /
`{ matrix3d }` (below).

Options every kind takes:

| option        |                                                                                                                                                          |
| ------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `timing`      | a curve name — `linear`, `easeIn`, `easeOut`, `easeInEaseOut`, `default`, or their CSS spellings `ease-in`, `ease-out`, `ease-in-out`, `ease` — or cubic-bezier control points `[x1, y1, x2, y2]`. An unknown name is a `TypeError` |
| `repeat`      | a count, or `Infinity`                                                                                                                                   |
| `autoreverse` | turn around at the end of each pass                                                                                                                      |
| `additive`    | the values are deltas over the model value, and several in flight on one key path sum                                                                    |
| `cumulative`  | each repetition starts where the last ended                                                                                                              |
| `delay`       | seconds before it starts; the layer shows `from` while it waits (`fillMode: backwards`). A negative delay is CSS's: the animation starts that far in and ends that much sooner, a begin time in the past rather than a `timeOffset`, which would wrap a one-shot animation round to its start |
| `speed`, `timeOffset` | `CAMediaTiming`'s; `speed: 0` with a `timeOffset` is an animation paused at that time                                                             |
| `hold`        | keep the final value on screen after the end (`removedOnCompletion: NO`, `fillMode: forwards`) — the model value stays what it was                        |
| `id`          | report the end as a backend event (below)                                                                                                                |

Control points rather than names are what a renderer with its own interpolator needs: the
same four numbers evaluate to the same curve on its side and in the render server, where a
name means whatever each side thinks it means — react-x11's ease-out is
cubic-bezier(0.33, 1, 0.68, 1), and CA's named `easeOut` is (0, 0, 0.58, 1), a fifth of the
range apart at t = 0.35. `transaction(fn, { duration, timing })` takes the same forms.

**Retargeting without reading back.** Set the model to the new target and add an additive
animation `from: old − new, to: 0`: the pixels carry on from wherever the previous animation
had got to, because the previous one is still running and the two sum. That covers every
numeric key path (`opacity`, `position`, `transform.*`, `cornerRadius`, …). A colour cannot
be additive; for that there is `presentationValue`.

**`native.presentationValue(layer, keyPath)`** (`layer.presentationValue(keyPath)`) — the
value the render server is showing for that key path right now, animations applied: a
number, a point or size as `[x, y]`, a rect as `[x, y, w, h]`, a colour as `[r, g, b, a]`, a
transform as its sixteen components; `null` before the layer's first commit. A colour comes
back in sRGB, the space it went in, so it can be handed straight back as a `from` —
but CA interpolates in the display's space, so the components' midpoint there is not this
space's midpoint.

**`native.colorSpace()`** — `'sRGB'`: the space every colour crossing this bridge is in —
a layer's `backgroundColor`, `borderColor` and `shadowColor`, a shape's fill and stroke,
a gradient's stops, an animation's `from`/`to`, a presentation value, a text span's ink
and the surfaces `createSurface` makes. One space, so a colour set on a layer and the
same colour rastered into a surface composite to the same pixels. An IOSurface says it
itself: those `createSurfaceIOSurface` makes and `surfaceFromIOSurfaceID` draws into name
sRGB as their colour space, and `setLayerContentsIOSurface` names one that names none — a
GL target — so a surface presented on a layer is matched to the display as a layer colour
is. Core Animation shows an IOSurface that names no space as the display's own numbers:
until these named theirs, a window presented that way went out on a wide-gamut panel as
the panel's own red, (255, 0, 0) in its space, beside a layer's sRGB red, (234, 51, 35),
and on a monitor with a profile of its own even a grey differed. (Before 0.6 the layer
half was Generic RGB, which the compositor converts on its way to the display: `#dbe7f4`
on a layer showed as (228, 236, 245) beside a surface's (219, 231, 244), and a colour
animation landed on a model value that did not match its own `to`. A caller that draws
both ways — react-x11's layer promotion — feature-detects the verb.) `speed: 0, timeOffset: t` plus a read is how a curve is sampled without
waiting for it, which is how `test/animation.js` checks every curve above.

**Transforms as matrices.** `setLayerProps`' `transform` takes Core Animation's
components — `{ translateX, translateY, rotate, scale, scaleX, scaleY }` — or a whole
matrix, in CSS's two spellings: `{ matrix: [a, b, c, d, e, f] }` is `matrix()`, a point
`(x, y)` going to `(a·x + c·y + e, b·x + d·y + f)` with the translation in points, and
`{ matrix3d: [m11, m12, …, m44] }` is `matrix3d()`, whose sixteen numbers are
`CATransform3D`'s in the order `presentationValue` reads one back. The same objects are
animation values, so a key path of `transform` can run keyframes a caller computed — a
CSS transform list sampled where CSS interpolates it, which `CATransform3D`'s own
interpolation would not reproduce for a turn of a whole circle or a mixed list. The
window's root layer is geometry-flipped, so y grows down here as it does in CSS: a
positive angle turns clockwise and a positive translation moves down, with no sign to
change on the way in. A matrix of the wrong length or with a number that is not finite
is a `TypeError`, and nothing is applied.

**Contents gravity.** `setLayerProps`' `contentsGravity` is how a layer's contents sit in
bounds that are not their size: `resize`, Core Animation's default, stretches them;
`resizeAspect` and `resizeAspectFill` scale them keeping their shape; `center`, `top`,
`bottom`, `left`, `right`, `topLeft`, `topRight`, `bottomLeft` and `bottomRight` leave
them at their size, anchored there. A window or a pane whose bounds grow before a frame
of the new size is drawn shows its last frame by this: stretched by default — a page's
left column scaled a little, then drawn back at its size — or anchored, a strip of what
is under it showing where the new frame will be. The names are as they look, `top` being
the window's top. Core Animation's own are in the layer's space, where `top` is the
greatest y, which under a window's geometry-flipped root is the bottom of the screen, so
the bridge turns them over where the layer's space is flipped; `presentationValue(layer,
'contentsGravity')` answers Core Animation's name, `bottomLeft` for a `topLeft` here.
Any other name, or a value that is not one, is a `TypeError`, and nothing is applied.

**Contents rect and center.** `setLayerProps`' `contentsRect` is the part of a layer's
contents it shows, and `contentsCenter` the part that stretches when they are scaled to
bounds that are not their size — what is outside it keeps its size, at its edge of the
bounds. Both are rects in the unit square of the contents, `[x, y, width, height]`, named
as they look: `y` runs down from the window's top, where Core Animation's runs up from the
layer's least `y`, so the bridge turns them over where the layer's space is not flipped,
as it does gravities. `null` is the whole square, the default for both. Between them a
frame whose bounds outgrew it can be shown at its size with its last column and row
carried over the rest — the way a page continues past its edge, where a gravity either
stretches the frame or leaves a strip of whatever is under it: `contentsRect` crops an
axis the bounds shrank on, and `contentsCenter` names the last pixel. Name its middle, a
sliver of it: a centre a whole pixel wide stretches what the filter makes of it and the
pixel before it, a blend of the two, and Core Animation ignores a centre of no width.
Four finite numbers or `null`, or the call is a `TypeError` naming the key, and nothing is
applied.

**`native.transformForms()`** — `['translate', 'rotate', 'scale', 'matrix', 'matrix3d']`:
the forms a transform takes on its way in. A caller that hands over matrices
feature-detects `matrix` here; before 0.19 an object holding one was read as no transform
at all, and refused as an animation value.

**The end of an animation.** With an `id`, the animation's delegate forwards
`animationDidStop:finished:` through `setBackendEventCallback` as

```js
{ type: 'animation-end', id, key, keyPath, finished }
```

`finished` is `false` for an animation that was removed (`removeAnimation`,
`removeAllAnimations`) or whose layer left the tree before it ran out. It arrives inside a
`pump2()`, like a window delegate's events. Without an `id` no delegate is set and nothing is
reported.

## Native controls

There is no WindowServer API for control drawing — AppKit draws controls in-process via
the **NSCell** architecture, and cells happily draw offscreen (the technique WebKit's
`RenderThemeMac` and Firefox's `nsNativeThemeCocoa` use for native form controls).
`ca.controls.render()` rasterizes a cell at retina scale under a chosen `NSAppearance`
and returns a `CGImage` for `layer.contents`:

```js
const img = ca.controls.render({
  kind: 'push',            // 'push' | 'flexiblePush' | 'checkbox' | 'radio' | 'popup' | 'slider' | 'switch'
  title: 'Click me',
  pressed: false,          // drive this from your own mouse events
  state: 1,                // on/off for checkbox/radio/switch
  isDefault: true,         // push: accent-filled default button
  value: 0.5,              // slider position
  controlSize: 'regular',  // 'mini' | 'small' | 'regular' | 'large'
  appearance: 'dark',      // 'system' | 'dark' | 'light'
  scale: win.scale,
});                        // -> { image, width, height, scale } (natural cellSize if
                           //    width/height omitted)
new Layer().set({ frame: [x, y, img.width, img.height] }).setImage(img);
```

Two render paths inside `drawControl`:

- **Cell path** (`NSButtonCell`, `NSPopUpButtonCell`): `drawWithFrame:inView:` into a
  bitmap `NSGraphicsContext`, wrapped in `performAsCurrentDrawingAppearance:` so dark
  mode and the user's accent color apply.
- **Offscreen-view path** (`NSSlider`, `NSSwitch`): modern `NSSliderCell` no longer
  draws offscreen (it defers to the view's layer machinery), and `NSSwitch` has no cell
  at all, so these render a real unparented `NSControl` via
  `displayRectIgnoringOpacity:inContext:`.

A `push` bezel is one height: drawn into a taller frame, AppKit draws its own 22pt bezel
centred in it. `flexiblePush` is `NSBezelStyleFlexiblePush`, the same button stretched to
its frame — the bezel AppKit gives a title that wraps, and what WebKit and Gecko draw a
push button taller than a push button with. At the push's height the two are the same
pixels, except that the default button's accent fill is flat in the flexible bezel.

The demo re-renders a control's image on each state change; a real renderer would cache
per `(kind, size, state, appearance)` and nine-slice-stretch bezels with
`layer.contentsCenter`. Menus/popovers are deliberately *not* painted — their
vibrancy materials need private API to reproduce; expose real `NSMenu` instead.

`native.postMouseEvent(win, 'down'|'up'|'move'|'drag', x, y)` synthesizes events through
the real pump — used by the demo's self-test (`CAL_CLICKS="x,y;x,y" npm run demo`).

## Surfaces: blend modes and blits

A surface (`native.createSurface(wPx, hPx, scale)`, or `createSurfaceIOSurface` for the
zero-copy presentation kind) is a `CGBitmapContext` with a top-left origin and the canvas
drawing verbs over it — `ctxFillRect`, `ctxDrawSurface`, `ctxDrawGlyphs` and the rest.
Two of those verbs are what a 2d context needs to composite one surface into another
without paying for a `CGImage`:

- **`native.ctxSetBlendMode(surface, mode)`** — canvas's `globalCompositeOperation`, in
  CoreGraphics' spelling. Every canvas name maps to an exact `CGBlendMode`:
  `source-over` (the default) through `xor` and `lighter`, and the separable and
  non-separable blend modes below them, `multiply` … `luminosity`; `clear`,
  `plus-lighter` and `plus-darker` are CoreGraphics' own and go through too. A name off
  that list leaves the mode in force alone and answers `false` — canvas's rule for an
  unknown value, so a caller can keep its own property in step — and a known one answers
  `true`. The mode is graphics state, so `ctxSave`/`ctxRestore` bracket it.

  `copy` is the one that matters for compositing: it makes a paint a *replacement*
  rather than a blend, alpha included, which is what an offscreen surface presented into
  a window wants and what `PictOp.Src` means on the X11 side.

- **`native.blitSurface(src, sx, sy, w, h, dst, dx, dy, clip?)`** — a row `memcpy` of a
  rect of one surface into another, at surfaces of any two sizes, returning the
  destination rect it actually wrote as `[x, y, w, h]` or `null` when the intersection
  came out empty. `copySurfaceRegion` is the same-size special case a swapchain wants;
  this is the general one, for a caller compositing an offscreen surface into a window at
  a translate — a terminal's grid, an element's retained scene. It is exactly what a
  `copy`-mode `ctxDrawSurface` at 1:1 under a translate-only transform produces, byte for
  byte, without building a `CGImage` of the whole source: 2000x1620 into a window-sized
  surface is 1.2ms that way and 0.42ms this way on an M1 Pro.

  Coordinates are device pixels, top-left origin — the convention `createSurface`'s CTM
  gives user space, and the one `copySurfaceRegion`'s rects already use. Neither the
  destination's CTM nor its clip is visible to a `memcpy`, so `clip`, when given, is
  `[x, y, w, h]` in the **destination's** pixels and the caller passes the clip it is
  drawing under; a damage region of several rects is several calls. The rect copied is
  the destination rect intersected with that clip and with both surfaces' bounds, the
  source origin moving with it. An IOSurface-backed surface at either end wants the usual
  `surfaceLock`/`surfaceUnlock` bracketing, and two handles onto one bitmap — a shared
  IOSurface looked up at both ends, or a surface onto itself — are refused, because
  overlapping `memcpy` rows have no defined result.

```js
const grid = native.createSurface(2000, 1620, 2);   // the offscreen scene
const win = native.createSurface(2200, 1800, 2);    // what the window presents

// the composite, clipped to the paint pass's damage rect
native.blitSurface(grid, 0, 0, 2000, 1620, win, 40, 30, [100, 100, 1200, 900]);
// -> [100, 100, 1200, 900] — the clip, which the blit covered whole

// the same pixels the slow way, for anything that is not a 1:1 translate
native.ctxSetBlendMode(win, 'copy');
native.ctxDrawSurface(win, grid, 0, 0, 2000, 1620, 40, 30, 2000, 1620);
native.ctxSetBlendMode(win, 'source-over');
```

- **`native.ctxDrawSurfaceFaded(dst, src, sx, sy, sw, sh, dx, dy, dw, dh, alpha)`** —
  `ctxDrawSurface` under an alpha below 1, which the caller passes again because it is
  the alpha it set with `ctxSetGlobalAlpha` and CoreGraphics keeps no getter for it.
  CoreGraphics draws an image under an alpha below 1 at some fifteen times what the same
  draw costs at 1, and composites a transparency layer the same way, so a group faded on
  a surface of its own — CSS `opacity`, a fade — cost more than drawing again what was
  on it. This scales the source rect's premultiplied pixels by the alpha into a bitmap
  of their own and draws that at 1: the same colours within a unit a channel, and a
  556x300 surface in 0.25ms where the alpha path takes 1.24ms on an M1 Pro. The
  destination keeps the alpha it was set to. A source rect off the pixel grid or past
  the source, an IOSurface-backed source, a surface drawn onto itself and an alpha of 1
  or 0 are drawn as `ctxDrawSurface` draws them, under the alpha already set — so a
  caller can call it for every draw under an alpha, and feature-detect the verb to know
  whether a faded surface is cheap here.

```js
native.ctxSetGlobalAlpha(win, 0.6);
native.ctxDrawSurfaceFaded(win, card, 0, 0, 556, 300, 100, 100, 556, 300, 0.6);
```

- **`native.ctxDrawSurfaceFiltered(dst, src, sx, sy, sw, sh, dx, dy, dw, dh, filter)`** —
  `ctxDrawSurface` through a CSS filter list, canvas's `filter`: `filter` is
  `{ matrices, alpha, blur }`, the colour functions in the order written (each twelve
  numbers, three rows of red, green and blue weights and an offset over straight colour
  in 0–1, clamped to 0–1 before the next), what alpha is multiplied by, and the standard
  deviation of a Gaussian blur in source pixels. The blur is of premultiplied colour with
  nothing past the source rect, so the drawing reaches three deviations past the
  destination rect. Run by vImage on the calling thread, and drawn under the
  destination's state as `ctxDrawSurface` draws: a 1281x961 surface in 2.6ms through a
  colour function and 3.9ms through a blur on an M1 Pro, where reading the pixels back and
  filtering them in JavaScript took 15. Answers true where it drew and false where there
  was nothing to draw, so a caller can feature-detect the verb and keep its own path.

```js
const grayscale = [0.2126, 0.7152, 0.0722, 0, 0.2126, 0.7152, 0.0722, 0, 0.2126, 0.7152, 0.0722, 0];
native.ctxDrawSurfaceFiltered(win, card, 0, 0, 556, 300, 100, 100, 556, 300, {
  matrices: [grayscale],
  alpha: 1,
  blur: 3,
});
```

- **`native.ctxDrawFilterGraph(dst, src, graph, dx, dy, images?)`** — an SVG filter
  graph (`<filter>` and its `fe*` primitives) run over `src` by Metal compute kernels,
  and what it makes drawn with its corner at (`dx`, `dy`), a `graph.width` x
  `graph.height` rect under the destination's transform, clip, alpha and blend mode, as
  `ctxDrawSurface` draws. It is the macOS half of react-x11-components'
  `docs/prd-svg-filters-gpu.md`: `src` is the source graphic, premultiplied, the filter
  region's size (its top-left `width` x `height` is read), and nothing is read back.
  `graph` is that document's `FilterGraph`, `{ width, height, matrix, primitives,
  precision? }`: `matrix` maps user units to region pixels (what `feTurbulence` and the
  lights are placed by), and each primitive is `{ kind, inputs, sub, space, params }` —
  its element name in lower case, its inputs (a result's index, `'SourceGraphic'`,
  `'SourceAlpha'`, or `null` for the one before), its subregion `[x, y, w, h]` in region
  pixels, `'srgb'` or `'linear'`, and its numbers, with colours premultiplied sRGB in
  0–1 and lengths in region pixels: `feflood {rgba}`, `feoffset {dx, dy}`,
  `fegaussianblur {sdx, sdy}`, `fedropshadow {rgba, dx, dy, sdx, sdy}`,
  `fecolormatrix {matrix}` (4x5, over straight colour), `fecomponenttransfer {funcs}`
  (four of `null` or `{ type: 'table' | 'discrete', tableValues }`, `{ type: 'linear',
  slope, intercept }`, `{ type: 'gamma', amplitude, exponent, offset }`), `fecomposite
  {op, k}`, `feblend {mode}`, `femerge`, `fetile`, `femorphology {op, rx, ry}`,
  `fedisplacementmap {scale | scaleX, scaleY, xc, yc}` (a channel's index or letter; a
  tainted map is the caller's to resolve, as scale 0), `feconvolvematrix {ox, oy,
  kernel, divisor, bias, tx, ty, edge, preserveAlpha}` (up to 1024 entries),
  `fediffuselighting` and `fespecularlighting {rgba, surfaceScale, kd, ks, exp, light}`
  (`light` `{ kind: 'distant' | 'point' | 'spot', azimuth, elevation, x, y, z, px, py,
  pz, exponent, cone }`, positions in region pixels), `feturbulence {bx, by, octaves,
  fractal, sel, grad}` (the reference code's lattice, 514 selector entries and 4 x 514 x
  2 gradients, or a `seed` it is made from here) and `feimage {image}`, an index into
  `images`, surfaces the region's size. Each primitive is one pass (two to six for a
  blur) into RGBA16F textures kept between runs, of every size a page runs as far
  as 384MB, each in its colour space, with a result's texture free again after its
  last read; an `feTurbulence` is kept, as far as 192MB, by every number it is made
  from, so a graph run again over a source that changed makes its noise once;
  `precision: 'float'` makes them RGBA32F, which matches react-x11-components'
  `runFilter` within 2 levels where half floats lose the colour of a pixel all but
  transparent that a later primitive makes opaque. The source is read where it lies, without a copy. All of a graph or none:
  answers false, drawing nothing, for a primitive or a value it does not take, a region
  past 16384 pixels a side, or no Metal device, so the caller runs the filter itself.
  A FreeHand-sized group (`feTurbulence` of 4 octaves displacing the source) is 6.6ms
  at 2198x1172 and 18ms at 4400x2340 on an M1 Pro the first time, where `runFilter`
  took 319 and 1319, and 2.5ms at 2198x1172 each time after, its noise kept. The shaders compile at the first call, some 100–200ms.
- **`native.filterGraphPrimitives()`** — the primitives `ctxDrawFilterGraph` runs, by
  element name in lower case (`'feturbulence'`, `'fedisplacementmap'`, …), what the
  PRD's `filterGraph.primitives` is: empty where there is no Metal device or its shaders
  did not compile. The first call compiles them.

```js
native.ctxDrawFilterGraph(win, group, {
  width: 2198, height: 1172, matrix: [1, 0, 0, 1, -40, -1200],
  primitives: [
    { kind: 'feturbulence', inputs: [], sub: [0, 0, 2198, 1172], space: 'linear',
      params: { bx: 0.02, by: 0.02, octaves: 4, fractal: false, sel, grad } },
    { kind: 'fedisplacementmap', inputs: ['SourceGraphic', 0], sub: [0, 0, 2198, 1172],
      space: 'linear', params: { scale: 8, xc: 'R', yc: 'G' } },
  ],
}, 40, 1200);
```

- **`native.ctxSetImageSmoothing(surface, quality)`** — how an image or a surface drawn
  scaled or turned is resampled: `'none'` (the nearest pixel), `'low'`, `'medium'` or
  `'high'`, the 2D canvas's `imageSmoothingEnabled` and `imageSmoothingQuality`. It is
  part of the graphics state, so `ctxSave` and `ctxRestore` scope it, and every context
  starts at `'medium'`. At `'medium'` CoreGraphics resamples the whole source image for a
  draw through a matrix, whatever the clip, so a surface drawn a tile at a time — a box
  in perspective, each tile under its own clip and the matrix of the plane over it —
  costs each tile all of the surface: 784 tiles of a 1400x1120 surface take some 200ms
  on an M1 Pro, and 27ms at `'low'`, which is bilinear, what a layer in perspective is
  drawn with. A draw at 1:1 on whole pixels is the same at every quality.

```js
native.ctxSave(win);
native.ctxSetImageSmoothing(win, 'low');
// …the tiles…
native.ctxRestore(win);
```

## Surfaces: draw lists

**`native.ctxDrawList(surface, list)`** runs a whole 2D command list in one call and
answers how many commands it ran. `list` is a `Float64Array`: an opcode, then its
operands, then the next opcode. It is for a page that draws thousands of small shapes,
such as a chart's scatter of translucent circles, where each point is otherwise a dozen
calls into native. Each command makes the same CoreGraphics calls as the per-call verb
with the same meaning, so a list and the same verbs called one by one draw identical
pixels (`test/draw-list.js` checks this byte for byte). Gradients, shadows, images, text
and everything else stay per-call verbs, and you can mix them with lists freely: a list
leaves the context in the state the same verbs would.

The run stops at an opcode it does not know, a fractional one, or one whose operands run
past the end of the list. The commands before it have already drawn, and the answer is
how many there were, so a caller can tell a short run from a whole one. Anything other
than a `Float64Array` throws.

| op | command | operands | per-call verb it matches |
| -: | --- | --- | --- |
| 0 | SAVE | | `ctxSave` |
| 1 | RESTORE | | `ctxRestore` |
| 2 | SET_TRANSFORM | a b c d e f | sets the CTM to this matrix over the surface's base one; see below |
| 3 | TRANSFORM | a b c d e f | `ctxTransform` |
| 4 | BEGIN_PATH | | `ctxBeginPath` |
| 5 | MOVE_TO | x y | `ctxMoveTo` |
| 6 | LINE_TO | x y | `ctxLineTo` (a moveTo on an empty path) |
| 7 | QUAD_TO | cx cy x y | `ctxQuadTo` |
| 8 | CURVE_TO | c1x c1y c2x c2y x y | `ctxCurveTo` |
| 9 | CLOSE_PATH | | `ctxClosePath` |
| 10 | RECT | x y w h | `ctxRect` |
| 11 | ELLIPSE | x y rx ry rotation start end ccw | see below |
| 12 | FILL | rule (0 nonzero, 1 evenodd) | `ctxFill` |
| 13 | STROKE | | `ctxStroke` |
| 14 | CLIP | rule (0 nonzero, 1 evenodd) | `ctxClip` |
| 15 | FILL_COLOR | r g b a | `ctxSetFillColor` |
| 16 | STROKE_COLOR | r g b a | `ctxSetStrokeColor` |
| 17 | LINE_WIDTH | w | `ctxSetLineWidth` |
| 18 | LINE_CAP | 0 butt, 1 round, 2 square | `ctxSetLineCap` |
| 19 | LINE_JOIN | 0 miter, 1 round, 2 bevel | `ctxSetLineJoin` |
| 20 | MITER_LIMIT | m | none; `CGContextSetMiterLimit` |
| 21 | LINE_DASH | count offset d1 … dcount | `ctxSetLineDash` (count 0 is solid) |
| 22 | GLOBAL_ALPHA | a | `ctxSetGlobalAlpha` |
| 23 | BLEND_MODE | index, below | `ctxSetBlendMode` |
| 24 | FILL_RECT | x y w h | `ctxFillRect` |
| 25 | STROKE_RECT | x y w h | `ctxStrokeRect` |
| 26 | CLEAR_RECT | x y w h | `ctxClearRect` |

Details:

- **Colours** are straight (not premultiplied) sRGB components from 0 to 1, as
  `ctxSetFillColor` and `ctxSetStrokeColor` take them.
- **FILL, STROKE and CLIP keep the path**, as the verbs and canvas do, so `fill` then
  `stroke` of one path needs no second copy of it. BEGIN_PATH is what empties it.
- **SET_TRANSFORM** sets the CTM to `m × base`. `base` is the matrix `createSurface`
  leaves: top-left origin, y down, in device pixels. It does **not** include the
  surface's `scale`, so a caller drawing in points at a backing scale of 2 sends
  `SET_TRANSFORM 2 0 0 2 0 0` as its identity.
- **ELLIPSE** follows the verbs it stands in for:
  - When `rx == ry` and `rotation == 0`, it is `ctxArc(x, y, rx, start, end, ccw)`:
    `CGContextAddArc`, with a line from the current point to the arc's start. Encode
    canvas's `arc()` as `ELLIPSE x y r r 0 start end ccw`.
  - When `rotation == 0` and the sweep is a whole turn or more, it is
    `ctxEllipse(x, y, rx, ry)`: `CGContextAddEllipseInRect`, which starts a new subpath.
  - Otherwise it is canvas's `ellipse()`: a unit-circle arc under
    `translate(x, y) · rotate(rotation) · scale(rx, ry)`, joined to the current point
    by a line.
- **BLEND_MODE** indices are canvas's `globalCompositeOperation` names in the
  specification's order, then the three CoreGraphics extras `ctxSetBlendMode` also
  accepts: 0 source-over, 1 source-in, 2 source-out, 3 source-atop, 4 destination-over,
  5 destination-in, 6 destination-out, 7 destination-atop, 8 lighter, 9 copy, 10 xor,
  11 multiply, 12 screen, 13 overlay, 14 darken, 15 lighten, 16 color-dodge,
  17 color-burn, 18 hard-light, 19 soft-light, 20 difference, 21 exclusion, 22 hue,
  23 saturation, 24 color, 25 luminosity, 26 clear, 27 plus-lighter, 28 plus-darker.
  An index outside the list leaves the mode alone and the run continues, as an unknown
  name does with `ctxSetBlendMode`.
- **LINE_CAP and LINE_JOIN** treat any value other than 1 or 2 as 0, as the verbs treat
  a name they do not know.

```js
// 2000 translucent points, each filled and stroked: one call
const PER = 5 + 5 + 1 + 9 + 2 + 1;
const list = new Float64Array(7 + 2 + points.length * PER);
let i = 0;
list.set([2, 2, 0, 0, 2, 0, 0, 17, 1], i); i += 9;        // scale 2, line width 1
for (const p of points) {
  list.set([15, ...p.fill, 16, ...p.stroke, 4,
            11, p.x, p.y, p.r, p.r, 0, 0, 2 * Math.PI, 0,
            12, 0, 13], i);
  i += PER;
}
native.ctxDrawList(win, list.subarray(0, i));             // -> 2 + 6 * points.length
```

What it saves is the cost of crossing from JavaScript into native for each call, not
CoreGraphics' own work. `node bench/draw-list.js` draws 3000 translucent circles, each
filled and stroked, on an 800x400 surface at scale 2, alternating between the list and
the per-call verbs. On an M5 Pro over 60 rounds, the list (including encoding it) takes a
median of 25.0 ms and the verbs 25.9 ms. With the points moved off the surface, so that
nothing is rasterised, it is 6.0 ms against 6.6 ms. That is about 50 ns for each of the
18,000 calls it replaces. The bigger saving is in a caller that does its own JavaScript
work around every verb and can encode straight into the list instead.

## Video surfaces

A frame a decoder hands over as bytes — ffmpeg over a pipe, a WASM decoder, an addon —
goes on the screen the way VideoToolbox's own output does: as a YCbCr IOSurface a plain
layer shows, converted and scaled by the render server. The CPU's share is the copy in.

- **`native.createVideoSurface(widthPx, heightPx, options?)`** → `{ handle, iosurfaceId }`.
  `format` is `'NV12'` (the default: two planes, `420v`, or `420f` with `range: 'full'`)
  or `'BGRA'`. `colorSpace` — `'bt709'` (the default), `'bt601'` or `'bt2020'` (SDR) — and
  `range` — `'video'` (the default) or `'full'` — say what an NV12 surface's numbers mean,
  and go on it as the attachments CoreVideo gives a decoded frame: the YCbCr matrix, the
  primaries and the transfer function, which Core Animation reads. Shown through
  `setLayerContentsIOSurface(layer, iosurfaceId)`, which keeps a colour a surface names
  (or derives from CoreVideo's tags: see below). A new surface is black.
- **`native.writeVideoSurface(target, format, planes, options?)`** — one frame, `planes`
  an array of Buffers or typed arrays: `'NV12'` (Y, then CbCr pairs), `'I420'` (Y, Cb, Cr)
  or `'BGRA'`, each plane `options.strides[i]` bytes a row (packed by default) and checked
  to hold every row; a 4:2:0 chroma plane is `ceil(width / 2)` by `ceil(height / 2)`. An
  NV12 surface takes NV12, and I420 with its chroma interleaved on the way in; a BGRA
  surface takes BGRA, and YCbCr converted. `target` may also be a **2D surface**
  (`createSurface`, `createSurfaceIOSurface`), for a renderer that draws the frame in its
  own paint order — something is drawn over the video — rather than lifting it onto a
  layer: the frame lands at the surface's top-left, `options.width`/`height` of it (the
  surface's size by default), converted with `options.colorSpace` and `range`. A frame's
  fourth byte is ignored: a frame is opaque.
- **`native.videoSurfaceIsInUse(handle)`** — whether anything still reads the surface; a
  renderer keeping a ring writes only into one this answers `false` for, and in threaded
  mode `surface-released { id }` names the surface a frame took off a layer.
- **`native.releaseVideoSurface(handle)`** — free it now; idempotent; a layer showing it
  keeps it until it lets go. Every other verb on a released handle throws.
- **`native.videoFormats()`** → `{ surfaces: ['NV12', 'BGRA'], frames: ['NV12', 'I420',
  'BGRA'] }`, for a renderer to ask rather than assume.

Two things the verbs exist to get right, both measured on screen (`test/video-surface.js`):

- **Three planes draw nothing.** A layer shows `420v`, `420f` and `2vuy` surfaces and shows
  `y420`/`f420` as transparent, so an I420 frame is interleaved into NV12, in the copy
  the write makes anyway — 0.27ms at 1080p on an M1 Pro, against 0.07ms for NV12 as it is.
- **The same colours on a layer, in a bitmap and under `AVPlayerLayer`.** An NV12 surface
  is named the colour space CoreVideo makes of its tags, and `setLayerContentsIOSurface`
  names one the same way for a tagged surface it is handed by id. Shown with the tags
  alone, Core Animation linearises a frame tagged BT.709 throughout with the exact 709
  curve, where `AVPlayerLayer` — the platform's player — VideoToolbox's pixel transfer
  and Core Image all use Apple's 1.961 gamma: a video-range grey of Y′=50 was sRGB 55 on
  such a layer and 44 everywhere else. Named, a frame on a layer, the same frame
  converted into a bitmap by VideoToolbox (about 1ms at 1080p) and the player showing it
  agree to within a level or two. What cannot match is gamut: a layer keeps a 2020
  colour outside sRGB on a wide-gamut panel, and an sRGB bitmap clips it.

## Playing a file

A file or URL played by AVFoundation — the platform's decoder, audio, seeking and HLS —
for a renderer's `<video src>`, with the picture on a layer the renderer places among its
own, and the frame showing drawable into a surface when something is drawn over it.

- **`native.createPlayer(url, { autoPlay, loop, muted, volume, rate })`** →
  `{ id, layer }`. `url` is a path, a `file://` URL or an `http(s)` one. `layer` is the
  `AVPlayerLayer` that shows it, a handle every layer verb takes (`addSublayer`,
  `setLayerProps`, `removeFromSuperlayer`); its `videoGravity` fills the layer, so the
  renderer fits the picture itself. Nothing plays until `autoPlay` or `paused: false`.
- **`native.playerSet(id, { paused, rate, volume, muted, loop })`** — what it names
  changes, the rest stays; **`native.playerSeek(id, seconds)`** — exact, not to the
  nearest keyframe.
- **`native.playerCopyFrame(id, surface)`** → `{ width, height, time, written }`, or
  `null` when no frame is newer than the last one copied: the frame showing now,
  converted into a 2D surface of the frame's size in the colours the layer shows it in
  (the same conversion as `writeVideoSurface`). A surface of another size is told the
  size and left alone (`written: false`). It reads `AVPlayerItemVideoOutput` on the
  calling thread, as a display link would, so a worker's renderer copies without a hop.
- **`native.releasePlayer(id)`** — stopped, and everything it holds let go; its events
  stop.
- **`native.playerCanPlayType(type)`** → `boolean`: whether a player plays what a MIME
  type names, its `codecs` parameter counted, as a page's `canPlayType` asks before it
  picks a `<source>`: `+[AVURLAsset isPlayableExtendedMIMEType:]`, after the supplemental
  decoders a player registers, so VP9 in an MP4 answers as it plays. `video/mp4` alone is
  true, and `video/mp4; codecs="av01.…"` is true only on a Mac with an AV1 decoder (an M3
  or later): a page that offers AV1 first and H.264 after is played the H.264 elsewhere.
  Synchronous, and on any thread.

Its events go through `setBackendEventCallback`, by `id`: `player-metadata { width,
height, duration }` once the item is ready, and again if either moves (`duration` is
`Infinity` for a live stream); `player-state { playing, rate }` when it starts or stops;
`player-time { currentTime }` four times a second while it plays and once after a seek;
`player-ended` at the end of an item that does not loop; `player-error { message }`.

`test/player.js` plays `test/fixtures/clip.mp4` — 1.5s of one colour, 160x90 H.264
tagged BT.709 — on a layer and copied into a surface beside it, and holds the two to
the same colour on screen: 211, 127, 67 and 211, 127, 68 on an M1 Pro.

## Coding video a frame at a time

H.264 and HEVC encoded and decoded one frame at a time by VideoToolbox, for real-time
video: a WebRTC sender and receiver, which hand a codec a frame and want its bytes back,
where `createPlayer` plays a whole file. Nothing here needs AppKit, the UI thread or a
window server, so the verbs work on a worker and in a process with no `NSApplication`.
VideoToolbox codes on threads of its own. What it codes comes back through a callback in
the environment that made the codec, which holds that environment's loop open only while
frames are in flight.

- **`native.videoCodecSupport()`** → `{ encode, decode }`, each a list of
  `{ codec: 'h264' | 'hevc', profiles, hardware }`, answered synchronously from
  `VTCopyVideoEncoderList` and `VTIsHardwareDecodeSupported`. H.264 decodes everywhere;
  HEVC is listed where the machine has it.
- **`native.createVideoEncoder({ codec, profile, width, height, frameRate, bitRate,
  maxBitRate, keyFrameInterval, maxSliceBytes, realTime, hardware }, onOutput)`** → `id`.
  - `profile` is `'constrained-baseline'` (the default), `'baseline'`, `'main'` or
    `'high'` for H.264, and `'main'` for HEVC.
  - `hardware` is `'prefer'` (the default), `'require'` or `'deny'`.
  - `realTime` (the default) turns on low-latency rate control for H.264. Frames are never
    reordered, and a key frame comes only every `keyFrameInterval` frames (3600 by default)
    or when asked for.
  - `maxSliceBytes` holds H.264 slices under a size, for RTP's packetization mode 0. An
    encoder with no such limit **throws** rather than ignore it, and HEVC always does. On
    macOS 26 no H.264 encoder has one (`kVTPropertyNotSupportedErr`), so a caller that
    offers mode 0 asks first, by making an encoder with the limit.
  - `onOutput(null, { data, key, time })` is called for each frame. `data` is **Annex-B**,
    with the parameter sets (SPS and PPS, or VPS, SPS and PPS) in front of every key frame.
    `time` is the number the frame was handed in with. A frame the encoder let go is
    answered `{ dropped: true, time }`, and one that failed with `onOutput(error)`. Each
    frame gets exactly one answer, in the order the frames went in.
- **`native.videoEncode(id, frame, time, { key })`** → `true` when the frame was taken
  and its answer will come; `false` when the encoder is closed, and none will. A throw
  means the frame was refused at the call, and says why.
  - `frame` is `{ format: 'I420' | 'NV12', width, height, planes, strides }` at the
    encoder's size, copied before the call returns.
  - `time` only has to rise.
  - `key: true` asks for a key frame.
- **`native.videoEncoderConfigure(id, { bitRate, maxBitRate, frameRate })`** changes the
  rates; **`native.closeVideoEncoder(id)`** closes it, and nothing more comes back from it.
- **`native.createVideoDecoder({ codec }, onOutput)`** → `id`.
  - `onOutput(null, { format: 'I420', width, height, planes, strides, time })` is called
    for each picture.
  - `{ dropped: true, time }` answers a frame the decoder let go.
  - `onOutput(error)` is called where a frame did not decode, which is a receiver's cue to
    ask for a key frame.
  - Each frame gets exactly one answer, in order.
- **`native.videoDecode(id, data, time)`** → `true`, `false` or a throw, as `videoEncode`
  answers. `data` is one Annex-B access unit, with a picture in it. The decoder makes its format description from the parameter sets it
  finds, and makes it again when they change, as a new size does. Access unit delimiters
  are dropped.
- **`native.closeVideoDecoder(id)`** closes it.

`test/video-codec.js` encodes frames of a red square moving over grey, decodes them again
at two sizes, and holds every picture's size and both colours to what went in, on the
main thread and on a worker.

## Capture: cameras, microphones, the audio out, the screen

The devices a renderer's media capture lists and opens (react-x11's
`getUserMedia`, `<video srcObject>`, `createAudioFrames`, `captureScreenshot`).
Listing asks for nothing and raises no prompt; opening a camera or a microphone
needs the grant `authorizationStatus` reads, and a renderer asks for it first
(`requestAuthorization`) so the open never has to.

**Devices.**

- **`native.captureDevices()`** → `[{ id, kind, name, isDefault, groupId?,
  position?, formats? }]`, or **`native.captureDevices(cb)`**, which lists on a
  queue of its own: the first listing in a process loads AVFoundation's camera
  plug-ins, 100 ms to over a second that a UI thread should not wait out. `kind`
  is `'camera'`, `'microphone'` or `'speaker'`; `id` is stable across launches
  (a microphone's is its CoreAudio UID); a camera's `formats` are `[{ width,
  height, minFrameRate, maxFrameRate }]` and its `position` `'front'`,
  `'back'`, `'external'` or `'unspecified'`; `groupId` is set where a camera and
  a microphone share a model. The private aggregate devices an audio engine
  makes for itself are left out.
- Event **`capture-devices`** whenever a device comes or goes or the default
  input or output moves — from the first listing on, and only when what a
  listing shows changed.

**A camera.**

- **`native.openCamera(deviceId | null, { width, height, frameRate })`** →
  `{ id, layer, width, height, frameRate, format, range, colorSpace }`: the
  device's format nearest the size asked (a 4:2:0 YCbCr one where it has one —
  every Mac camera seen so far has only those — so nothing is converted on the
  way) at the rate asked, clamped to it; nothing asked is the largest within
  1280x720. The rate is set from the format's own frame rate ranges, so the
  fastest a format lists is asked for exactly. The session starts on a queue of
  its own, and `camera-started { id, frameRate }` or `camera-error { id, name,
  message }` follows — `name` is Media Capture's: `NotFoundError`,
  `NotAllowedError`, `NotReadableError`, the last also for a configuration
  AVFoundation would not take. `layer` is an
  `AVCaptureVideoPreviewLayer`, a handle every layer verb takes, filling its
  bounds and never mirrored; the renderer fits and flips.
- **`native.cameraFrames(id, on)`** — while on, `camera-frame { id, width,
  height, format, range, colorSpace, planes, strides, time }`: the frame's own
  planes (NV12: Y, then CbCr) as `Buffer` copies, `time` in seconds on the
  capture clock. The newest frame only: one that arrives while the last is
  still on its way replaces it, in pump mode and through the channel alike.
  Off by default, so a preview on the layer costs nothing in JS.
- **`native.cameraCopyFrame(id, surface)`** — `playerCopyFrame`'s contract:
  the newest frame into a 2D surface of its size, in the layer's colours, or
  `null` when none is newer than the last one copied.
- Events `camera-muted { id, muted }` (the session interrupted — another app
  took the camera — and resumed) and `camera-ended { id }` (unplugged, or a
  runtime error). **`native.closeCamera(id)`**.

**The audio.** One `AVAudioEngine` for every microphone and every output: an
echo canceller needs the far-end signal, so while an echo-cancelled microphone
is open voice processing is on for the engine's input and output both, and
every output plays through it.

- **`native.openMicrophone(deviceId | null, { sampleRate, channels,
  echoCancellation, noiseSuppression, autoGainControl })`** → `{ id,
  sampleRate, channels, echoCancellation, noiseSuppression, autoGainControl }`,
  what was asked. The audio is resampled and mixed down here, so `{ sampleRate:
  16000, channels: 1 }` arrives as asked. `microphone-started { id,
  echoCancellation, noiseSuppression, autoGainControl, sampleRate, channels,
  latency }` says what the engine did — voice processing engaged or not — and
  `microphone-error { id, name, message }` what went wrong; then `audio-input
  { id, sampleRate, channels, frames, time, dropped? }` every 10 ms, a
  `Float32Array` a channel. Nothing is dropped short of two seconds of chunks
  waiting; past that, `dropped` counts them. One input device at a time.
  **`native.closeMicrophone(id)`**.

  Where voice processing will not start on an input — some Bluetooth headsets'
  microphones — or keeps reconfiguring the device (three configuration
  changes in five seconds), the microphone runs without it and
  `microphone-started` says `echoCancellation: false`, until every microphone
  closes. A microphone that was live and whose engine cannot come back after a
  configuration change ends: `microphone-ended { id }`.
- **`native.openAudioOutput({ sampleRate, channels, deviceId })`** → `{ id,
  sampleRate, channels }`; **`native.audioOutputWrite(id, [Float32Array, …])`**
  → frames now queued (ten seconds at most); **`native.audioOutputState(id)`**
  → `{ currentTime, queued, latency }`, `currentTime` the seconds the device has
  played since the first write, silence where the queue ran dry included;
  **`native.closeAudioOutput(id)`**. One output device for the engine: the
  first output's `deviceId` picks it.

`APPKIT_DEBUG_AUDIO=1` writes what the engine does to stderr: each rebuild and
why, whether voice processing engaged, the input's format, each start and its
error, configuration changes, and once a second the frames the input gave and
the chunks that went to JS.

**The screen.**

- **`native.captureScreenshot({ display, window, rect, cursor }, cb)`** — one
  picture through ScreenCaptureKit (macOS 14): `cb({ width, height, scale,
  data })` with `data` straight RGBA in sRGB, or `cb({ error, name })` —
  `NotAllowedError` without the Screen Recording grant, `NotFoundError` for a
  display or window that is not there, `NotSupportedError` before macOS 14.
  `display` is a `screenCaptureDisplays` id (the main display without one),
  `window` a window number, `rect` points within the display.
- **`native.screenCaptureDisplays()`** → `[{ id, name, x, y, width, height,
  scale }]`, points from the top left of the main display; through a callback
  off the main thread.
- **`native.setWindowSharing(win, 'none' | 'readOnly')`** — `NSWindow.sharingType`:
  `'none'` keeps the window out of every screenshot and recording, this app's
  own included. On macOS 15 such a window comes back with every pixel clear.
- **`native.screenCaptureWindows(cb)`** — the windows a person would share:
  `cb([{ id, title, app: { name, bundleId, pid }, x, y, width, height, active
  }])`, on screen at the normal level and at least 40 points a side,
  frontmost first, points from the top left of the main display; `id` is the
  window number `captureScreenshot` and `openDisplayStream` take. Or
  `cb({ error, name })`, `NotAllowedError` without Screen Recording.

**A display or a window as a stream** — ScreenCaptureKit's `SCStream`, macOS
14, what a camera is with the screen behind it: shown on a layer of its own,
its frames handed to JS only on request.

- **`native.openDisplayStream({ display?, window?, width?, height?, frameRate?,
  cursor? })`** → `{ id, layer }`, answered at once: a display (the main one
  without either) or one window. The stream starts on a queue of its own, and
  `display-started { id, width, height, frameRate }` or `display-error { id,
  name, message }` says how — `NotAllowedError` without Screen Recording,
  `NotFoundError` for a display or window that is not there,
  `NotSupportedError` before macOS 14. Frames are the source's pixels, fitted
  into `width` x `height` with the aspect kept (a width or a height alone
  sets the other), even numbers both; at `frameRate` at most (30 if not said)
  and only when something changed. `layer` shows the newest, filling its
  bounds; `cursor` defaults to true.
- **`native.displayStreamFrames(id, on)`** — while on, `display-frame { id,
  width, height, format: 'BGRA', planes, strides, time }`, copies in sRGB, the
  newest only.
- **`native.displayStreamCopyFrame(id, surface)`** → `{ width, height, time,
  written } | null`: `cameraCopyFrame`'s contract.
- **`native.displayStreamConfigure(id, { width?, height?, frameRate? })`** —
  another size or rate without stopping, answered by `display-configured {
  id, width, height, frameRate }`, or `display-configured { id, error, name }`
  with the stream running as it was.
- Events **`display-muted { id, muted }`** — the window minimized, hidden or on
  another space, no frames until it is back — and **`display-ended { id,
  name?, message? }`** — the window closed (said within a second; ScreenCaptureKit
  suspends a closed window's stream as it does a minimized one's and says
  nothing more, so the window is looked for), the display went, or the user
  stopped the sharing from the menu bar (`NotAllowedError`).
  **`native.closeDisplayStream(id)`**.

**Other applications' sound** — CoreAudio's process taps, macOS 14.2 (these
three verbs are not exported before it, which is how a renderer tells). A tap
is private to this process, sits in an aggregate device of its own with
nothing else in it — no output device beside it, whose input streams would be
opened too: a headset's microphone, a Bluetooth headset switched into its call
profile by that — and leaves what it taps audible.

- **`native.audioProcesses()`** → `[{ pid, bundleId, name, playing, app? }]`,
  or **`native.audioProcesses(cb)`** from a queue of its own: every process
  connected to the audio server, not only the ones playing. `playing` is
  whether it has output running now. `app` is the outermost application bundle
  its executable sits in, `{ bundleId, name, regular }` (`regular`: it has a
  Dock icon) — a browser's renderers and an Electron app's helpers play under
  helper bundle ids of their own, `com.google.Chrome.helper`, and `app` is
  what a person would call them. A tool in no bundle (`afplay`) has an empty
  `bundleId` and no `app`.
- Event **`audio-processes`** whenever a process connects or goes, or starts or
  stops playing — from the first listing on.
- **`native.openSystemAudio({ pid?, bundleId?, exclude?, sampleRate, channels
  })`** → `{ id, sampleRate, channels }`. With neither `pid` nor `bundleId`, every
  process but this one and the pids in `exclude`; with `pid`, that process;
  with `bundleId`, every process whose own bundle id or `app` is that one. A
  bundle id's tap follows the application — a helper that starts later joins
  it, an application that is not running is silence until it is — and the tap
  of everything leaves this process out once it has connected.
  `system-audio-started { id, sampleRate, channels, latency }` or
  `system-audio-error { id, name, message }` answers it: `NotFoundError` for a
  pid with no audio (said before anything is asked of the user),
  `NotAllowedError`, `NotReadableError` for CoreAudio saying no. Then
  `audio-input` every 10 ms, a microphone's event exactly — resampled and
  mixed to what was asked, silence included while nothing plays, nothing
  dropped short of two seconds waiting — and `system-audio-ended { id }` when
  the one process tapped has gone. **`native.closeSystemAudio(id)`**.

The grant is System Audio Recording (`authorizationStatus('system-audio-recording')`,
below), and a tap without it is no error: it delivers silence. So an open reads
the status first, refuses a denial by name and asks where nobody has been
asked, before the tap is made.

`test/capture.js` lists the devices both ways, opens a camera and a microphone
that are not there (refused by name, nothing prompted), plays 0.2 s through an
output on the device's clock, and — where Screen Recording is allowed — reads a
red window back as red and an excluded one as clear. A camera and a microphone
that this process may use are opened and read from; where it may not they are
skipped, never prompted. `test/capture-threaded.js` does the same from a
worker. `test/system-audio.js` lists the processes both ways, plays a file of
silence through `afplay` and sees it announced coming and going, refuses a
process with no audio, and — only where System Audio Recording is allowed —
taps everything and one process; `test/system-audio-threaded.js` lists and
refuses from a worker.

## Text: fonts macOS would download

macOS lists some 1,300 faces it downloads on demand, Hei, Kai and Songti among them, and
asking AppKit or CoreText for one by name, in a process with an NSApp, puts up "<app> needs
to download the font …" and holds the call until someone answers. A family list is a
browser's to write, and Chinese fallback stacks name these families as a matter of course,
so `matchFont`, `fontByPostScriptName`, `listFonts({ family })` and a pop-up's `fontFamily`
match only a family or a PostScript name of a face available now — installed, or registered
by the process — and pass over any other, as they pass over a name nobody has. Nothing is
downloaded and nothing is asked.

- **`fontAvailable(name)`** — whether a family or PostScript name, in any case, is one of
  those: what the verbs above ask first. Read from CoreText's collection of available fonts,
  which activates nothing, and kept until the registered fonts change.

## Text: at a display's scale

A text verb's size is the caller's pixels, and a renderer that draws in device pixels hands
over device pixels: a 13px label on a 2x display is 26. CoreText reads some of a face's data
by point size, though — the optical size and tracking San Francisco is set at, the tracking
Apple Color Emoji's `trak` table adds below 29pt — so a font made at 26 is San Francisco as
it is set at 26pt, 8% narrower than AppKit sets the 13pt label, and a 19px emoji is 1em wide
where it is 23pt at 19pt. Faces with no such data (Helvetica, Menlo) measure the same either
way.

- **`scale`** — the display's backing scale, as a `matchFont` option and a third argument
  to `cgFontWithSize(cg, size, scale)` and `fontByPostScriptName(name, size, scale)`. The
  font is made at `size / scale` points under a matrix that scales it by `scale`, so CoreText
  reads the face at its point size, and every verb answers in the caller's pixels as before:
  metrics, advances, `fontShapeText`'s runs, a layout's lines, runs, carets and hit testing,
  and `drawLayout`, `ctxDrawGlyphs`, `drawLayoutGradient` and `layoutCoverage` draw it there.
  `fontMetrics(font).size` is the size asked for. A copy — `fontWithSize`, variations,
  features, a `fontFallbackFor` face, a face a layout substitutes — keeps the scale. Absent
  or 1, nothing changes.

Two answers are the scaled face's own rather than the point-size face's times the scale. An
emoji's advance: CoreText rounds a bitmap glyph's to a whole pixel of the font it is set in,
a whole point at 1x and half of one at 2x, so a 19px emoji is 45 pixels at 2x where the
point-size face's 23 points are 46. And the system face's `postScriptName` is
`.SFNS-Regular`, CoreText's name for it, where NSFont calls the unscaled one by its alias,
`.AppleSystemUIFont`.

```js
// 13px at 2x: San Francisco as AppKit sets 13pt, measured in device pixels
const label = native.matchFont({ families: ['system-ui'], size: 26, scale: 2 });
```

## Text: letter spacing and OpenType features

The text verbs a renderer lays paragraphs out and shapes glyph runs with —
`matchFont`, `createLayout`, `fontShapeText` — take the two adjustments a designed
interface reaches for past the face and the size:

- **`native.fontApplyFeatures(font, features)`** — the font with OpenType features set by
  tag, the sibling of `fontApplyVariations`. An array turns each tag on (`['tnum']`); an
  object sets each tag to its value, `true`/`false` or a number for a feature that selects
  among alternates (`{ tnum: true, liga: false, salt: 2 }`). The settings replace any the
  font carries, and with nothing to set the font itself comes back, so it can be applied
  unconditionally. `tnum` is the one a live readout wants: the system face's digits are
  proportional, and a number that changes while a slider moves reflows with every value.
- **`letterSpacing`**, in points: a `createLayout` span option, and a third-argument option
  to `fontShapeText` — `{ letterSpacing }` — so a paragraph and a run shaped alone agree.
  It is added after every character, the last on a line included, which is what
  `kCTKernAttributeName` does and what CSS's `letter-spacing` long did; negative values
  tighten. It says nothing about ligatures: a caller that wants CSS's rule turns the
  optional ones off through `fontApplyFeatures` on a spaced span.

```js
const face = native.matchFont({ families: ['system-ui'], size: 30 });
const small = native.matchFont({ families: ['system-ui'], size: 11, weight: 600 });
const readout = native.createLayout({
  spans: [{ text: '487 Hz', font: native.fontApplyFeatures(face, ['tnum']) }],
});
const label = native.createLayout({
  spans: [{ text: 'NOISE TYPE', font: small, letterSpacing: 1.26 }],
});
```

## Text: where a line's glyphs sit

`createLayout`'s `lineHeight` is a multiplier over each line's natural height — its
ascent, descent and the face's line gap — and a line's box is that tall. Whatever the box
has beyond the glyphs' ascent and descent is split evenly above and below them: each line's
`baseline` is its `y`, plus half that leading, plus its `ascent`. That is CSS's
half-leading, and it is ntk's, the engine react-x11 draws text with on X11 and Wayland, so
one tree sets its text in the same place on both. Below 1 the same split takes room from
both sides and the glyphs overflow a short box evenly; `0` is a box of no height, as CSS's
`line-height: 0` is. An absent multiplier is 1.

## Text: words wider than the line

`createLayout` cuts a word wider than `maxWidth` between its clusters, as ntk does by default
(`overflowWrap: 'break-word'`), and keeps one whose first cluster does not fit whole. With
`overflowWrap: 'normal'` it cuts no word: a line breaks only where a line may break, and a word
wider than the line runs on past its end, whole, on a line of its own — CSS's
`overflow-wrap: normal`, and ntk's option of the name.

## Text: justified lines

`createLayout`'s `justify` sets lines to fill `maxWidth`: what a line leaves of the width is
shared equally among its word separators, each space and no-break space before the white
space it ends on that much wider — the white space it ends on hangs and takes none. That is
CSS Text 3's `text-justify: auto` for the scripts that space their words, and it is how ntk
justifies on X11 and Wayland. It is bits:

- **`1`** — every line that goes on to another, CSS's `text-align: justify`;
- **`2`** — the paragraph's last line and each a forced break ends (a line feed, a carriage
  return or a paragraph separator; a line separator, U+2028, is not one);
- **`3`** — every line.

A line with no separator, or no width to spare, keeps the place `align` gives it, and a line
an ellipsis ends is not justified. The lines are the ones the typesetter breaks at the
width; justifying moves no break, and a kept typesetter (`keep`, below) laid out again at
another width is broken and spaced again without shaping anything. A justified line is
`maxWidth` wide, its runs, carets (`layoutCaret`) and hit tests (`layoutIndexAt`) are where
the wider separators put them, and `drawLayout`, `drawLayoutGradient` and `layoutCoverage`
draw its glyphs there.

It is not `CTLineCreateJustifiedLine`. Once a line's spaces have taken some share of their
own advance, CoreText's justification spaces the letters too, where a browser widens
nothing but the separators; and it gives the space a line ends on no advance at all.

## Text: a layout's coverage

- **`native.layoutCoverage(layout, pad?)`** — `{ width, height, data }`: how much of each
  pixel a `createLayout` layout's glyphs cover, one byte a pixel, without drawing the layout
  anywhere. It is for text drawn where a surface is not, such as a GL surface's label atlas
  or a signed distance field made from a string. The raster is the layout's box in whole
  pixels (its `width` and `height` rounded up) with `pad` pixels round it, and a fractional
  pad rounds up. `data` is a `Uint8Array` of `width × height` bytes, row-major, the top row
  first, and the layout's origin, the `x, y` that `drawLayout` is handed, is at
  `(pad, pad)`. `null` for anything that is not a layout, and for an empty layout with no
  pad.

It is the outlines' own coverage, not the ink the screen gets. Every glyph's outline goes
where the typesetter put it, unrounded, and the layout is filled once with the non-zero rule,
so glyphs that overlap cover a pixel once. The fill is signed-area accumulation, the
rasterizer ntk (react-x11's X11 text engine) uses, so the two give the same bytes for the
same outlines at the same positions. Nothing is smoothed, nothing is held on a glyph cache's
subpixel grid, and a span's colour plays no part: a translucent span covers what an opaque
one does. A glyph with no outline but ink of its own, Apple Color Emoji's bitmaps, comes out
as its silhouette. The same layout drawn by `drawLayout` onto a transparent surface is
30–45% heavier at text sizes, which is font smoothing, and its glyphs sit on half pixels.

It runs on the calling thread in threaded mode too, and answers the same bytes there.

```js
const font = native.matchFont({ families: ['system-ui'], size: 26 });
const label = native.createLayout({ spans: [{ text: 'Hamburg', font }] });
const { width, height, data } = native.layoutCoverage(label.handle, 4);
// data[y * width + x] is 0-255, and the text's origin is at (4, 4)
```

## Text: a paragraph laid out again

Most of a `createLayout` is the text becoming glyphs: the attributed string built from the
spans, and the typesetter CoreText shapes it with — two thirds of the call over a long
document. A layout of the same paragraph at another width breaks the same glyphs into other
lines, which is what a window resize does to every paragraph of a document, and what a
paragraph's max-content and wrapped measurements are.

- **`keep: true`** — the result carries the paragraph's typesetter as `typesetter`.
- **`typesetter`** — handed to a later `createLayout` in place of `spans`, it lays the same
  text out at that call's `maxWidth`, `align`, `lineHeight`, `maxLines` and `ellipsis`,
  and the layout is the one the spans would have made, line for line and pixel for pixel.
  `rtl` is the typesetter's and ignored beside one.
- **`native.releaseTypesetter(typesetter)`** — frees it now, where a cache lets one go.
  Idempotent; a released one handed to `createLayout` throws. The finalizer is the safety
  net, and the memory is reported to V8, at about 25 bytes a UTF-16 unit.
- **`packed: true`** — the geometry as two `Float64Array`s in place of `lines`: `lineData`,
  ten numbers a line (`x`, `y`, `width`, `height`, `baseline`, `ascent`, `descent`,
  `start`, `end`, and how many runs it has), and `runData`, five a run in line order (`x`,
  `width`, `start`, `end`, and `1` when it runs right to left). An object a line and a run
  is a call into V8 a field, and for short paragraphs building them was a sixth of the call.

A 50-character paragraph on an M1 Pro: 34 µs a layout from its spans, 16 µs from its kept
typesetter, 8.6 µs packed.

```js
const first = native.createLayout({ spans, maxWidth: 600, keep: true });
const narrower = native.createLayout({ typesetter: first.typesetter, maxWidth: 420, packed: true });
// narrower.lineData, narrower.runData
native.releaseTypesetter(first.typesetter);
```

## SF Symbols in a surface

The system's icons by name — what `createStatusItem`'s `image` and a menu item's `iconName`
already take — drawn into a surface, for a renderer's own content:

- **`native.ctxDrawSymbol(surface, name, x, y, width, height, options?)`** — the symbol fitted
  into the rect, centred and keeping its proportions, in the **current fill colour**. A symbol
  is a template, its shape in whatever colour it is drawn with, so it is drawn the way
  `ctxDrawGlyphs` draws a run: through the surface's CTM and clip, at its global alpha and
  blend mode, over what is already there. Answers `false`, drawing nothing, for a name the
  catalogue does not know — a name from another platform's icon theme simply misses.
- **`native.symbolSize(name, options?)`** — `{ width, height }` in points, the padding the
  symbol is designed with included, or `null` for an unknown name: the box a symbol sits in
  beside text of the same point size.

| option          |                                                                               |
| --------------- | ----------------------------------------------------------------------------- |
| `pointSize`     | the size it is designed for, default 13 — the size of the text beside it      |
| `weight`        | 100-900, default 400: the nearest of AppKit's weights, as `matchFont` maps it |
| `scale`         | `'small'`, `'medium'` (default) or `'large'`, relative to the point size      |
| `variableValue` | 0-1, how much of a variable symbol shows — macOS 13 and later, ignored before  |

Both run on the calling thread in threaded mode too, and draw the same pixels there.

```js
const s = native.createSurface(96, 96, 2);
native.ctxSetFillColor(s, 0.2, 0.4, 0.8, 1);
const { width, height } = native.symbolSize('speaker.wave.3.fill', { pointSize: 20 });
native.ctxDrawSymbol(s, 'speaker.wave.3.fill', 8, 8, width * 2, height * 2, {
  pointSize: 20,
  weight: 600,
  variableValue: 0.66,
});
```

## App lifecycle: open-URL, open-file, reopen, quit

The OS talks to the application as a whole through Apple Events: a URL for a scheme
the bundle registers (`kInternetEventClass/kAEGetURL`), a document handed over by the
Finder (`kCoreEventClass/kAEOpenDocuments`), a second launch of a running app
(`kAEReopenApplication`), and Quit from the Dock, the app menu or a logout
(`kAEQuitApplication`). `native.initApp()` installs an `NSApplicationDelegate` that
forwards them to the backend event callback and decides nothing itself:

| event              | payload                 | from                                                                                                                                                                                  |
| ------------------ | ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `app-open-urls`    | `{ urls: [string] }`    | `application:openURLs:` — scheme URLs as sent, documents as `file://` URLs                                                                                                            |
| `app-reopen`       | `{ hasVisibleWindows }` | `applicationShouldHandleReopen:`, answered NO — what a second launch means is the renderer's call                                                                                     |
| `app-quit-request` | `{}`                    | `applicationShouldTerminate:`, answered Cancel while a callback is installed — the renderer quits (`process.exit`) or vetoes. With no callback the OS default stands and the process ends |

```js
native.initApp();                 // first: the delegate has to precede finishLaunching
native.setBackendEventCallback((ev) => {
  if (ev.type === 'app-open-urls') route(ev.urls);
  if (ev.type === 'app-reopen' && !ev.hasVisibleWindows) showMainWindow();
  if (ev.type === 'app-quit-request') process.exit(0);
});
setInterval(() => native.pump2(), 16);
```

Launch Services delivers the launching Apple Event inside `finishLaunching` — that is,
inside `initApp()`, before any callback exists. Whatever arrives with nobody listening
is held and replayed, in order, on the first `pump2()` that has a callback, ahead of
that tick's input. Registering the scheme itself is an install step, not runtime code:
`CFBundleURLTypes` (and `CFBundleDocumentTypes` for files) in the bundle's
`Info.plist`.

`native.postAppleEvent('open-url', url)`, `('open-documents', [paths])`, `('reopen')`
and `('quit')` build the corresponding Apple Event and dispatch it through
`NSAppleEventManager` as if it had just arrived — how `npm test` exercises the
delegate without a bundle.

## File panels

Open and save dialogs are real `NSOpenPanel` / `NSSavePanel`s owned by this process's
`NSApplication` — not a separate `osascript` — so they can run as a sheet on the window
that asked, every filter the OS type database knows gets through, and a cancel is a
cancel rather than a failed subprocess.

```js
const { native } = require('@windowkit/appkit');

// With a window handle the panel is a sheet on it: the pump keeps running and the
// callback fires on a later tick. Without one it is app-modal: the call blocks in
// AppKit's modal loop until the panel is dismissed, and the callback runs before
// the call returns.
native.openPanel({
  window: win._h,               // omit for app-modal
  directory: false,             // true: choose folders instead of files
  multiple: true,
  message: 'Pick some images',
  prompt: 'Import',             // the confirm button's label
  directoryURL: process.env.HOME,
  allowedContentTypes: ['public.png', native.contentTypeFor({ mime: 'image/jpeg' })],
}, (paths) => { /* ['/Users/…/a.png', …], or null on cancel */ });

native.savePanel({
  window: win._h,
  nameFieldStringValue: 'Untitled.txt',
  allowedContentTypes: [native.contentTypeFor({ extension: 'txt' })],
}, (path) => { /* '/Users/…/Untitled.txt', or null on cancel */ });
```

Both take `title`, `message`, `prompt`, `directoryURL` (a path or `file:` URL),
`allowedContentTypes` and `canCreateDirectories`; the open panel adds `directory` and
`multiple`, the save panel `nameFieldStringValue`. Both return a panel handle:
`native.cancelPanel(handle)` dismisses a sheet that is still up (its callback then gets
`null`) and reports whether there was one, and `destroyWindow2` answers any sheet still
attached to the window the same way, so no callback is left waiting.

Filters are UTType identifiers, the shape `NSSavePanel.allowedContentTypes` wants;
mapping extensions and MIME types onto them is the renderer's policy, and
`native.contentTypeFor({ extension })` / `({ mime })` does the lookup in the OS's own
database (`'png'` → `'public.png'`, `'application/json'` → `'public.json'`; an
extension nobody has declared still gets a dynamic type that matches exactly that
extension). An absent or empty list means any file, and so does a list the OS
recognises nothing of.


## Drag and drop

The backend surface's windows (`native.createWindow2`) take drops and begin
drags through the hosting view — `NSDraggingDestination` and
`NSDraggingSource` — with every phase reported through the backend event
callback, the window's number attached, like every other window event.
Mechanism only: the renderer keeps the policy (what to accept, what a drop
means). Type names cross the boundary as pasteboard types — UTIs such as
`public.utf8-plain-text`, `public.file-url`, `public.png` — and mapping a MIME
vocabulary onto them is the renderer's job; `pasteboardTypeForMIME(mime)` and
`pasteboardTypeInfo(uti)` read the OS's own table for it (a MIME type no
declared type claims gets a `dyn.*` identifier that every process computes
alike).

```js
const { native } = require('@windowkit/appkit');
const win = native.createWindow2({ width: 640, height: 480, title: 'drop here' });

// destination: register, then answer AppKit's questions from inside the callback
native.registerDropTypes(win, ['public.file-url', 'public.utf8-plain-text']);
native.setBackendEventCallback((ev) => {
  switch (ev.type) {
    case 'drag-enter':   // { windowNumber, x, y, gx, gy, types, itemCount, sourceMask,
    case 'drag-over':    //   operations, local, sourceWindowNumber?, sequence }
      native.setDropResponse(win, { accept: ev.types.includes('public.file-url'),
                                    operation: 'copy' });
      break;
    case 'drag-exit':    // may carry no position: a drag cancelled mid-air
      break;
    case 'drag-perform': // the drop — read the payload now
      for (let i = 0; i < ev.itemCount; i++)
        console.log(native.dragItemString(i, 'public.file-url'));
      break;
    case 'drag-session-began':  // source side: x/y in global top-left coordinates
    case 'drag-session-moved':
    case 'drag-session-ended':  // + { operation: 'copy' | 'move' | ... | 'none', dropped }
      break;
  }
});

// source: from a press, once the renderer's own threshold says it is a drag
native.beginDrag(win, {
  x: press.x, y: press.y,                                           // content coords
  items: [{ 'public.utf8-plain-text': 'hello', 'public.png': null }],  // one item; null = lazy
  provide: (type, index) => renderPng(),        // asked when a consumer reads the promise
  operations: ['copy', 'move'],
  surface: previewSurface, imageX: node.x, imageY: node.y,          // or image: text.render(...)
});
```

- **`setDropResponse` answers the question being asked.** The callback runs
  synchronously inside `draggingEntered:` / `draggingUpdated:`, so a response
  set during `drag-enter` or `drag-over` is what AppKit gets back for that
  event. It stays in force for the `drag-over` events that follow until
  changed, and resets to a refusal when a new drag enters. `{ accept: false }`
  during `drag-perform` withdraws a drop after a look at the payload.
  `operation` absent picks copy, move, link, generic, private, delete — the
  first the source allows.
- **`types` is the pasteboard's union, promised translations included**: a
  `public.png` also appears as `public.tiff` and the legacy `Apple PNG
  pasteboard type`, a file URL as `NSFilenamesPboardType`. `dragItems()` lists
  the declared types per item; `dragItemData(index, type)` returns a `Buffer`
  and `dragItemString(index, type)` a string, `null` when the item has no such
  representation. A Finder drag of three files is three items of one
  `public.file-url` each. Read during `drag-perform`: the payload is the
  source's promise, and a source may withdraw it once its session has ended.
- **`beginDrag` returns at once.** The session is begun from the real
  mouse-down when the pointer is still down in the window (the event the
  renderer's threshold logic is reacting to), and runs on AppKit's own
  tracking from there: the pointer's `mousemove` / `mouseup` stop arriving,
  and `drag-session-ended` is the release. `items` is one entry per dragging
  item, each a map of type → string | bytes | `null`, where `null` is a
  promise answered by `provide(type, index)` when a consumer reads it — so a
  representation nobody asks for is never built. `operations` is the source's
  mask (`operationsOutside` for other applications when it differs),
  `ignoreModifiers` stops Option/Command turning it into copy/link, and
  `slideBack` (default on) animates a refused drop home. The image is a
  `surface` handle or a CGImage `image` (the `text.render` / `controls.render`
  result works whole), placed at `imageX` / `imageY` — centred on the press by
  default — at its own size unless `imageWidth` / `imageHeight` say otherwise.
  A drop on one of our own windows arrives through the destination events of
  that window with `local: true` and the source's `sourceWindowNumber`.
- **A preview window of your own is the window under the pointer.** A
  renderer that draws its drag preview as a live window of its own — a
  borderless popup following the pointer, instead of the session's image —
  has put a window between the pointer and every destination, and the window
  server finds that one first. Registering it for no dragged types is not a
  way past it: the drag then simply has no destination, and the window
  beneath never hears of it; transparent pixels pass no hit either.
  `createWindow2({ …, ignoresMouseEvents: true })`, or
  `setWindowIgnoresMouseEvents(win, flag)` on a live window, makes it one
  the pointer passes through, so a click or a drag reaches whatever is
  beneath; `getWindowFrame` reports the flag beside `visible` and `key`.
  `windowNumberAtPoint(x, y, belowWindowNumber?)` is the window server's own
  answer to which window a mouse-down at a global top-left point would
  reach, any application's, or 0 — the question the flag changes — and
  handing an answer back as `belowWindowNumber` looks beneath it, which is
  how a test finds its own windows under another application's.
- **`postDragEvent(win, phase, { x, y, items, operations, local })`** drives
  the destination methods with a dragging info of the bridge's own over a
  private pasteboard — what `postMouseEvent` is to clicks. `'enter'` and
  `'over'` answer the operation the view returned (`'none'` when it refused),
  `'drop'` runs prepare + perform + conclude and answers whether the drop was
  taken. The CI smoke test and a renderer's headless tests drive drops this
  way.


## Screen colour sampling (the eyedropper)

The dropper button on a colour picker asks for one pixel of the screen, which is
precisely the thing an application cannot draw for itself. `NSColorSampler` (10.15+)
is macOS's answer: the system shows its own loupe **out of process**, the user
magnifies and clicks, and the app is told the one colour they picked. Nothing here
reads the screen, so this needs no Screen Recording grant — and the user gets the
magnifier every other Mac colour picker shows them.

```js
const { screenColor, native, app } = require('@windowkit/appkit');

app.run();                                  // the answer arrives on the main thread

const color = await screenColor.sample();
// { r, g, b } — sRGB, 0–1 floats — or null if the user dismissed the sampler
if (color) paint(`#${[color.r, color.g, color.b].map((c) => Math.round(c * 255).toString(16).padStart(2, '0')).join('')}`);

// the same thing, unwrapped: cb(err, color)
native.sampleScreenColor((err, color) => { /* color, or null on a cancel */ });
```

- **A cancel is an ordinary outcome, not an error.** Escape (or a dismissal any other
  way) answers `null`, the same shape every rung of react-x11's eyedropper ladder
  answers a cancel with; an `Error` is reserved for a colour that could not be read at
  all.
- **sRGB, 0–1 floats**, the colour space every colour crosses this bridge in and the
  shape of the `org.freedesktop.portal.Screenshot.PickColor` triple this stands in for.
  The sampler reads the pixel in the display's own space — wide-gamut on most Macs
  now — and ColorSync gamut-maps on the way, so a Display P3 red arrives as
  `{ r: 1, g: 0, b: 0 }` rather than as components outside the range.
- **One at a time.** A second `sample()` while a loupe is up joins that session rather
  than stacking a second one — AppKit's own rule, its header says a show "begins or
  attaches to an existing color sampling session" — and both callers get the same
  answer, each once.
- **Nothing dismisses it from code.** AppKit offers no such call, so the session ends
  when the user picks a colour or presses Escape; there is no `cancelPanel` counterpart
  here. Until then the pending sample holds the event loop open like pending I/O, and
  the app has to be pumping (`app.run()`) to hear the answer — it is delivered on the
  main thread, like the location grant.


## Privacy authorizations (TCC)

macOS decides per process whether an app may use the camera, microphone,
screen, accessibility, input monitoring or location, read the user's
calendars and reminders, or send Apple Events to another app. The bridge is
mechanism only: read the status, raise the system prompt where a framework
offers one, and deep-link to the Settings pane where it does not. Policy —
when to ask, what to do with a refusal — stays in the renderer.

```js
const { permissions, native } = require('@windowkit/appkit');

permissions.status('camera');             // 'authorized' | 'denied' | 'restricted' | 'notDetermined'
await permissions.request('microphone');  // raises the system prompt; resolves to granted (boolean)
permissions.status('automation', { target: 'com.apple.finder' });  // Apple Events, per target app
permissions.status('calendars');          // the four words, or 'writeOnly' — macOS 14's save-only grant
await permissions.request('calendars', { access: 'write-only' });  // the narrower prompt; granted when write-only or full access is held
permissions.openSettings('screen-recording');  // System Settings › Privacy & Security › Screen Recording

// the natives underneath, callback-shaped
native.authorizationStatus(kind, opts?);                          // never prompts
native.requestAuthorization(kind, opts?, (granted, status) => {}); // once, asynchronously
native.openPrivacySettings(kind?);                                // no kind: the Privacy pane itself
```

| kind                     | status                                         | request                                    | notes                                                                                                                                                              |
| ------------------------ | ---------------------------------------------- | ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `camera`, `microphone`   | `AVCaptureDevice authorizationStatusForMediaType:` | `requestAccessForMediaType:`           | all four statuses; the prompt is in-process and the answer arrives when the user clicks                                                                            |
| `screen-recording`       | `CGPreflightScreenCaptureAccess`               | `CGRequestScreenCaptureAccess`             | a bool, so never `notDetermined`; the "prompt" is the system's go-to-Settings dialog (shown once) and the request resolves at once. A new grant needs a process restart |
| `system-audio-recording` | `TCCAccessPreflight` for `kTCCServiceAudioCapture` | `TCCAccessRequest`                     | macOS 14.2, for `openSystemAudio`. There is no public call to read or ask for this one, so TCC's own pair is found at run time; where it is not there — and before 14.2 — the status is `unknown` and a tap's first read is the prompt. A refusal is not an error from a tap but silence, which is why the status is worth reading. The bundle's key is `NSAudioCaptureUsageDescription`; Settings › Privacy & Security › Screen & System Audio Recording holds the switch (`Privacy_AudioCapture`) |
| `accessibility`          | `AXIsProcessTrusted`                           | `AXIsProcessTrustedWithOptions` + prompt   | a bool, so never `notDetermined`; go-to-Settings dialog, resolves at once, the grant applies live                                                                   |
| `input-monitoring`       | `IOHIDCheckAccess` (listen)                    | `IOHIDRequestAccess`                       | granted / denied / unknown → `notDetermined`; the request posts the prompt and resolves at once, `notDetermined` while it is still up                              |
| `automation`             | `AEDeterminePermissionToAutomateTarget`        | the same, asking                           | needs `{ target: bundleId }` of a **running** app, otherwise throws — TCC only answers for a running target. Asking blocks until answered, so it runs off the main thread |
| `location`               | `CLLocationManager.authorizationStatus`        | `requestWhenInUseAuthorization`            | the answer comes through the delegate on the main run loop, i.e. while `app.run()` is pumping                                                                      |
| `calendars`, `reminders` | `EKEventStore authorizationStatusForEntityType:` | `requestFullAccessToEventsWithCompletion:`, `requestWriteOnlyAccessToEventsWithCompletion:`, `requestFullAccessToRemindersWithCompletion:` (14+; `requestAccessToEntityType:completion:` before) | the fifth word: on macOS 14+ the status can be `writeOnly`, the partial grant that lets an app save items it cannot read. It crosses as it is — a writer treats it as granted, a reader as denied, and that is the renderer's call. `{ access: 'write-only' }` asks calendars for just that grant (reminders have no such grant: a TypeError); `granted` in the answer is whether the level asked for is held afterwards, so a write-only request is granted by write-only or full access. One `EKEventStore` serves the process, created by the first request — creating a store never prompts, only the request does — and it is the store the calendar-reading verbs share |

- A request answers **once, asynchronously** — never inside the call — and
  holds the event loop open until then, like pending I/O.
- **Attribution.** A bare `node` process is attributed to its *responsible
  process* (Terminal, an IDE) or to `node` itself, and prompts with no
  usage-description strings. A bundled app must carry the keys
  (`NSCameraUsageDescription`, `NSMicrophoneUsageDescription`,
  `NSAudioCaptureUsageDescription`, `NSLocationUsageDescription`,
  `NSAppleEventsUsageDescription`; for
  EventKit on macOS 14+ `NSCalendarsFullAccessUsageDescription`,
  `NSCalendarsWriteOnlyAccessUsageDescription` and
  `NSRemindersFullAccessUsageDescription`, and before 14
  `NSCalendarsUsageDescription` / `NSRemindersUsageDescription`); without
  them the request never prompts, or TCC ends the process. A sandboxed build
  also needs the App Sandbox's one EventKit entitlement,
  `com.apple.security.personal-information.calendars`.
- **A refusal is an answer; a prompt nobody saw is not.** After a calendars
  or reminders request the status is what the request reads back: `denied`
  when the user refused, and still `notDetermined` when nothing was shown
  (a bundle without the usage string, a process TCC cannot attribute) —
  measured on macOS 15.2, a bundle without the keys gets its answer within
  a few milliseconds, `granted` false and the status unchanged. The bridge
  does not tell those apart; the renderer re-reads and decides.
- **Folders** (Desktop, Documents, Downloads) need nothing native: reading the
  directory *is* the prompt and `EPERM` is the denial. `openSettings` also
  takes `'files-and-folders'` and `'full-disk-access'` for their panes.
- `restricted` is MDM or parental controls: the user cannot grant it.
## Calendars (EventKit)

Every account the user added in System Settings › Internet Accounts — iCloud,
Google, Exchange, CalDAV, a subscribed feed — is served by one framework,
`EKEventStore`: the macOS counterpart of Evolution Data Server plus GNOME
Online Accounts, where the desktop did the OAuth and the app never sees a
credential. Reading and writing go through the same store and the same
grant. Mechanism only — which calendars to show, how to draw an all-day
span, when to re-query and what to put in an event stay in the renderer.

```js
const { calendars, permissions, native } = require('@windowkit/appkit');

await permissions.request('calendars');          // the TCC grant — "Privacy authorizations" above

const list = await calendars.list();
// [{ id, title, color: [r, g, b, a] | null, type: 'local' | 'calDAV' | 'exchange' |
//    'subscription' | 'birthday', source: { id, title, type }, immutable,
//    allowsModifications, subscribed }]

const day = 24 * 60 * 60 * 1000;
const events = await calendars.eventsBetween({ start: Date.now(), end: Date.now() + 7 * day });
// the occurrences in the range, recurrences already expanded, sorted by start
const oneCalendar = await calendars.eventsBetween({
  start: new Date('2026-09-01'), end: new Date('2026-10-01'), calendars: [list[0].id],
});

native.setBackendEventCallback((ev) => {
  // 'calendar-store-changed' {}   something in the store changed: query again
});

// writing: the same store, the full grant or macOS 14's write-only one
const home = await calendars.defaultCalendar();   // where a save with no calendar goes, or null
const id = await calendars.saveEvent({
  title: 'Dentist', start: new Date('2026-10-05T09:00'), end: new Date('2026-10-05T10:00'),
  location: '12 High St', alarms: [{ offset: -15 * 60 }],
  recurrence: { frequency: 'weekly', daysOfWeek: [{ day: 2 }], count: 6 },   // six Mondays
});
const [, second] = await calendars.eventsBetween({ start, end, calendars: [home.id] });
await calendars.saveEvent({ id, occurrenceDate: second.occurrenceDate, start: later, end: later + hour }, { span: 'this' });
await calendars.saveEvent({ id, occurrenceDate: second.occurrenceDate, title: 'Orthodontist' }, { span: 'future' });
await calendars.removeEvent(id, { span: 'future' });   // the whole series, from its first occurrence
// a batch: nothing reaches the database until commit(); reset() forgets it instead
await calendars.saveEvent(a, { commit: false });
await calendars.saveEvent(b, { commit: false });
await calendars.commit();

// the natives underneath, callback-shaped
native.calendars(cb);                                   // cb(err, [calendar])
native.eventsBetween({ start, end, calendars? }, cb);   // epoch ms; cb(err, [event])
native.defaultCalendar(cb);                             // cb(err, calendar | null)
native.saveEvent(props, opts?, cb);                     // cb(err, id)
native.removeEvent(id, opts?, cb);                      // opts: { span, commit, occurrenceDate }; cb(err)
native.commitCalendarStore(cb);                         // cb(err)
native.resetCalendarStore(cb);                          // cb(null)
native.postCalendarStoreChanged();                      // test-only: the notification EventKit posts
```

| event field                     | what                                                                                                                                                                       |
| ------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `id`, `itemId`, `externalId`    | `eventIdentifier`, `calendarItemIdentifier`, `calendarItemExternalIdentifier` — `null` where the store has none (a local calendar's items carry no external id). Every occurrence of a series shares the series' `id`; a detached occurrence gets its own, the series' with `/RID=<slot>` appended |
| `calendar`                      | the `id` of the calendar it is in                                                                                                                                          |
| `title`, `location`, `notes`, `url` | strings, or `null` where the item has none — never `''` for absent                                                                                                     |
| `start`, `end`                  | epoch ms, as the store reports them                                                                                                                                        |
| `allDay`, `timeZone`            | `isAllDay`; the event's time-zone identifier (`'Europe/London'`) or `null` for a floating one                                                                               |
| `status`                        | `'none'`, `'confirmed'`, `'tentative'`, `'cancelled'`                                                                                                                      |
| `availability`                  | `'notSupported'`, `'busy'`, `'free'`, `'tentative'`, `'unavailable'`                                                                                                       |
| `recurring`, `detached`         | `hasRecurrenceRules`; whether this occurrence was edited away from its series                                                                                              |
| `occurrenceDate`                | where the occurrence sits in the series (epoch ms). For a detached occurrence that was moved, macOS 15.2 reports the start it was moved *to* (the original slot survives as the `RID=` in its `externalId`), not the documented original date — pass it back as reported |
| `organizer`, `attendees`        | present only when the event has them: `{ name, url, status, role, type, isCurrentUser }` — `url` is the `mailto:` the account gave, `status` `'unknown'` … `'inProcess'`, `role` `'required'`/`'optional'`/`'chair'`/`'nonParticipant'`, `type` `'person'`/`'room'`/`'resource'`/`'group'` |
| `recurrence`                    | present only on a recurring event: its rule in the shape `saveEvent` takes (below), so it can be read, changed and written back. The framework allows several rules on an item; the first is carried, which is the only one Calendar or any account writes |
| `alarms`                        | present only when the event has alarms: `[{ offset: seconds from the start, negative before it } \| { at: epoch ms }]` |

`saveEvent(props, opts?)` — every field but the ones that identify the event
is optional. On an existing event a field left out stays as it is and `null`
clears it; on a new one `start` and `end` are required.

| prop                                       | what                                                                                                                                                                                                                                                                                                                                                       |
| ------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `id`, `occurrenceDate`                     | neither: a new event. `id` names an existing one (`eventWithIdentifier:`); with `occurrenceDate` — as `eventsBetween` reported it for that occurrence — one occurrence of a recurring event, found through the same predicate the reads use; without it the first occurrence, which with `span: 'future'` is the whole series                                  |
| `calendar`                                 | a calendar id. A new event without one goes to `defaultCalendar()`; on an existing event it is a move, which an invitation refuses (`EKErrorInvitesCannotBeMoved`)                                                                                                                                                                                         |
| `title`, `location`, `notes`, `url`, `timeZone` | strings, or `null` to clear. `url` must be absolute (`https://…`), `timeZone` an identifier (`'Europe/London'`), `null` for a floating event                                                                                                                                                                                                               |
| `start`, `end`                             | epoch ms, or a `Date` through the wrapper. Inverted ones are the framework's to refuse (`EKErrorDatesInverted`)                                                                                                                                                                                                                                             |
| `allDay`                                   | in the store's own convention, the one `eventsBetween` reports: `start` at local midnight, `end` at the last second of the last day. An exclusive end — the next midnight — makes a two-day event (measured: it reads back as 48 hours)                                                                                                                       |
| `availability`                             | `'busy'`, `'free'`, `'tentative'`, `'unavailable'`                                                                                                                                                                                                                                                                                                        |
| `recurrence`                               | `EKRecurrenceRule`'s own vocabulary, what its initialiser takes: `{ frequency: 'daily' \| 'weekly' \| 'monthly' \| 'yearly', interval?, until? \| count?, daysOfWeek?: [{ day: 1..7 (Sunday = 1), week? }], daysOfMonth?, monthsOfYear?, weeksOfYear?, daysOfYear?, setPositions? }` — `until` epoch ms, `count` occurrences, neither for never; the arrays as iCalendar's BYDAY, BYMONTHDAY, BYMONTH, BYWEEKNO, BYYEARDAY, BYSETPOS, negatives counting from the end; `week` on a day only in a monthly (±1..5) or yearly (±1..53) rule. `null` removes the rule. Not an RRULE string: a consumer holding iCalendar text parses it on its own side |
| `alarms`                                   | `[{ offset: seconds from the start, negative before it }]` or `[{ at: epoch ms }]`; `null` or `[]` removes them                                                                                                                                                                                                                                             |
| `opts.span`                                | `'this'` (the default) or `'future'`: how far a change to — or the removal of — a recurring event reaches, `EKSpanThisEvent` / `EKSpanFutureEvents`. `'this'` on one occurrence detaches it (it then carries its own `id`); `'future'` from a middle occurrence splits the series there, and what follows answers under a new `id` — though the account keeps it with the original object, so removing `'future'` from an earlier occurrence takes the split-off part and any detached occurrence with it |
| `opts.commit`                              | `true` by default. `false` leaves the change pending for `commit()` — `commitCalendarStore` — and `reset()` forgets what is pending; the id is answered either way                                                                                                                                                                                          |

- **Reading needs the full grant.** Both verbs answer an error naming the
  status — `notDetermined`, `denied`, `restricted`, or macOS 14's `writeOnly`,
  which may save what it cannot read — rather than an empty list, so "no
  events" and "not allowed to look" stay distinguishable. Neither verb
  prompts: ask for `'calendars'` first. They share the one `EKEventStore` the
  grant created, and `refreshSourcesIfNecessary` runs before a listing so a
  calendar just added in Settings is there (the refresh itself is
  asynchronous; what it pulls in arrives as a change event).
- **Four years.** `predicateForEventsWithStartDate:endDate:calendars:` is
  limited to a four-year span, so a longer range is a `TypeError` at the
  bridge rather than a silently truncated answer — chunk it. An `end` before
  the `start` is one too, and so is a `calendars` filter naming nothing: an
  empty list would reach the predicate as "every calendar", the opposite of
  what it says. An id that names no calendar is an error through the
  callback, not a widened query.
- **All-day events cross as the store reports them**: `allDay` true, `start`
  at local midnight and `end` at the last second of the last day (23:59:59),
  *not* an exclusive end. Normalising is the renderer's job; the bridge is
  mechanism, and `test/calendars.js` pins the convention so a renderer's
  normalisation has something to be checked against.
- **Off the JS thread.** `eventsMatchingPredicate:` is synchronous and can
  take a while over many calendars, so both verbs run on a background queue
  and answer through a thread-safe function — never inside the call — holding
  the loop open like pending I/O until they do. What the framework hands back
  is copied into plain objects on that queue, so nothing EventKit-owned
  crosses to JS. Colours are converted to sRGB like every other colour on
  this bridge.
- **The change event.** EventKit posts one notification for *any* change, and
  its documented contract is "re-fetch": `'calendar-store-changed'` carries
  nothing, and the answer to it is to query again. The observer is installed
  with the process's store — i.e. from the first EventKit call, before a
  listener could exist — and a change that arrives before
  `setBackendEventCallback` is held and replayed at the start of the next
  `pump2()`, coalesced into one. The framework coalesces too, and a duplicate
  is harmless to a renderer whose answer is to re-query.
- **Writing needs either grant.** A save, a removal, a commit and the
  default calendar answer under the full grant or macOS 14's `writeOnly`
  one, and an error naming the status otherwise. Under write-only the store
  cannot read back what it saved — `eventWithIdentifier:` answers nil — so
  changing or removing an event by id is refused as the EKError it is
  (`EKErrorEventStoreNotAuthorized`) rather than reported as success; what
  a write-only app can do is add. Measured on 15.2: `defaultCalendar()`
  answers a stand-in the framework makes for the grant — id
  `VIRTUAL_APP_CALENDAR_UUID`, title "Calendar", a source called "Account"
  — and a save into it, or with no calendar named, lands in the user's real
  default calendar; `list()` and `eventsBetween()` answer the error naming
  `writeOnly`.
- **What the framework refuses crosses as its error, never as a bare
  boolean.** The rejection carries `code` (the `EKErrorCode` number),
  `domain` (`'EKErrorDomain'`) and `reason`, the code's name from the
  framework's own header — `EKErrorCalendarReadOnly`, `EKErrorNoCalendar`,
  `EKErrorDatesInverted`, `EKErrorInvitesCannotBeMoved` … — so a consumer
  can switch on the word; the message carries the framework's own text. An
  id that names no event, a calendar id that names none, an `occurrenceDate`
  that is not one of the series: errors through the callback with the
  bridge's own message. What the framework *raises* — a rule it cannot
  build, an object from another store — is caught and crosses the same way
  rather than ending the process. A save that finds nothing changed is not a
  failure.
- **Writes are serial.** Every write runs on one serial queue at the reads'
  QoS — off the JS thread, answered through a thread-safe function, never
  inside the call — and one after another in the order asked, which is what
  makes a batch (`commit: false` … `commit()`) mean something. A commit,
  the consumer's own included, is followed by `'calendar-store-changed'`,
  so a change made here and one made elsewhere look the same to the reader,
  which is correct.
- **No system sheet.** There is no `EKEventEditViewController` on macOS, so
  there is nothing to defer to; this is API only, and the renderer draws the
  editor.
- **Not here:** reminders (`EKReminder` has its own predicate and its own
  grant), calendars themselves (`saveCalendar:`), and attendees, which an
  account manages through its invitations.

## Status item (the menu-bar extra)

`NSStatusItem` is the tray. An item shows an image or a title (or both) in the
system status bar with a tooltip, and either owns a menu or reports clicks. The
menu takes the same item spec `setMainMenu` does, so the tray, the app menu bar
and — through react-x11's dbusmenu adapter — a Linux panel share one authoring
model; activations arrive as the same `menu-activate` events, tagged `menu: 'status'`.

```js
const { native } = require('@windowkit/appkit');
native.setBackendEventCallback((ev) => {
  if (ev.type === 'status-item-click') {      // only without a menu
    // ev.statusItem === item; ev.kind: 'left' | 'right' | 'middle'
    // ev.x/y/width/height: the item's screen rect, top-left global — the
    // anchor for a popup of your own; plus shift/control/option/command
  }
  if (ev.type === 'menu-activate') { /* ev.id from the spec below */ }
});

const item = native.createStatusItem({
  image: 'bell.badge',       // SF Symbol name — or a surface handle, or PNG bytes
  title: '3',                // beside the image, or alone
  tooltip: 'Notifications',
  length: 'variable',        // 'variable' | 'square' | points
});
native.setStatusItemMenu(item, [               // setMainMenu's item vocabulary
  { id: 1, title: 'Open', iconName: 'macwindow' },
  { separator: true },
  { id: 2, title: 'Quit', key: 'q' },
]);
native.setStatusItem(item, { title: '', visible: false });   // in-place patch
native.setStatusItemMenu(item, null);          // back to click events
native.removeStatusItem(item);
```

Images are **template** by default (`imageTemplate: false` keeps their colours),
so a bitmap icon follows the bar's light/dark the way a symbol does; a surface's
bitmap is taken at the surface's scale, and `imageSize: [w, h]` overrides the
size in points. With a menu set, a left or right click tracks the menu and no
click event fires; a middle click is reported either way. The item stays in
the bar until `removeStatusItem`, whatever happens to the handle, and it is
visible at creation unless told otherwise — AppKit's own memory of a hidden
item (user defaults, by creation order) does not carry over.

For tests: `statusItemInfo(item)` returns what the bar shows (title, tooltip,
visibility, image, length, the menu in `mainMenuInfo`'s shape, the screen
rect), `activateStatusItemMenuItem(item, [i, j, ...])` fires a menu item by
index path, `clickStatusItem(item, kind)` posts a real press-and-release into
the item's window (pump afterwards; declined for left/right while a menu is
set, since that click would open it), and `snapshotStatusItem(item, file)`
writes the composited item to a PNG.

## Pop-up menu (a control's menu)

The menu that drops from a control in a window — a `<select>`'s list, a
pop-up button's — the way `NSPopUpButton`'s does: the current item placed
over the control and checked, the menu at least the control's width, in the
font asked for. It is run through an `NSPopUpButtonCell` that is never drawn,
`performClickWithFrame:inView:`, which is what a browser does for a
`<select>` on macOS, so the placement, the tracking (type-select, the scroll
arrows of a long menu, VoiceOver) and the look are AppKit's own. The items
are `setMainMenu`'s vocabulary.

```js
const menu = native.popUpMenu(win, {
  items: [                     // setMainMenu's item vocabulary
    { id: 1, title: 'Default' },
    { id: 2, title: 'Retro' },
    { separator: true },
    { id: 3, title: 'Chaos', enabled: false },
  ],
  frame: [40, 60, 220, 24],    // the control, in the window's content, top-left, points
  selected: 2,                 // placed over the control, checked; absent: none is
  fontSize: 13,                // the menu's font; the menu font at its own size by default
  fontFamily: 'Avenir Next',   // a family the system has, else the menu font at fontSize
  appearance: 'dark',          // 'light' | 'dark'; absent: the window's
  rtl: false,
}, (id) => {
  // the id chosen, or null for a menu dismissed (Escape, a click outside, cancelPopUpMenu)
});
native.cancelPopUpMenu(menu); // ends the tracking: the callback answers null
```

Tracking is a modal loop. In pump mode it runs inside the call, the thread
being AppKit's for the length of the gesture, and the callback has run when
the call returns. From a worker the handle is answered at the call, the menu
opens from a callout of its own, the answer arrives through the callback, and
`cancelPopUpMenu` can end it while it is open.

For tests: `popUpMenuInfo(menu)` returns an open pop-up as `mainMenuInfo`'s
shape plus `fontFamily`, `fontSize`, `appearance` and `rtl`, and null once
it has answered; `activatePopUpMenuItem(menu, index)` chooses an item the
way tracking would and ends the tracking. In pump mode, keys posted with
`postKeyEvent` before the call are read by the tracking as a person's would
be (`test/popup-menu.js`).

## Cursors

`native.setCursor(name)` shows one of AppKit's cursors by its CSS name. For a
picture of the app's own:

```js
// straight-alpha RGBA, top row first; the hot spot in the picture's pixels;
// `scale` pixels to a point, 2 for one drawn for a retina display
native.setCursorImage(rgba, width, height, hotX, hotY, scale);
```

Either stands until the next cursor is set. Each side is at most 1024 pixels.

## Drawing in the title bar

A window can have its content view cover the whole of it, with AppKit drawing
only the three window buttons over the top: the way a browser puts its tabs
beside them.

```js
const win = native.createWindow2({
  width: 900,
  height: 600, // the content's, and the window's: the bar is inside it
  titleBar: { overlay: true, height: 40 }, // height: points; absent, the system's 28
});

native.setWindowDragRegions(win, [
  { x: 0, y: 0, width: 900, height: 40, drag: true }, // the bar moves the window
  { x: 80, y: 0, width: 200, height: 40, drag: false }, // but not from a tab
]);
```

- `titleBar` is `{ overlay: true, height? }`, or null for a title bar of the
  window's own. `setWindowTitleBar(win, titleBar)` changes it on a live
  window: the content keeps its size and place, and the frame changes around
  it.
- The buttons are centred in the height, as far in from the side as they are
  down and a point more, as AppKit's own taller bars have them. A
  right-to-left system keeps them at the right.
- `getWindowFrame(win).titleBar` is `{ height, buttons }`, or null for a
  window with its own bar. `buttons` is the rectangle of the three in content
  coordinates, to draw clear of, and **null in full screen**, where the bar
  is AppKit's again and slides in over the content. A change is told as
  `window-titlebar { windowNumber, handle?, titleBar }`; in threaded mode one
  follows `window-created`.
- `setWindowDragRegions(win, regions)` says where a press moves the window,
  in content points from the top-left; the last rectangle holding the point
  answers. They are rectangles given ahead of the press because the press is
  answered on the UI thread, with the live event
  `performWindowDragWithEvent:` needs, and a worker cannot be asked there.
  Null, which is how a window starts, is the whole bar; `[]` is nowhere. In
  full screen there is nothing to move, and every press is a `mousedown`.
- A press on a drag area arrives as **`window-drag-press`** and not as
  `mousedown`, and neither its drags nor its release arrive: it is there for
  a renderer to close its menus by. A double-click zooms or minimizes as the
  user set it in System Settings.
- A press on a window button arrives as nothing.

No toolbar is used for the taller bar: an `NSToolbar` takes every click over
it, so nothing drawn there could be pressed. The title bar's container is
resized instead, and the buttons moved, which AppKit undoes inside a change
of the frame or title; they are put back once it has finished.

## Dock & app presence

The handful of things an app shows outside its own windows — the Dock tile and the name
the Dock, the ⌘-Tab switcher and the menu bar print for it — as flat natives on
`ca.native`. Mechanism only: counts, reasons and timing stay in the renderer.

```js
const { native } = require('@windowkit/appkit');

// Activation policy. Decide it before the first window so an agent app never
// flashes a Dock tile: 'regular' (Dock tile, menu bar, ⌘-Tab entry),
// 'accessory' (none of those, windows still work — LSUIElement), 'prohibited'.
native.initApp({ activationPolicy: 'accessory' });
native.setActivationPolicy('regular');       // live switch afterwards -> bool

native.setDockBadge('3');                    // NSDockTile.badgeLabel; null clears
const id = native.requestUserAttention('critical'); // Dock bounce until activated;
                                                    // 'informational' bounces once
native.cancelUserAttention(id);              // ignored while the app is active anyway

// Dock menu (right-click the tile): one menu's worth of the item vocabulary
// setMainMenu takes. Activations arrive on the backend event callback as
// { type: 'menu-activate', id, menu: 'dock' } — menu-bar items say menu: 'main',
// status-item menus menu: 'status'.
native.setDockMenu([{ id: 7, title: 'New Window' }, { separator: true },
                    { id: 8, title: 'Recent', items: [{ id: 9, title: '…' }] }]);
native.setDockMenu(null);

// The display name. Best-effort: an unbundled process (node, bun) is renamed in
// LaunchServices' record of it, which is what the Dock and the switcher read; a
// bundle's Info.plist wins when it declares CFBundleName/CFBundleDisplayName (-> false).
native.setAppName('My App');

native.appInfo(); // -> { activationPolicy, name, dockBadge, active }
```

**Under a launcher** (windowkit/appkit#64), the app's own code may not have run when the app
launches. A threaded-mode launcher calls `initApp()` and `runMain()` on the main thread
before its worker has imported the app's entry, so the app's `initApp({ activationPolicy })`
from the worker comes after `finishLaunching`, by which time an agent app has already shown
its Dock tile. Two ways to set the policy before launch:
- **`APPKIT_ACTIVATION_POLICY=regular|accessory|prohibited`** is read as the app launches,
  whichever call launches it. An unknown name is reported on stderr, and the app launches
  regular.
- **`runMain({ activationPolicy })`** is the policy to launch with when `runMain` is what
  launches the app. If the app is already up, it is a live switch, as `setActivationPolicy` is.

A policy the code gives before launch (`initApp`, `setActivationPolicy`, `runMain`) wins
over the variable. A bundled app says the same with `LSUIElement` in its Info.plist.

`dockMenuInfo()` and `activateDockMenuItem([i, j, …])` mirror `mainMenuInfo()` and
`activateMenuItem()` for tests; both go through the delegate method the Dock itself calls.

## Desktop notifications (UNUserNotificationCenter)

Banners, the Notification Center list and action buttons through the
`UserNotifications` framework — the macOS counterpart of freedesktop's
`org.freedesktop.Notifications`, and the API that replaced the deprecated
`NSUserNotification`. Mechanism only: what to say, when to ask, and what to do
with a refusal stay in the renderer.

```js
const { notifications, native } = require('@windowkit/appkit');

const s = await notifications.settings();
// { available: false, bundleIdentifier: null, reason }            — a bare `node`: fall to another rung
// { available: true, bundleIdentifier, authorizationStatus,        — 'notDetermined' | 'denied' | 'authorized' | 'provisional'
//   alert, sound, badge, notificationCenter, lockScreen,           — 'notSupported' | 'disabled' | 'enabled'
//   criticalAlert, alertStyle, showPreviews, timeSensitive }

await notifications.requestAuthorization(['alert', 'sound', 'badge']);   // the system prompt, once per app -> granted
notifications.setCategories([
  { id: 'download', actions: [{ id: 'open', title: 'Open', foreground: true },
                              { id: 'trash', title: 'Delete', destructive: true }] },
]);
const id = await notifications.post({ title: 'Export finished', body: 'report.pdf — 2.4 MB',
                                      sound: 'default', categoryId: 'download',
                                      userInfo: { path: '/tmp/report.pdf' } });
await notifications.update(id, { title: 'Export finished', body: 'opened' });  // same identifier: replaced in place
notifications.remove(id);                                                    // out of Notification Center

native.setBackendEventCallback((ev) => {
  // 'notification-action'    { identifier, actionId, categoryId, userInfo }   actionId 'default' = a click on the banner
  // 'notification-dismissed' { identifier, reason: 'dismissed', categoryId, userInfo }
});

// the natives underneath, callback-shaped
native.notificationSettings(cb);                             // never throws; cb(settings) once, asynchronously
native.requestNotificationAuthorization(options, cb);        // cb(granted, error)
native.setNotificationCategories(categories);                // replaces the set
native.postNotification(props, cb?) -> identifier;           // cb(error | null) once the system has taken it
native.updateNotification(identifier, props, cb?);           // = post with that identifier
native.removeNotification(identifier | [identifiers]);       // delivered and pending
native.deliveredNotifications(cb); native.notificationCategories(cb);   // readback
native.postNotificationResponse({ identifier, actionId?, dismissed?, ... }); // test-only: a response as the
                                                             // delegate would queue it (no bundle needed)
```

- **The bundle-identity constraint.** The system attributes every banner to an
  app bundle — a `CFBundleIdentifier` Launch Services can see — and
  `UNUserNotificationCenter` raises (`bundleProxyForCurrentProcess is nil`) in
  a process that is none, which is what a bare `node` is. The centre is probed
  once, at `require` time, behind that check; the outcome is
  `settings().available`, with the reason when false. Every other call throws
  an `Error` in that state — never a silent drop — so check `available` and
  fall to another rung (`osascript display notification`, say). To run as a
  bundle, put the executable in `Name.app/Contents/MacOS/` with an
  `Info.plist` that names it and carries `CFBundleIdentifier`, and sign it
  (`codesign --force --deep --sign - Name.app` is enough locally).
- **Authorization** is the system's prompt, shown once per bundle id; until it
  is granted a post is refused with `UNErrorCodeNotificationsNotAllowed`
  (`error.code === 1`, `error.domain === 'UNErrorDomain'`), and the system
  keeps no categories for the app (`notificationCategories` reads back
  empty). The bridge keeps the last set and hands it over again when a
  request is granted.
- **The delegate** is installed at `require` time, before `initApp()` finishes
  launching, so a click that launched the app is delivered too. Responses are
  marshalled onto node's loop and emitted through the backend callback;
  anything that arrives before `setBackendEventCallback` is held and replayed
  at the start of the next `pump2()`, ahead of that tick's input. While the
  app is frontmost, `willPresent` still shows the banner (list and sound too).
- **Dismissals.** The system reports an explicit dismissal only for a category
  carrying `UNNotificationCategoryOptionCustomDismissAction`; every category
  set here carries it (`customDismissAction: false` opts out), and a
  notification with no `categoryId` is filed under a bridge-owned category
  that has it. A banner that times out into Notification Center, or is
  removed by `removeNotification`, is not reported by the system and produces
  no event. `'default'` is the `actionId` of a click on the banner itself, so
  it is not a name for an action of your own.
- `userInfo` is opaque: `JSON.stringify`'d on the way in and parsed back on
  the way out, so whatever JSON can carry round-trips exactly.

## Accessibility display options (reduce motion)

System Settings › Accessibility › Display, as `NSWorkspace` reports it — the switch a renderer
reads before it starts anything that moves on its own ([#31](https://github.com/windowkit/appkit/issues/31)):

```js
native.accessibilityDisplayOptions();
// -> { reduceMotion, reduceTransparency, increaseContrast, differentiateWithoutColor, invertColors }
accessibility.displayOptions();   // the same, on the wrapper
```

A change arrives as a backend event with the same five fields:

```js
{ type: 'accessibility-display-changed', reduceMotion, reduceTransparency, increaseContrast,
  differentiateWithoutColor, invertColors }
```

It comes from `NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification`, delivered on the
main thread inside a `pump2()` like every other event. Nothing is held for a listener that is
not there yet — a setting is a fact rather than a message — so **install the callback, then
query**: the query is the state, the events are what changes it from then on.

Mechanism only: what to do with `reduceMotion` is the renderer's (react-x11: looping
`animation`s never start, a `transition` that ends still runs).

`native.postAccessibilityDisplayChange()` posts the same notification through the same centre,
so the observer path can be exercised without touching the user's settings — test-only, like
`postAppleEvent`; `test/accessibility-display.js` is the check.

## Accessibility: a pushed mirror for VoiceOver

A renderer that draws its own controls describes them to VoiceOver, Voice Control,
Switch Control and Accessibility Inspector by pushing a tree. The bridge keeps it as
`NSAccessibilityElement`s on the main thread and answers AppKit from it synchronously, so a
screen reader never waits on JS, a worker's included. react-x11's Cocoa backend is the user
(`src/cocoa/a11y.js` there); its design record is react-x11's
`design/architecture/macos-accessibility.md`.

```js
native.axUpdate(win, {
  root: [1],            // the window's top-level ids, in order
  focused: 2,           // the focused id, or 0
  nodes: [              // added or changed nodes, whole
    { id: 1, parent: 0, children: [2], role: 'AXGroup', ignored: true, x: 0, y: 0, width: 300, height: 200 },
    { id: 2, parent: 1, children: [], role: 'AXButton', label: 'Save', actions: 1 | 16,
      focusable: true, x: 10, y: 10, width: 80, height: 24 },
  ],
  removed: [],          // ids that are gone
});
native.axFocusChanged(win, 2);            // focus moved: VoiceOver follows
native.axAnnounce(win, 'Saved', false);   // -> whether anybody is listening; true = assertive
native.axClear(win);                      // drop the window's mirror
native.axActive(win);                     // a client read this window in the last 5 s
native.axListening();                     // VoiceOver is on, or anything read lately
```

- **A node** carries `role`, `subrole`, `roleDescription`, `label`, `help`, `identifier`,
  `placeholder`, `value` (a number or a string) with `min`/`max` and `valueDescription`,
  the states `enabled`, `focused`, `focusable`, `selected`, `required`, `header`,
  `expanded` (absent, false or true) and `ignored`, a frame in points relative to the
  window's content (top-left origin; converted to the screen when asked, so a window that
  moves needs no push), the table fields `rowIndex`, `columnIndex`, `rowCount`,
  `columnCount`, `level`, and `actions`: press 1, increment 2, decrement 4, setValue 8,
  focus 16, showMenu 32, cancel 64, expand 128, select 256, scroll 512. Only what is
  pushed is advertised.
- **An ignored node** is kept, so ids and parents keep their shape, and skipped the way
  AppKit skips an ignored view: its children are promoted.
- **A text control** adds `text: { editable, multiline, selectionStart, selectionEnd,
  lines: [{ start, length, x, y, width, height, stops? }] }`, offsets in UTF-16 and
  `stops` the x of each character's leading edge. That answers the character count,
  selection, visible range, line and range queries and `AXBoundsForRange`.
- **Tables and outlines** answer rows, columns (synthesized, one per `columnIndex`), cells,
  headers, selected rows and disclosure from the table fields.
- **Notifications are derived from the diff**: created and destroyed, value, title,
  selected text (with the `userInfo` keys WebKit posts, so VoiceOver speaks the character
  typed rather than the field), selected rows and children, row expanded and collapsed,
  layout changed, and a menu opened or closed for a mirror rooted at `AXMenu`.
- **Events**: an action is `ax-action { handle, windowNumber, id, action, value?, start?,
  length? }`; the bridge answers AppKit YES at once and the renderer decides what happens.
  `ax-wanted { handle, windowNumber }` is the first read after a quiet spell: push now,
  the client is attaching.

`axRead(win, id, attr, param?)`, `axNames`, `axPerform`, `axSet`, `axHitTest(win, x, y)`
and `axFocused` are test hooks: they ask an element through the attribute names an AT uses,
honouring `isAccessibilitySelectorAllowed:` as AppKit's own dispatch does, which in-process
`NSAccessibilityElement` offers no other way to do. `test/accessibility.js` drives them in
pump mode and from a worker. In-process calls need no Accessibility permission.

## Idle time (an empty desk)

How long the user has been away from the keyboard and pointer, across the whole session and
every app — the clock a screen saver keys off (react-x11's `useIdle`,
[react-x11#951](https://github.com/sidorares/react-x11/pull/951)):

```js
native.lastInputMs();   // -> 41250.3: ms since the last keyboard, mouse, trackpad or tablet event
```

It is `CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState,
kCGAnyInputEventType)`, in milliseconds. There is no event: poll it. It asks nothing of AppKit and
needs no permission, so it answers synchronously on whichever thread calls it — before
`initApp`, in pump mode, and from a worker with the main thread parked in `runMain`. It is not
`ioreg`'s `HIDIdleTime`: the two are kept apart, and while they agree at a desk, on CI's VMs this
one ran 3–5 s longer. `test/last-input.js` is the check.

## Mapping to a React reconciler

The shape of a host config on top of this:

| Reconciler op        | @windowkit/appkit                                        |
| -------------------- | -------------------------------------------------------- |
| `createInstance`     | `new Layer()` / `new TextLayer()` / ... per element type |
| `appendChild`        | `parent.add(child)`                                      |
| `removeChild`        | `child.remove()`                                         |
| `commitUpdate`       | `layer.set(diffedProps)`                                 |
| commit batch         | wrap in `withoutAnimations()` (or a `transaction()` to get animated updates for free) |
| `getPublicInstance`  | the `Layer` wrapper (hit-testing gives it back for events) |

Because the tree is retained and properties are mutable, the reconciler diff maps directly
onto layer mutations — no repaint pass, no damage rects; the WindowServer recomposites
only what changed.

## Caveats (POC)

- The pump-on-a-timer model means live window resizing/dragging runs AppKit's internal
  modal loops; input during those is choppy (Core Animation itself is unaffected).
  Threaded mode (above) is the way out.
- No `NSWindowDelegate` wiring yet — window resize is observable only by polling
  `win.size`; sublayers don't autolayout (by design — the reconciler owns layout).
- One shared event callback for all windows; per-window routing would need the window
  handle in the event payload.
- Layer handles are released on GC via External finalizers; native side keeps its own
  retains through the layer tree, so lifetime is safe but not tuned.
- `x64`/`arm64` follows whatever node arch you build with; no prebuilds.

[react-x11]: https://github.com/sidorares/react-x11
