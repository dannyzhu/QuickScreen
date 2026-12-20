import { computeTargetDimensions } from './client-logic.mjs';

const appleGain = 'urn:com:apple:photo:2020:aux:hdrgainmap';
export function isHeic(file) {
  return /\.(heic|heif)$/i.test(file.name) || /^image\/hei[cf]$/i.test(file.type);
}

// Recent iPhones include the linear headroom directly in the gain map's XMP.
// Older Apple iOS MakerNotes use signed rational values for tags 33 and 48.
export function headroom(bytes) {
  const text = new TextDecoder('latin1').decode(bytes);
  const version = text.match(/HDRGainMapVersion(?:>|=")([0-9]+)(?:<|")/);
  if (!version || Number(version[1]) < 1) return 1;
  const explicit = text.match(/HDRGainMapHeadroom(?:>|=")([^<"]{1,32})[<"]/);
  let ratio = Number(explicit?.[1]);
  const start = text.indexOf('Apple iOS\0');
  if (!explicit && start >= 0 && start + 16 <= bytes.length) {
    const view = new DataView(bytes.buffer, bytes.byteOffset + start, bytes.length - start);
    const little = view.getUint16(12) === 0x4949;
    const count = view.getUint16(14, little);
    const tags = {};
    for (let i = 16; i < 16 + count * 12 && i + 12 <= view.byteLength; i += 12) {
      const tag = view.getUint16(i, little);
      if ((tag !== 33 && tag !== 48) || view.getUint16(i + 2, little) !== 10) continue;
      const ptr = view.getUint32(i + 8, little);
      if (ptr + 8 <= view.byteLength) tags[tag] = view.getInt32(ptr, little) / view.getInt32(ptr + 4, little);
    }
    const a = tags[33], b = tags[48];
    if (Number.isFinite(a) && Number.isFinite(b)) {
      const stops = a < 1 ? (b <= 0.01 ? 1.8 - 20*b : 1.601 - 0.101*b)
        : (b <= 0.01 ? 3 - 70*b : 2.303 - 0.303*b);
      ratio = 2 ** Math.max(0, stops);
    }
  }
  return Number.isFinite(ratio) && ratio > 1 ? Math.min(16, ratio) : 1;
}

// libheif-js 1.23.7 exposes auxiliary images only through its C/Wasm ABI.
// A struct heif_error is returned through the first (scratch) pointer.
function findGain(lib, handle, scratch) {
  const count = lib._heif_image_handle_get_list_of_auxiliary_image_IDs(handle, 0, scratch + 32, 64);
  for (let i = 0; i < count; i++) {
    const id = lib.HEAPU32[(scratch + 32) / 4 + i];
    lib._heif_image_handle_get_auxiliary_image_handle(scratch, handle, id, scratch + 16);
    if (lib.HEAP32[scratch / 4]) continue;
    const aux = lib.HEAPU32[scratch / 4 + 4];
    lib._heif_image_handle_get_auxiliary_type(scratch, aux, scratch + 20);
    if (!lib.HEAP32[scratch / 4]) {
      const p = lib.HEAPU32[scratch / 4 + 5];
      const type = new TextDecoder().decode(lib.HEAPU8.subarray(p, p + appleGain.length + 1));
      lib._heif_image_handle_release_auxiliary_type(aux, scratch + 20);
      if (type === appleGain + '\0') return aux;
    }
    lib._heif_image_handle_release(aux);
  }
  return 0;
}

function decodePlane(lib, handle, scratch, limit, mono) {
  const w = lib._heif_image_handle_get_width(handle), h = lib._heif_image_handle_get_height(handle);
  if (w <= 0 || h <= 0 || w > 16384 || h > 16384 || w*h > 52e6) throw Error('HEIC 尺寸超限');
  // Request oriented RGBA8 (1/11) or the untagged, single-channel gain map (2/0).
  lib._heif_decode_image(scratch, handle, scratch + 16, mono ? 2 : 1, mono ? 0 : 11, 0);
  if (lib.HEAP32[scratch / 4]) throw Error('HEIC 解码失败');
  const image = lib.HEAPU32[scratch / 4 + 4];
  try {
    const channel = mono ? 0 : 10;
    const ptr = lib._heif_image_get_plane_readonly(image, channel, scratch + 20);
    const stride = lib.HEAP32[scratch / 4 + 5], bpp = mono ? 1 : 4;
    if (!ptr || stride < w*bpp || ptr + (h-1)*stride + w*bpp > lib.HEAPU8.length ||
        lib._heif_image_get_width(image, channel) !== w || lib._heif_image_get_height(image, channel) !== h ||
        (mono && lib._heif_image_get_bits_per_pixel(image, channel) !== 8)) throw Error('HEIC 图层无效');
    const { width, height } = computeTargetDimensions(w, h, limit.width, limit.height);
    // Area average without allocating an extra full-size RGBA copy of a 24/48 MP photo.
    const data = new Uint8ClampedArray(width*height*4), src = lib.HEAPU8;
    for (let y = 0, out = 0; y < height; y++) {
      const first = Math.floor(y*h/height), end = Math.floor((y+1)*h/height);
      for (let x = 0; x < width; x++) {
        const left = Math.floor(x*w/width), right = Math.floor((x+1)*w/width);
        let r = 0, g = 0, b = 0;
        for (let row = first; row < end; row++) {
          let p = ptr + row*stride + left*bpp;
          for (let col = left; col < right; col++, p += bpp) {
            r += src[p];
            if (!mono) { g += src[p+1]; b += src[p+2]; }
          }
        }
        const n = (end-first)*(right-left);
        data[out++] = r/n; data[out++] = (mono ? r : g)/n; data[out++] = (mono ? r : b)/n; data[out++] = 255;
      }
    }
    return {width, height, data};
  } finally {
    lib._heif_image_release(image);
  }
}

export function decodeHeic(lib, bytes) {
  const images = new lib.HeifDecoder().decode(bytes);
  const scratch = lib._malloc(32 + 64*4);
  if (!scratch) throw Error('HEIC 内存不足');
  let aux = 0;
  try {
    const primary = images.find(img => img.is_primary());
    if (!primary) throw Error('无法识别 HEIC 主图');
    const handle = primary.handle.$$.ptr;
    const base = decodePlane(lib, handle, scratch, {width:3840, height:2160}, false);
    base.p3 = new TextDecoder('utf-16be').decode(bytes.subarray(0, 65536)).includes('Display P3') ||
      new TextDecoder('utf-16be').decode(bytes.subarray(1, 65536)).includes('Display P3');
    const ratio = headroom(bytes);
    if (ratio > 1) {
      aux = findGain(lib, handle, scratch);
      if (aux) {
        try {
          const gain = decodePlane(lib, aux, scratch, {width:1920, height:1080}, true);
          if (Math.abs(base.width*gain.height / (base.height*gain.width) - 1) < 0.01)
            return {base, gain, ratio};
        } catch { /* Unsupported gain planes can still use the SDR rendition. */ }
      }
    }
    return {base, ratio:1};
  } finally {
    if (aux) lib._heif_image_handle_release(aux);
    lib._free(scratch);
    images.forEach(img => img.free());
  }
}

if (typeof WorkerGlobalScope !== 'undefined' && self instanceof WorkerGlobalScope) {
  self.onmessage = async ({data}) => {
    try {
      const build = (await import('./libheif.mjs')).default;
      const result = decodeHeic(await build(), new Uint8Array(data));
      const transfers = [result.base.data.buffer];
      if (result.gain) transfers.push(result.gain.data.buffer);
      self.postMessage(result, transfers);
    } catch (err) { self.postMessage({error: err.message || 'HEIC 解码失败'}); }
  };
}

function asJpeg({data, width, height, p3}) {
  const canvas = document.createElement('canvas');
  canvas.width = width;
  canvas.height = height;
  const ctx = canvas.getContext('2d', {colorSpace: 'srgb'});
  ctx.putImageData(new ImageData(data, width, height, {colorSpace: p3 ? 'display-p3' : 'srgb'}), 0, 0);
  return new Promise((resolve, reject) => canvas.toBlob(blob =>
    blob?.type === 'image/jpeg' ? resolve(blob) : reject(Error('JPEG 编码失败')), 'image/jpeg', 0.94));
}

export async function prepareHeic(file) {
  if (file.size > 24*1024*1024) throw Error('HEIC 原图不能超过 24 MiB');
  const buffer = await file.arrayBuffer();
  const worker = new Worker(new URL('./heic.mjs', import.meta.url), {type:'module'});
  let timer;
  try {
    const {base, gain, ratio} = await new Promise((resolve, reject) => {
      timer = setTimeout(() => reject(Error('HEIC 解码超时')), 90000);
      worker.onerror = () => reject(Error('无法加载本地 HEIC 解码器'));
      worker.onmessage = ({data}) => data.error ? reject(Error(data.error)) : resolve(data);
      worker.postMessage(buffer, [buffer]);
    });
    worker.terminate();
    const form = new FormData();
    form.append('original', file);
    form.append('base', await asJpeg(base), 'base.jpg');
    if (gain) form.append('gain', await asJpeg(gain), 'gain.jpg');
    return {form, ratio};
  } finally {
    clearTimeout(timer);
    worker.terminate();
  }
}
