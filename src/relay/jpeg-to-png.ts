import { crc32, deflate, deflateSync } from "node:zlib";
import { promisify } from "node:util";

const deflateAsync = promisify(deflate);

/** `djpeg` arguments whose output {@link pngFromPpm} reads. */
export const djpegArgs = ["-rgb", "-pnm"];

/** How much to filter before letting the relay serve its sockets. */
const filterSliceBytes = 4 * 1024 * 1024;

export interface JpegInfo {
  /** The embedded colour profile, which the PNG has to carry along. */
  colorProfile?: Uint8Array;
}

/**
 * Reads the headers of a JPEG that a plain decode reproduces faithfully.
 * Returns undefined for anything else: another format, greyscale, CMYK,
 * 12-bit, or a photo its EXIF data says to turn.
 */
export function readSimpleJpeg(data: Uint8Array): JpegInfo | undefined {
  if (data[0] !== 0xff || data[1] !== 0xd8) return undefined;
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const profileParts = new Map<number, Uint8Array>();
  let profileCount = 0;
  let simpleFrame = false;

  let offset = 2;
  while (offset + 4 <= data.length) {
    if (data[offset] !== 0xff) return undefined;
    const marker = data[offset + 1]!;
    if (marker === 0xff) {
      offset += 1; // Padding between segments.
      continue;
    }
    const length = view.getUint16(offset + 2);
    const segment = data.subarray(offset + 4, offset + 2 + length);
    if (length < 2 || offset + 2 + length > data.length) return undefined;

    if (marker === 0xda) break; // The picture itself starts here.
    if (marker >= 0xc0 && marker <= 0xc2) {
      const [bits, components] = [segment[0], segment[5]];
      if (bits !== 8 || components !== 3) return undefined;
      simpleFrame = true;
    } else if (marker === 0xe1 && startsWith(segment, "Exif\0\0")) {
      if (exifOrientation(segment.subarray(6)) !== 1) return undefined;
    } else if (marker === 0xe2 && startsWith(segment, "ICC_PROFILE\0")) {
      profileCount = segment[13] ?? 0;
      profileParts.set(segment[12] ?? 0, segment.subarray(14));
    }
    offset += 2 + length;
  }
  if (!simpleFrame) return undefined;
  if (profileParts.size === 0) return {};

  const parts: Uint8Array[] = [];
  for (let index = 1; index <= profileCount; index++) {
    const part = profileParts.get(index);
    if (!part) return undefined;
    parts.push(part);
  }
  return { colorProfile: new Uint8Array(Buffer.concat(parts)) };
}

/**
 * Wraps `djpeg` output in a PNG, or returns undefined if it is not a whole
 * 8-bit RGB picture. The Sub filter and zlib level 1 suit a PNG that only
 * lives in this laptop's clipboard.
 */
export async function pngFromPpm(ppm: Uint8Array, info: JpegInfo): Promise<Uint8Array | undefined> {
  const header = /^P6\s(\d+)\s(\d+)\s255\s/.exec(Buffer.from(ppm.subarray(0, 40)).toString("latin1"));
  if (!header) return undefined;
  const width = Number(header[1]);
  const height = Number(header[2]);
  const stride = width * 3;
  const pixels = ppm.subarray(header[0].length);
  if (stride === 0 || height === 0 || pixels.length !== stride * height) return undefined;

  const filtered = new Uint8Array((stride + 1) * height);
  let sliceStart = 0;
  for (let row = 0; row < height; row++) {
    const from = row * stride;
    const to = row * (stride + 1) + 1;
    filtered[to - 1] = 1; // Sub: each byte as its difference from the pixel to its left.
    filtered[to] = pixels[from]!;
    filtered[to + 1] = pixels[from + 1]!;
    filtered[to + 2] = pixels[from + 2]!;
    for (let i = 3; i < stride; i++) {
      filtered[to + i] = pixels[from + i]! - pixels[from + i - 3]!;
    }
    if (from - sliceStart >= filterSliceBytes) {
      sliceStart = from;
      await new Promise((resolve) => setImmediate(resolve));
    }
  }

  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr.set([8, 2, 0, 0, 0], 8); // 8 bits, RGB, default compression, filter, no interlace.

  const chunks = [Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), chunk("IHDR", ihdr)];
  if (info.colorProfile) {
    const name = Buffer.from("icc\0\0", "latin1"); // Name, then compression method 0.
    chunks.push(chunk("iCCP", Buffer.concat([name, deflateSync(info.colorProfile)])));
  }
  chunks.push(chunk("IDAT", await deflateAsync(filtered, { level: 1 })), chunk("IEND", Buffer.alloc(0)));
  return new Uint8Array(Buffer.concat(chunks));
}

function chunk(type: string, body: Uint8Array): Buffer {
  const out = Buffer.alloc(body.length + 12);
  out.writeUInt32BE(body.length, 0);
  out.write(type, 4, "latin1");
  out.set(body, 8);
  out.writeUInt32BE(crc32(out.subarray(4, body.length + 8)), body.length + 8);
  return out;
}

/** The orientation tag, 1 when absent. Undefined when the data makes no sense. */
function exifOrientation(tiff: Uint8Array): number | undefined {
  if (tiff.length < 8) return undefined;
  const view = new DataView(tiff.buffer, tiff.byteOffset, tiff.byteLength);
  const order = view.getUint16(0);
  if (order !== 0x4949 && order !== 0x4d4d) return undefined;
  const little = order === 0x4949;
  const directory = view.getUint32(4, little);
  if (directory + 2 > tiff.length) return undefined;
  const count = view.getUint16(directory, little);
  for (let i = 0; i < count; i++) {
    const entry = directory + 2 + i * 12;
    if (entry + 12 > tiff.length) return undefined;
    if (view.getUint16(entry, little) === 0x0112) return view.getUint16(entry + 8, little);
  }
  return 1;
}

function startsWith(data: Uint8Array, text: string): boolean {
  if (data.length < text.length) return false;
  for (let i = 0; i < text.length; i++) {
    if (data[i] !== text.charCodeAt(i)) return false;
  }
  return true;
}
