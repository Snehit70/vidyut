import { inflateSync } from "node:zlib";

function segment(marker: number, body: number[]): number[] {
  const length = body.length + 2;
  return [0xff, marker, length >> 8, length & 0xff, ...body];
}

const text = (value: string) => [...Buffer.from(value, "latin1")];

/** The start of a JPEG, up to the picture data. */
export function jpegHeaders(options: {
  components?: number;
  orientation?: number;
  profile?: number[][];
} = {}): Uint8Array {
  const { components = 3, orientation, profile = [] } = options;
  return new Uint8Array([
    0xff, 0xd8,
    ...(orientation === undefined
      ? []
      : segment(0xe1, [
          ...text("Exif\0\0MM\0*"), 0, 0, 0, 8,
          0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, orientation, 0, 0,
        ])),
    ...profile.flatMap((part, index) =>
      segment(0xe2, [...text("ICC_PROFILE\0"), index + 1, profile.length, ...part])),
    ...segment(0xc0, [8, 0, 1, 0, 1, components, ...new Array(components * 3).fill(0)]),
    ...segment(0xda, [0]),
  ]);
}

export function ppm(width: number, height: number, pixels: number[]): Uint8Array {
  return new Uint8Array([...text(`P6\n${width} ${height}\n255\n`), ...pixels]);
}

/** Reads back an RGB PNG whose rows all use the Sub filter. */
export function readPng(data: Uint8Array) {
  const bytes = Buffer.from(data);
  const chunks = new Map<string, Buffer>();
  for (let offset = 8; offset < bytes.length; ) {
    const length = bytes.readUInt32BE(offset);
    chunks.set(bytes.toString("latin1", offset + 4, offset + 8), bytes.subarray(offset + 8, offset + 8 + length));
    offset += length + 12;
  }
  const width = chunks.get("IHDR")!.readUInt32BE(0);
  const height = chunks.get("IHDR")!.readUInt32BE(4);
  const rows = inflateSync(chunks.get("IDAT")!);
  const pixels: number[] = [];
  for (let row = 0; row < height; row++) {
    const start = row * (width * 3 + 1);
    if (rows[start] !== 1) throw new Error(`Row ${row} uses filter ${rows[start]}`);
    const line: number[] = [];
    for (let i = 0; i < width * 3; i++) {
      line.push((rows[start + 1 + i]! + (line[i - 3] ?? 0)) & 0xff);
    }
    pixels.push(...line);
  }
  return { width, height, pixels, profile: chunks.get("iCCP") };
}
