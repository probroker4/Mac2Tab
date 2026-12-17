#!/usr/bin/env node
// Reference encoder for the Mac2Tab wire protocol (see protocol/PROTOCOL.md).
// Regenerates protocol/vectors.tsv. Deliberately independent of the Swift and
// Kotlin codecs so the three implementations check each other.
//
//   node scripts/make-vectors.mjs           rewrite protocol/vectors.tsv
//   node scripts/make-vectors.mjs --check   exit 1 if the file is out of date

import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const target = join(root, 'protocol', 'vectors.tsv');

const u8 = (v) => Buffer.from([v & 0xff]);
const u16 = (v) => { const b = Buffer.alloc(2); b.writeUInt16BE(v); return b; };
const u32 = (v) => { const b = Buffer.alloc(4); b.writeUInt32BE(v >>> 0); return b; };
const u64 = (v) => { const b = Buffer.alloc(8); b.writeBigUInt64BE(BigInt(v)); return b; };
const hex = (s) => Buffer.from(s, 'hex');
const message = (type, ...parts) => {
  const payload = Buffer.concat(parts);
  return Buffer.concat([u8(type), u32(payload.length), payload]);
};

const ACTIONS = ['down', 'move', 'up', 'cancel'];

const hello = (version, width, height, dpi, refreshMilliHz) => ({
  bytes: message(1, u16(version), u32(width), u32(height), u32(dpi), u32(refreshMilliHz)),
  desc: `HELLO version=${version} width=${width} height=${height} dpi=${dpi} refreshMilliHz=${refreshMilliHz}`,
});
const config = (width, height, data) => ({
  bytes: message(2, u32(width), u32(height), hex(data)),
  desc: `CONFIG width=${width} height=${height} data=${data}`,
});
const frame = (ptsMicros, keyframe, data) => ({
  bytes: message(3, u64(ptsMicros), u8(keyframe ? 1 : 0), hex(data)),
  desc: `FRAME ptsMicros=${ptsMicros} keyframe=${keyframe} data=${data}`,
});
const touch = (action, timeMillis, pointers) => ({
  bytes: message(4, u8(ACTIONS.indexOf(action)), u32(timeMillis), u8(pointers.length),
    ...pointers.flatMap(([id, x, y]) => [u8(id), u16(x), u16(y)])),
  desc: `TOUCH action=${action} timeMillis=${timeMillis} pointers=[${pointers.map(([id, x, y]) => `${id}:${x},${y}`).join(' ')}]`,
});
const keyframeRequest = () => ({ bytes: message(5), desc: 'KEYFRAME_REQ' });
const ping = (nanos) => ({ bytes: message(6, u64(nanos)), desc: `PING nanos=${nanos}` });
const pong = (nanos) => ({ bytes: message(7, u64(nanos)), desc: `PONG nanos=${nanos}` });

const vectors = {
  hello_2560x1600: hello(1, 2560, 1600, 320, 60000),
  hello_1920x1200_120hz: hello(1, 1920, 1200, 240, 120000),
  config_sps_pps: config(2560, 1600, '000000016742000000000168ce'),
  config_empty: config(1280, 800, ''),
  frame_key: frame(1000000n, true, '00000001658884'),
  frame_delta: frame(1016666n, false, '00000001419a'),
  frame_empty_maxpts: frame(18446744073709551615n, false, ''),
  touch_down_one: touch('down', 5000, [[0, 32768, 16384]]),
  touch_move_two: touch('move', 5016, [[0, 1000, 2000], [1, 65535, 0]]),
  touch_up_none: touch('up', 5100, []),
  touch_cancel_maxtime: touch('cancel', 4294967295, []),
  touch_high_pointer_id: touch('move', 1, [[255, 65535, 65535]]),
  keyframe_request: keyframeRequest(),
  ping: ping(81985529216486895n),
  pong_max: pong(18446744073709551615n),
};

const text = Object.entries(vectors)
  .map(([name, v]) => `${name}\t${v.bytes.toString('hex')}\t${v.desc}\n`)
  .join('');

if (process.argv.includes('--check')) {
  if (readFileSync(target, 'utf8') !== text) {
    console.error('protocol/vectors.tsv is out of date; run node scripts/make-vectors.mjs');
    process.exit(1);
  }
  console.log(`vectors.tsv matches the reference encoder (${Object.keys(vectors).length} vectors)`);
} else {
  writeFileSync(target, text);
  console.log(`wrote ${Object.keys(vectors).length} vectors to ${target}`);
}
