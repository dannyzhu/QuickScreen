import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import build from '../../tv-web/src/main/resources/web-admin/libheif.mjs';
import { isHeic, headroom, decodeHeic } from '../src/heic.mjs';

// Synthetic 320x180 gradient with a horizontal 160x90 Apple HDR gain plane.
const photo = readFileSync(new URL('./gradient.heic', import.meta.url));
test('HEIC can be selected even when the browser omits its MIME type', () => {
  assert.ok(isHeic({name:'test.HEIC', type:''}));
  assert.ok(isHeic({name:'test', type:'image/heif'}));
  assert.ok(!isHeic({name:'test.jpg', type:'image/jpeg'}));
});

test('bundled offline decoder reads Apple HDR and matches base and gain orientation', async () => {
  const {base, gain, ratio} = decodeHeic(await build(), photo);
  assert.deepEqual([base.width, base.height, gain.width, gain.height], [320,180,160,90]);
  assert.equal(ratio, 3.6);
  assert.ok(gain.data[0] < 10 && gain.data.at(-4) > 240);
  assert.ok(base.data[0] < base.data.at(-4));
});

test('missing or invalid headroom metadata never invents HDR', async () => {
  const copy = Buffer.from(photo);
  copy.fill(32, copy.indexOf('HDRGainMapVersion'), copy.indexOf('HDRGainMapVersion') + 17);
  const {gain, ratio} = decodeHeic(await build(), copy);
  assert.equal(gain, undefined);
  assert.equal(ratio, 1);
  assert.equal(headroom(Buffer.from('HDRGainMapVersion>1< HDRGainMapHeadroom>0<')), 1);
});

test('oversized HDR gain is bounded', () => {
  assert.equal(headroom(Buffer.from('HDRGainMapVersion>1< HDRGainMapHeadroom>500<')), 16);
});

test('legacy Apple MakerNotes use big-endian signed rational tags', () => {
  const note = Buffer.alloc(64);
  note.write('Apple iOS');
  note.write('MM', 12);
  note.writeUInt16BE(2, 14);
  for (const [offset, tag, value] of [[16, 33, 1], [28, 48, 0]]) {
    note.writeUInt16BE(tag, offset);
    note.writeUInt16BE(10, offset+2);
    note.writeUInt32BE(1, offset+4);
    note.writeUInt32BE(offset+24, offset+8);
    note.writeInt32BE(value, offset+24);
    note.writeInt32BE(1, offset+28);
  }
  const bytes = Buffer.concat([note, Buffer.from('HDRGainMapVersion>1<')]);
  assert.equal(headroom(bytes), 8);
  bytes.writeUInt32BE(4096, 24);
  assert.equal(headroom(bytes), 1);
});
