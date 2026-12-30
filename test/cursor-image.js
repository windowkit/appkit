'use strict';
// setCursorImage: the picture is what AppKit's current cursor comes to, at its
// size in points and with its hot spot. Exits 0 when every expectation held.
const assert = require('assert');
const { native } = require('..');

native.initApp({ activationPolicy: 'accessory' });
assert.throws(() => native.setCursorImage(new Uint8Array(4), 4, 4, 0, 0, 1), RangeError);
assert.throws(() => native.setCursorImage(null, 4, 4), TypeError);
native.setCursorImage(new Uint8Array(32 * 16 * 4).fill(200), 32, 16, 8, 4, 2);
const got = native.currentCursorInfo();
assert.deepStrictEqual(got, { width: 16, height: 8, hotX: 4, hotY: 2 });
// a hot spot outside the picture is brought inside it
native.setCursorImage(new Uint8ClampedArray(8 * 8 * 4), 8, 8, 40, -3, 1);
assert.deepStrictEqual(native.currentCursorInfo(), { width: 8, height: 8, hotX: 7, hotY: 0 });
native.setCursor('arrow');
console.log('cursor-image: ok');
process.exit(0);
