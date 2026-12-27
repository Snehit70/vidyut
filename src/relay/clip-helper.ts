import { spawn } from "bun";
import { existsSync } from "node:fs";
import { dirname, join } from "node:path";

/**
 * Puts `image` on the clipboard straight away, offered as itself and as PNG.
 * An app that pastes the PNG before `png` resolves waits for it; if it resolves
 * to nothing, that paste comes up empty. Resolves false when the clipboard was
 * not taken, so the caller can write it another way.
 */
export type OfferImage = (
  image: { mime: string; data: Uint8Array },
  png: Promise<Uint8Array | undefined>,
) => Promise<boolean>;

const helperName = "vidyut-clip";
const defaultReadyTimeoutMs = 1_000;

/** The helper installed beside the relay, else the one on the PATH. */
export function clipHelperPath(relayPath: string = process.execPath): string {
  const beside = join(dirname(relayPath), helperName);
  return existsSync(beside) ? beside : helperName;
}

export function createImageOffer(
  command: string[] = [clipHelperPath()],
  readyTimeoutMs = defaultReadyTimeoutMs,
): OfferImage {
  return async (image, png) => {
    let child;
    try {
      child = spawn([...command, image.mime, "image/png"], {
        stdin: "pipe",
        stdout: "pipe",
        stderr: "ignore",
      });
    } catch {
      return false; // Not installed.
    }
    // It serves the clipboard until something else is copied, which must not
    // keep a stopping relay alive.
    child.unref();
    const input = child.stdin;

    const reader = child.stdout.getReader();
    const handOver = async () => {
      await writePart(input, image.data);
      return !(await reader.read()).done;
    };
    let timer: ReturnType<typeof setTimeout> | undefined;
    // Killing it is no substitute for the race: a pipe can outlive the process.
    const ready = await Promise.race([
      // A rejection means it died; the compositor may not let it set the clipboard.
      handOver().catch(() => false),
      new Promise<boolean>((resolve) => {
        timer = setTimeout(resolve, readyTimeoutMs, false);
      }),
    ]);
    clearTimeout(timer);
    void reader.cancel().catch(() => {});
    if (!ready) {
      child.kill("SIGKILL");
      return false;
    }

    void (async () => {
      try {
        const data = await png;
        if (data) await writePart(input, data);
        await input.end();
      } catch {
        // Something else was copied first, and the helper is gone.
      }
    })();
    return true;
  };
}

async function writePart(
  input: { write(data: Uint8Array): number | Promise<number>; flush(): number | Promise<number> },
  data: Uint8Array,
): Promise<void> {
  const length = new Uint8Array(4);
  new DataView(length.buffer).setUint32(0, data.byteLength);
  await input.write(length);
  await input.write(data);
  await input.flush();
}
