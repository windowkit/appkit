// playerCanPlayType answers what AVFoundation plays, a type's `codecs`
// counted, as a page's canPlayType asks before it picks a source: H.264
// always, VP9 once its supplemental decoder is registered (as a player does),
// and nothing for a container AVFoundation does not read or a codec it does
// not know. AV1 is the machine's: hardware decode only, an M3 or later.
'use strict';
const assert = require('assert');
const { native } = require('..');

const can = (t) => native.playerCanPlayType(t);
assert.strictEqual(can('video/mp4'), true);
assert.strictEqual(can('video/mp4; codecs="avc1.42E01E, mp4a.40.2"'), true);
assert.strictEqual(can('video/mp4; codecs="vp09.00.10.08"'), true, 'VP9 is registered first');
assert.strictEqual(can('video/webm; codecs="vp9"'), false, 'no WebM reader');
assert.strictEqual(can('video/mp4; codecs="bogus"'), false);
assert.strictEqual(can('text/plain'), false);
assert.strictEqual(can(''), false);
assert.throws(() => native.playerCanPlayType(3), TypeError);
const av1 = can('video/mp4; codecs="av01.0.05M.10"');
assert.strictEqual(typeof av1, 'boolean');
console.log(`player-can-play: ok (AV1 ${av1 ? 'plays' : 'does not play'} on this Mac)`);
