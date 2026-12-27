import { spawn } from "bun";
import type { PayloadType } from "../shared/wire";
import type { OfferImage } from "./clip-helper";
import { djpegArgs, pngFromPpm, readSimpleJpeg } from "./jpeg-to-png";

export interface ClipboardPayload {
  type: PayloadType;
  mime: string;
  data: Uint8Array;
  /** The same text with its formatting, when the copying app offered it. */
  alternative?: { mime: "text/html"; data: Uint8Array };
}

/**
 * Formatting is a nicety on top of the plain text, so a page's worth is
 * plenty. Anything larger goes as plain text alone.
 */
export const maxAlternativeBytes = 512 * 1024;

export interface ProcessResult {
  exitCode: number;
  stdout: Uint8Array;
  stderr: string;
}

export interface RunOptions {
  /**
   * The command forks a daemon that inherits its pipes (wl-copy serving the
   * selection): resolve on the direct child's exit instead of waiting for
   * stdout/stderr EOF, which the daemon holds open until the next clipboard
   * change.
   */
  detachOutput?: boolean;
  /**
   * Kill the child and reject if it has not finished. Wayland clipboard
   * tools can block forever on a stuck selection owner; without a bound the
   * relay stops syncing until it is restarted.
   */
  timeoutMs?: number;
}

/** What a write put on the clipboard. */
export interface WrittenClipboard extends ClipboardPayload {
  /** The PNG that joins the image once converted; undefined if that failed. */
  png?: Promise<Uint8Array | undefined>;
}

/**
 * Offered next to an incoming image, so the change the write provokes is
 * recognised without reading it back. `INCOMING_MARKER` in src-clip/src/main.rs
 * is the same string.
 */
const incomingMarkerMime = "application/x-vidyut-incoming";

/** Default bound for wl-paste / wl-copy. A stuck owner must not hang the relay. */
export const defaultClipboardProcessTimeoutMs = 5_000;

/** A 12 MP photo takes seconds to convert on a busy laptop, and holds nothing up. */
const imageConversionTimeoutMs = 30_000;

export interface ProcessRunner {
  run(command: string, args: string[], input?: Uint8Array, options?: RunOptions): Promise<ProcessResult>;
  watch(
    command: string,
    args: string[],
    onChange: () => void | Promise<void>,
    onExit?: (result: ProcessResult) => void,
  ): () => void;
}

export interface ClipboardAdapter {
  read(): Promise<ClipboardPayload | undefined>;
  /**
   * Resolves with what actually reached the clipboard when that differs from
   * the input (an image re-encoded to PNG), so echo suppression can recognise
   * the change the write itself provokes.
   *
   * `isCurrent` is asked last, right before the clipboard is taken: a payload
   * that was replaced while it was converted or queued must not land on top of
   * the newer one.
   */
  write(payload: ClipboardPayload, isCurrent?: () => boolean): Promise<WrittenClipboard | void>;
  watch(
    onChange: () => void | Promise<void>,
    onReady?: () => void,
    onFailure?: (error: Error) => void,
  ): () => void;
}

const supportedMimeTypes: Array<{ mime: string; type: PayloadType }> = [
  { mime: "image/png", type: "image" },
  { mime: "image/jpeg", type: "image" },
  { mime: "image/webp", type: "image" },
  { mime: "text/plain", type: "text" },
  { mime: "text/plain;charset=utf-8", type: "text" },
];

/**
 * With `offerImage`, a JPEG is on the clipboard as soon as it arrives and its
 * PNG follows. Without it, or when it fails, the PNG is made first.
 */
export function createWaylandClipboardAdapter(
  runner: ProcessRunner = new BunProcessRunner(),
  offerImage?: OfferImage,
): ClipboardAdapter {
  // One Wayland clipboard tool at a time. Concurrent wl-paste + wl-copy can
  // deadlock on the data-control device, which freezes both sync directions.
  let tail: Promise<unknown> = Promise.resolve();
  const exclusive = <T>(operation: () => Promise<T>): Promise<T> => {
    const next = tail.then(operation, operation);
    tail = next.then(() => undefined, () => undefined);
    return next;
  };

  return {
    async read() {
      return exclusive(() => readClipboard(runner));
    },
    async write(payload, isCurrent = () => true) {
      // The conversion talks to no compositor, so it stays out of the queue:
      // a copy made on the laptop meanwhile is still read at once.
      const converting = normalizeImageToPng(runner, payload);
      const writeWhenCurrent = (image: { mime: string; data: Uint8Array }) =>
        exclusive(async () =>
          isCurrent() ? writeClipboard(runner, { type: payload.type, ...image }) : undefined,
        );

      if (offerImage && isJpeg(payload)) {
        const jpeg = { mime: "image/jpeg", data: payload.data };
        const png = converting.then((image) => (image.mime === "image/png" ? image.data : undefined));
        const taken = await exclusive(async () => (isCurrent() ? offerImage(jpeg, png) : undefined));
        if (taken === undefined) return undefined;
        if (taken) {
          void png.then((data) => {
            // An offer whose PNG never comes would paste nothing in most apps.
            if (!data) return writeWhenCurrent(jpeg);
          }).catch(() => {});
          return { type: payload.type, ...jpeg, png };
        }
      }

      return writeWhenCurrent(await converting);
    },
    watch(onChange, onReady, onFailure) {
      // wl-paste --watch fires once immediately for the selection that already
      // exists when the relay starts. That startup fire is not a user action:
      // publishing it re-stamps stale clipboard content with a fresh now()
      // timestamp, which then supersedes any frame a device held while the
      // relay was down and makes the pool drop it as stale (offline-hold,
      // E2E §10). Swallow the first fire; every later one is a real change.
      let primed = false;
      return runner.watch(
        "wl-paste",
        ["--watch", "sh", "-c", "printf changed"],
        () => {
          if (!primed) {
            primed = true;
            onReady?.();
            return;
          }
          return onChange();
        },
        (result) => {
          const detail = result.stderr.trim() || `exit ${result.exitCode}`;
          onFailure?.(new Error(`wl-paste --watch failed: ${detail}`));
        },
      );
    },
  };
}

async function readClipboard(runner: ProcessRunner): Promise<ClipboardPayload | undefined> {
  const typeList = await runner.run("wl-paste", ["--list-types"]);
  // wl-paste reports an empty selection as a non-zero exit. An empty
  // clipboard is normal while the relay is running and must not take the
  // relay down with an unhandled read rejection.
  if (typeList.exitCode !== 0) {
    if (isEmptyClipboardError(typeList.stderr)) return undefined;
    ensureProcessOk(typeList, "wl-paste --list-types");
  }
  const availableTypes = new Set(new TextDecoder().decode(typeList.stdout).split(/\r?\n/).filter(Boolean));
  if (availableTypes.has(incomingMarkerMime)) return undefined;
  const selected = supportedMimeTypes.find((candidate) => availableTypes.has(candidate.mime));
  if (!selected) return undefined;

  // -n: emit the exact clipboard bytes. Without it wl-paste appends a
  // trailing newline to text, which then rides to the phone (a copied
  // "token" arrives as "token\n"). For non-text types -n is a no-op —
  // wl-paste auto-enables it for binary content.
  const read = await runner.run("wl-paste", ["--type", selected.mime, "-n"]);
  ensureProcessOk(read, `wl-paste --type ${selected.mime}`);
  const payload: ClipboardPayload = {
    type: selected.type,
    mime: selected.mime,
    data: read.stdout,
  };
  if (selected.type === "text" && availableTypes.has("text/html")) {
    const html = await readHtml(runner);
    if (html) payload.alternative = { mime: "text/html", data: html };
  }
  return payload;
}

/** Best effort: a failed or oversized read leaves the copy as plain text. */
async function readHtml(runner: ProcessRunner): Promise<Uint8Array | undefined> {
  try {
    const read = await runner.run("wl-paste", ["--type", "text/html", "-n"]);
    if (read.exitCode !== 0) return undefined;
    if (read.stdout.byteLength === 0 || read.stdout.byteLength > maxAlternativeBytes) return undefined;
    return read.stdout;
  } catch {
    return undefined;
  }
}

async function writeClipboard(
  runner: ProcessRunner,
  payload: ClipboardPayload,
): Promise<ClipboardPayload> {
  const { type, mime, data } = payload;
  // Without detachOutput this blocks until the NEXT clipboard change —
  // and everything downstream of the write (the ack to the sender, the
  // e2eMs measurement) stalls with it.
  const result = await runner.run("wl-copy", ["--type", mime], data, {
    detachOutput: true,
  });
  ensureProcessOk(result, `wl-copy --type ${mime}`);
  return { type, mime, data };
}

/**
 * Most Linux apps only paste `image/png`; phone screenshots arrive as
 * `image/jpeg` (MIUI) or a non-concrete `image/*` (share sheet), which apps
 * silently refuse. Offer PNG instead: an ordinary JPEG through `djpeg`, which
 * takes about half as long, and anything else through ImageMagick, which
 * sniffs the real format from the bytes. Any failure (magick not installed,
 * corrupt data) falls back to writing the original bytes untouched.
 *
 * `-quality 11` is zlib level 1 with the Sub filter. The PNG only ever lives in
 * this laptop's clipboard, so a few MB more is nothing, and the default level
 * took a 12 MP photo past the process timeout, which put the unpasteable JPEG
 * on the clipboard.
 */
async function normalizeImageToPng(
  runner: ProcessRunner,
  payload: ClipboardPayload,
): Promise<{ mime: string; data: Uint8Array }> {
  if (payload.type !== "image" || payload.mime === "image/png") {
    return { mime: payload.mime, data: payload.data };
  }
  const quick = await quickPngFromJpeg(runner, payload.data);
  if (quick) return { mime: "image/png", data: quick };
  try {
    const converted = await runner.run("magick", ["-", "-quality", "11", "png:-"], payload.data, {
      timeoutMs: imageConversionTimeoutMs,
    });
    if (converted.exitCode === 0 && converted.stdout.length > 0) {
      return { mime: "image/png", data: converted.stdout };
    }
  } catch {
    // magick missing or unspawnable — degrade to the raw write below.
  }
  return { mime: payload.mime, data: payload.data };
}

/** By content: a shared image can arrive as `image/*`. */
function isJpeg({ type, data }: ClipboardPayload): boolean {
  return type === "image" && data[0] === 0xff && data[1] === 0xd8 && data[2] === 0xff;
}

/** Undefined when the image is not a plain JPEG or `djpeg` is missing or unhappy with it. */
async function quickPngFromJpeg(
  runner: ProcessRunner,
  data: Uint8Array,
): Promise<Uint8Array | undefined> {
  const info = readSimpleJpeg(data);
  if (!info) return undefined;
  try {
    const decoded = await runner.run("djpeg", djpegArgs, data, { timeoutMs: imageConversionTimeoutMs });
    return decoded.exitCode === 0 ? await pngFromPpm(decoded.stdout, info) : undefined;
  } catch {
    return undefined;
  }
}

export class BunProcessRunner implements ProcessRunner {
  async run(
    command: string,
    args: string[],
    input?: Uint8Array,
    options?: RunOptions,
  ): Promise<ProcessResult> {
    const timeoutMs = options?.timeoutMs ?? defaultClipboardProcessTimeoutMs;
    const child = spawn([command, ...args], {
      stdin: input ? "pipe" : "ignore",
      stdout: options?.detachOutput ? "ignore" : "pipe",
      stderr: "pipe",
    });

    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      try {
        child.kill("SIGKILL");
      } catch {
        // already gone
      }
    }, timeoutMs);

    try {
      if (input && child.stdin && typeof child.stdin !== "number") {
        const written = child.stdin.write(input);
        if (typeof written !== "number") await written;
        const ended = child.stdin.end();
        if (ended && typeof ended === "object" && "then" in ended) {
          await ended;
        }
      }

      let result: ProcessResult;
      if (options?.detachOutput) {
        const exitCode = await child.exited;
        if (exitCode === 0) {
          // Success means the daemon may hold stderr open — drop it unread.
          if (child.stderr && typeof child.stderr !== "number") {
            void child.stderr.cancel();
          }
          result = { exitCode, stdout: new Uint8Array(), stderr: "" };
        } else {
          // A failing wl-copy exits before forking, so its pipes are closed and
          // stderr is safe to drain for the error message.
          const stderr =
            child.stderr && typeof child.stderr !== "number"
              ? await new Response(child.stderr).text()
              : "";
          result = { exitCode, stdout: new Uint8Array(), stderr };
        }
      } else {
        const stdoutStream = child.stdout && typeof child.stdout !== "number" ? child.stdout : undefined;
        const stderrStream = child.stderr && typeof child.stderr !== "number" ? child.stderr : undefined;
        const [stdout, stderr, exitCode] = await Promise.all([
          stdoutStream ? new Response(stdoutStream).arrayBuffer() : Promise.resolve(new ArrayBuffer(0)),
          stderrStream ? new Response(stderrStream).text() : Promise.resolve(""),
          child.exited,
        ]);
        result = {
          exitCode,
          stdout: new Uint8Array(stdout),
          stderr,
        };
      }

      if (timedOut) throw new Error(`${command} timed out after ${timeoutMs}ms`);
      return result;
    } catch (error) {
      if (timedOut) throw new Error(`${command} timed out after ${timeoutMs}ms`);
      throw error;
    } finally {
      clearTimeout(timer);
    }
  }

  watch(
    command: string,
    args: string[],
    onChange: () => void | Promise<void>,
    onExit?: (result: ProcessResult) => void,
  ): () => void {
    const child = spawn([command, ...args], {
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    });
    const reader = child.stdout.getReader();
    const stderr = new Response(child.stderr).text();
    let stopped = false;

    void (async () => {
      while (!stopped) {
        const chunk = await reader.read();
        if (chunk.done) return;
        try {
          await onChange();
        } catch {
          // A failed clipboard read must not kill the watch loop. Otherwise
          // laptop→phone sync stays dead until the relay restarts.
        }
      }
    })();
    void (async () => {
      const [exitCode, errorOutput] = await Promise.all([child.exited, stderr]);
      if (stopped) return;
      onExit?.({
        exitCode,
        stdout: new Uint8Array(),
        stderr: errorOutput,
      });
    })();

    return () => {
      stopped = true;
      child.kill();
    };
  }
}

function ensureProcessOk(result: ProcessResult, description: string): void {
  if (result.exitCode !== 0) {
    throw new Error(`${description} failed: ${result.stderr || `exit ${result.exitCode}`}`);
  }
}

function isEmptyClipboardError(stderr: string): boolean {
  return /nothing is copied|clipboard is empty/i.test(stderr);
}
