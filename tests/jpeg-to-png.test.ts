import { describe, expect, test } from "bun:test";
import { inflateSync } from "node:zlib";
import { pngFromPpm, readSimpleJpeg } from "../src/relay/jpeg-to-png";
import { jpegHeaders, ppm, readPng } from "./jpeg-fixtures";

describe("readSimpleJpeg", () => {
  test("accepts an ordinary JPEG and joins its colour profile", () => {
    expect(readSimpleJpeg(jpegHeaders())).toEqual({});
    expect(readSimpleJpeg(jpegHeaders({ orientation: 1, profile: [[1, 2], [3]] }))).toEqual({
      colorProfile: new Uint8Array([1, 2, 3]),
    });
  });

  test("leaves turned photos and other colour layouts alone", () => {
    expect(readSimpleJpeg(jpegHeaders({ orientation: 6 }))).toBeUndefined();
    expect(readSimpleJpeg(jpegHeaders({ components: 1 }))).toBeUndefined();
    expect(readSimpleJpeg(jpegHeaders({ components: 4 }))).toBeUndefined();
  });

  test("leaves anything it cannot read alone", () => {
    const whole = jpegHeaders({ orientation: 1, profile: [[1, 2]] });
    for (let length = 0; length < whole.length - 7; length++) {
      expect(readSimpleJpeg(whole.subarray(0, length))).toBeUndefined();
    }
    expect(readSimpleJpeg(new Uint8Array([137, 80, 78, 71]))).toBeUndefined();
  });
});

describe("pngFromPpm", () => {
  test("keeps every pixel and the colour profile", async () => {
    const pixels = [255, 0, 7, 0, 255, 9, 30, 20, 10, 1, 2, 3];
    const png = readPng(
      (await pngFromPpm(ppm(2, 2, pixels), { colorProfile: new Uint8Array([5, 6]) }))!,
    );

    expect(png).toMatchObject({ width: 2, height: 2, pixels });
    expect([...inflateSync(png.profile!.subarray(5))]).toEqual([5, 6]);
  });

  test("refuses a picture that was cut short", async () => {
    expect(await pngFromPpm(ppm(2, 2, [1, 2, 3]), {})).toBeUndefined();
    expect(await pngFromPpm(new Uint8Array(), {})).toBeUndefined();
  });
});
