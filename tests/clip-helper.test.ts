import { afterAll, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { clipHelperPath, createImageOffer } from "../src/relay/clip-helper";

const folder = mkdtempSync(join(tmpdir(), "vidyut-clip-"));
afterAll(() => rmSync(folder, { recursive: true, force: true }));

const jpeg = { mime: "image/jpeg", data: new Uint8Array([1, 2, 3]) };

describe("clipboard helper", () => {
  test("hands over the image, then its PNG", async () => {
    const seen = join(folder, "seen");
    // Reads the first part, says so, then takes the rest.
    const helper = ["sh", "-c", `head -c 7 > ${seen}.now; echo ready; echo "$@" > ${seen}.args; cat > ${seen}.late`, "sh"];
    let convert = (_: Uint8Array) => {};
    const png = new Promise<Uint8Array>((resolve) => {
      convert = resolve;
    });

    expect(await createImageOffer(helper)(jpeg, png)).toBe(true);
    expect([...(await Bun.file(`${seen}.now`).bytes())]).toEqual([0, 0, 0, 3, 1, 2, 3]);

    convert(new Uint8Array([9, 8]));
    const late = await waitForBytes(`${seen}.late`, 6);
    expect(late).toEqual([0, 0, 0, 2, 9, 8]);
    expect((await Bun.file(`${seen}.args`).text()).trim()).toBe("image/jpeg image/png");
  });

  test("reports when the helper is missing, fails or hangs", async () => {
    const started = performance.now();
    const png = Promise.resolve(undefined);
    expect(await createImageOffer([join(folder, "missing")])(jpeg, png)).toBe(false);
    expect(await createImageOffer(["false"])(jpeg, png)).toBe(false);
    expect(await createImageOffer(["sh", "-c", "sleep 3; true"], 50)(jpeg, png)).toBe(false);
    expect(performance.now() - started).toBeLessThan(2_000);
  });

  test("prefers the helper installed beside the relay", async () => {
    expect(clipHelperPath(join(folder, "vidyut-relay"))).toBe("vidyut-clip");
    await Bun.write(join(folder, "vidyut-clip"), "");
    expect(clipHelperPath(join(folder, "vidyut-relay"))).toBe(join(folder, "vidyut-clip"));
  });
});

async function waitForBytes(path: string, count: number): Promise<number[]> {
  for (let attempt = 0; attempt < 100; attempt++) {
    const file = Bun.file(path);
    if ((await file.exists()) && file.size >= count) break;
    await Bun.sleep(10);
  }
  return [...(await Bun.file(path).bytes())];
}
