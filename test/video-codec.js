'use strict';
// H.264 and HEVC a frame at a time (src/videocodec.mm): frames of a known
// picture encoded, their bytes decoded again, and the pictures that come back
// held to the ones that went in — the sizes, and the colours of a square
// that moves, to within what a lossy codec at a generous rate leaves. Also:
// the first frame is a key frame with its parameter sets in front, Annex-B
// all through; a key frame asked for comes; a decoder made again by a new
// size's parameter sets keeps decoding; the verbs refuse what they cannot
// do; the same on a worker's thread; and a codec left open holds no process
// open, which this file's own exit shows.
// Exits 0 when every expectation held.

const { Worker, isMainThread, parentPort } = require('worker_threads');
const { native } = require('..');

const fail = (msg, ...rest) => {
  console.error('video-codec:', msg, ...rest);
  process.exit(1);
};

// One I420 frame: a grey ground with a red square at `x`.
function frame(width, height, x) {
  const cw = width >> 1;
  const ch = height >> 1;
  const y = new Uint8Array(width * height).fill(128);
  const u = new Uint8Array(cw * ch).fill(128);
  const v = new Uint8Array(cw * ch).fill(128);
  const side = Math.min(width, height) >> 2;
  // BT.601 video range red
  for (let r = 16; r < 16 + side; r++) {
    for (let c = x; c < x + side; c++) {
      y[r * width + c] = 81;
      u[(r >> 1) * cw + (c >> 1)] = 90;
      v[(r >> 1) * cw + (c >> 1)] = 240;
    }
  }
  return {
    format: 'I420',
    width,
    height,
    planes: [y, u, v],
    strides: [width, cw, cw],
  };
}

const naluTypes = (data, hevc) => {
  const types = [];
  for (let i = 0; i + 3 < data.length; i++) {
    if (data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 0 && data[i + 3] === 1) {
      types.push(hevc ? (data[i + 4] >> 1) & 0x3f : data[i + 4] & 0x1f);
      i += 3;
    }
  }
  return types;
};

const sample = (pic, px, py) => {
  const cw = pic.strides[1];
  return [
    pic.planes[0][py * pic.strides[0] + px],
    pic.planes[1][(py >> 1) * cw + (px >> 1)],
    pic.planes[2][(py >> 1) * cw + (px >> 1)],
  ];
};
const near = (a, b, d = 12) => a.every((x, i) => Math.abs(x - b[i]) <= d);

async function loopback(codec, sizes, where) {
  const hevc = codec === 'hevc';
  const coded = [];
  const pictures = [];
  const errors = [];
  let key = false;
  for (const [width, height] of sizes) {
    const encoded = [];
    const enc = native.createVideoEncoder(
      { codec, width, height, frameRate: 30, bitRate: 4_000_000, profile: hevc ? 'main' : 'constrained-baseline' },
      (err, out) => (err ? errors.push(err) : encoded.push(out)),
    );
    const total = 12;
    for (let i = 0; i < total; i++) {
      const asked = i === 8;
      if (!native.videoEncode(enc, frame(width, height, 16 + i * 4), i * 33.3, { key: asked })) {
        fail(`${where} ${codec}: videoEncode refused frame ${i}`);
      }
    }
    const deadline = Date.now() + 5000;
    while (encoded.length < total && !errors.length && Date.now() < deadline) {
      await new Promise((r) => setTimeout(r, 10));
    }
    native.closeVideoEncoder(enc);
    if (errors.length) fail(`${where} ${codec}: encoder said`, errors[0].message);
    if (encoded.length < total) fail(`${where} ${codec}: ${encoded.length} of ${total} frames came back`);
    const first = encoded[0];
    if (!first.key) fail(`${where} ${codec}: the first frame is no key frame`);
    const types = naluTypes(first.data, hevc);
    const sets = hevc ? [32, 33, 34] : [7, 8];
    if (!sets.every((t) => types.includes(t))) {
      fail(`${where} ${codec}: the first frame's units are ${types}, no parameter sets in front`);
    }
    if (!encoded[8].key) fail(`${where} ${codec}: the key frame asked for at frame 8 did not come`);
    if (encoded.slice(1, 8).some((f) => f.key)) {
      fail(`${where} ${codec}: a key frame came that nobody asked for`);
    }
    if (encoded.map((f) => f.time).join() !== encoded.map((_, i) => i * 33.3).join()) {
      fail(`${where} ${codec}: times came back as`, encoded.map((f) => f.time));
    }
    key = true;
    coded.push(...encoded.map((f) => ({ ...f, width, height })));
  }

  const dec = native.createVideoDecoder({ codec }, (err, pic) =>
    err ? errors.push(err) : pictures.push(pic),
  );
  for (const f of coded) native.videoDecode(dec, f.data, f.time);
  const deadline = Date.now() + 5000;
  while (pictures.length < coded.length && !errors.length && Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, 10));
  }
  native.closeVideoDecoder(dec);
  if (errors.length) fail(`${where} ${codec}: decoder said`, errors[0].message);
  if (pictures.length !== coded.length) {
    fail(`${where} ${codec}: ${pictures.length} of ${coded.length} pictures came back`);
  }
  pictures.forEach((pic, i) => {
    const f = coded[i];
    if (pic.width !== f.width || pic.height !== f.height) {
      fail(`${where} ${codec}: picture ${i} is ${pic.width}x${pic.height}, sent ${f.width}x${f.height}`);
    }
    const n = i % 12;
    const side = Math.min(f.width, f.height) >> 2;
    const inside = sample(pic, 16 + n * 4 + (side >> 1), 16 + (side >> 1));
    const outside = sample(pic, f.width - 8, f.height - 8);
    if (!near(inside, [81, 90, 240])) fail(`${where} ${codec}: picture ${i}'s square reads`, inside);
    if (!near(outside, [128, 128, 128])) fail(`${where} ${codec}: picture ${i}'s ground reads`, outside);
  });
  return key;
}

function refusals() {
  const throws = (fn, what) => {
    try {
      fn();
    } catch (e) {
      if (!(e instanceof Error) || !e.message) fail(`${what}: threw no message`);
      return;
    }
    fail(`${what}: did not throw`);
  };
  throws(() => native.createVideoEncoder({ codec: 'vp8', width: 64, height: 64 }, () => {}), 'a codec it has not');
  throws(() => native.createVideoEncoder({ codec: 'h264', width: 0, height: 64 }, () => {}), 'a width of 0');
  throws(() => native.createVideoDecoder({ codec: 'av9' }, () => {}), 'a decoder it has not');
  const enc = native.createVideoEncoder({ codec: 'h264', width: 64, height: 64 }, () => {});
  throws(() => native.videoEncode(enc, frame(32, 32, 0), 0), 'a frame of another size');
  throws(
    () => native.videoEncode(enc, { ...frame(64, 64, 0), planes: [new Uint8Array(10)] }, 0),
    'a plane too short',
  );
  native.closeVideoEncoder(enc);
  if (native.videoEncode(enc, frame(64, 64, 0), 0) !== false) fail('a closed encoder took a frame');
  throws(
    () => native.createVideoEncoder({ codec: 'hevc', width: 64, height: 64, maxSliceBytes: 1100 }, () => {}),
    'an HEVC slice limit',
  );
  native.closeVideoEncoder(enc); // twice is nothing
  const dec = native.createVideoDecoder({ codec: 'h264' }, () => fail('an answer to a refused frame'));
  // a slice with no parameter sets ever seen: refused at the call
  throws(() => native.videoDecode(dec, new Uint8Array([0, 0, 0, 1, 0x41, 0x9a, 1, 2]), 0), 'a frame before any SPS');
  throws(() => native.videoDecode(dec, new Uint8Array([1, 2, 3]), 0), 'no access unit at all');
  native.closeVideoDecoder(dec);
  if (native.videoDecode(dec, new Uint8Array([0, 0, 0, 1, 0x65]), 0) !== false) fail('a closed decoder took a frame');
}

// maxSliceBytes is a limit held or a throw, never a limit ignored: where an
// encoder takes it, no slice of a noisy frame is past it
async function sliceLimit(where) {
  const limit = 1100;
  let enc;
  try {
    enc = native.createVideoEncoder(
      { codec: 'h264', width: 320, height: 240, bitRate: 2_000_000, maxSliceBytes: limit },
      (err, out) => (err ? errors.push(err) : coded.push(out)),
    );
  } catch (e) {
    if (!/maxSliceBytes/.test(e.message)) fail(`${where}: the refusal says`, e.message);
    console.log(`video-codec: ${where}: maxSliceBytes refused here:`, e.message);
    return;
  }
  const coded = [];
  const errors = [];
  for (let i = 0; i < 4; i++) {
    const f = frame(320, 240, 0);
    for (let k = 0; k < f.planes[0].length; k++) f.planes[0][k] = (k * 7919 + i * 31) & 255;
    native.videoEncode(enc, f, i);
  }
  const deadline = Date.now() + 5000;
  while (coded.length < 4 && !errors.length && Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, 10));
  }
  native.closeVideoEncoder(enc);
  if (coded.length < 4) fail(`${where}: the sliced encoder answered ${coded.length} of 4`);
  for (const { data } of coded) {
    let at = -1;
    for (let i = 0; i + 3 <= data.length; i++) {
      const start = i + 3 < data.length && !data[i] && !data[i + 1] && !data[i + 2] && data[i + 3] === 1;
      if (!start && i + 3 < data.length) continue;
      const end = start ? i : data.length;
      if (at >= 0 && [1, 5].includes(data[at] & 0x1f) && end - at > limit) {
        fail(`${where}: a slice of ${end - at} bytes, past the ${limit} the encoder took`);
      }
      if (start) at = i + 4;
      i += start ? 3 : 0;
    }
  }
}

async function run(where) {
  const support = native.videoCodecSupport();
  const has = (dir, c) => support[dir].some((row) => row.codec === c);
  if (!has('encode', 'h264') || !has('decode', 'h264')) {
    fail(`${where}: no H.264 in`, JSON.stringify(support));
  }
  refusals();
  await sliceLimit(where);
  // two sizes, so the decoder's format description is made again between them
  await loopback('h264', [
    [320, 240],
    [640, 360],
  ], where);
  if (has('encode', 'hevc') && has('decode', 'hevc')) {
    await loopback('hevc', [[320, 240]], where);
  } else {
    console.log(`video-codec: ${where}: no HEVC here, skipped`);
  }
  // left open: must not hold the process
  native.createVideoDecoder({ codec: 'h264' }, () => {});
  native.createVideoEncoder({ codec: 'h264', width: 64, height: 64 }, () => {});
}

if (isMainThread) {
  run('main thread')
    .then(
      () =>
        new Promise((resolve, reject) => {
          const w = new Worker(__filename);
          w.on('message', (m) => (m === 'ok' ? resolve() : reject(new Error(m))));
          w.on('error', reject);
          w.on('exit', (code) => code && reject(new Error(`worker exited ${code}`)));
        }),
    )
    .then(() => console.log('video-codec: ok'))
    .catch((e) => fail(e.message));
  // a deadline the exit has to beat, unref'd, so an open codec that held the
  // loop would show as this firing
  setTimeout(() => fail('the process did not end: an open codec held it'), 20000).unref();
} else {
  run('worker').then(() => parentPort.postMessage('ok'), (e) => parentPort.postMessage(e.message));
}
