import { createHash } from "node:crypto";
import type { ClipboardAdapter } from "./clipboard";
import { pairingSecretValue, type PairingSecretRef } from "./config";
import { noopLogger, type Logger } from "./logger";
import type { PayloadPool } from "./payload-pool";
import { decryptPayload, encryptAlternative, encryptPayload } from "../shared/crypto";
import { encodedPayloadBytes, type PayloadFrame } from "../shared/wire";
import { isOpenableLink } from "./open-link";

export interface WatchableClipboardAdapter extends ClipboardAdapter {
  watch(
    onChange: () => Promise<void> | void,
    onReady?: () => void,
    onFailure?: (error: Error) => void,
  ): () => void;
}

export interface ClipboardHealth {
  enabled: boolean;
  status: "starting" | "healthy" | "degraded" | "disabled";
  watcher?: string;
  error?: string;
  /** The user paused clipboard sync on this laptop (ClipboardPause). */
  paused?: boolean;
  /** Relay-clock epoch ms when the pause lifts; absent while paused until resumed. */
  pausedUntil?: number;
}

interface ClipboardSyncOptions {
  clipboard: WatchableClipboardAdapter;
  pool: PayloadPool;
  pairingSecret: string | PairingSecretRef;
  origin: string;
  now(): number;
  logger?: Logger;
  onHealthChange?: (health: ClipboardHealth) => void;
  /**
   * Opens a link payload in the desktop's browser, after the URL has been
   * written to the clipboard. Injected so tests can observe the launch without
   * spawning a process, and so the pool path carries no hard process
   * dependency. Omitted, a link still reaches the clipboard and nothing opens.
   */
  openLink?: (url: string) => Promise<void>;
  /** While true, copies here are not published and payloads are not written. */
  isPaused?: () => boolean;
  /** Wait before the first restart of a watcher that died; doubles up to a minute. */
  watchRestartMs?: number;
}

// Long enough for wl-paste --watch to report the write it just saw, short
// enough that a deliberate re-copy of the same text a little later publishes.
const echoWindowMs = 5_000;

const defaultWatchRestartMs = 1_000;
const maxWatchRestartMs = 60_000;

/** What one incoming write put, or is about to put, on the clipboard. */
interface IncomingWrite {
  digests: Set<string>;
  /** When the write landed; undefined while it is still on its way. */
  landedAt?: number;
}

export function startClipboardSync(options: ClipboardSyncOptions): () => void {
  const logger = options.logger ?? noopLogger;
  // What recent incoming writes put on the clipboard, oldest first. A change
  // whose content matches one is that write echoing back, not the user copying.
  // Matching on content (not a "skip the next change" flag) means a write that
  // never fires the watcher cannot swallow the user's next real copy.
  let incoming: IncomingWrite[] = [];

  function isEcho(data: Uint8Array): boolean {
    incoming = incoming.filter(
      (write) => write.landedAt === undefined || options.now() - write.landedAt <= echoWindowMs,
    );
    if (incoming.length === 0) return false;
    const digest = contentDigest(data);
    const index = incoming.map((write) => write.digests.has(digest)).lastIndexOf(true);
    if (index === -1) {
      // The user's own copy. It replaced everything that had landed, so
      // copying one of those again is deliberate.
      incoming = incoming.filter((write) => write.landedAt === undefined);
      return false;
    }
    // Two payloads in quick succession fire the watcher twice, and both reads
    // can already see the second, so the newest write stays recognisable for
    // the whole window. An older one has had its echo.
    incoming = incoming.slice(Math.min(index + 1, incoming.length - 1));
    return true;
  }

  let stopped = false;
  let stopWatcher = () => {};
  let restartTimer: ReturnType<typeof setTimeout> | undefined;
  let restartDelayMs = options.watchRestartMs ?? defaultWatchRestartMs;
  let watchingSince = 0;

  const startWatching = () => {
    watchingSince = options.now();
    try {
      stopWatcher = options.clipboard.watch(onClipboardChange, onWatchReady, onWatchFailure);
    } catch (error) {
      // wl-paste is not installed, for one. The relay still moves files.
      onWatchFailure(error instanceof Error ? error : new Error(String(error)));
    }
  };

  async function onClipboardChange() {
    if (options.isPaused?.()) {
      logger.info("clipboard_skipped_paused", { direction: "publish" });
      return;
    }
    try {
      const payload = await options.clipboard.read();
      if (!payload) return;
      if (isEcho(payload.data)) return;

      const secret = pairingSecretValue(options.pairingSecret);
      const frame = await encryptPayload(
        {
          type: payload.type,
          mime: payload.mime,
          origin: options.origin,
          ts: options.now(),
        },
        payload.data,
        secret,
      );
      if (payload.alternative) {
        frame.alt = await encryptAlternative(
          frame,
          payload.alternative.mime,
          payload.alternative.data,
          secret,
        );
      }
      logger.info("clipboard_published", {
        type: frame.type,
        mime: frame.mime,
        ...(frame.alt && { alt: frame.alt.mime }),
        bytes: encodedPayloadBytes(frame),
        nonce: frame.nonce,
        frameTs: frame.ts,
      });
      const accepted = await options.pool.publish(frame, options.origin);
      if (!accepted) {
        logger.warn("payload_stale_dropped", {
          origin: "local",
          type: frame.type,
          mime: frame.mime,
          bytes: encodedPayloadBytes(frame),
          nonce: frame.nonce,
          frameTs: frame.ts,
          currentTs: options.pool.current?.ts,
        });
      }
    } catch (error) {
      logger.error("clipboard_read_failed", { error: describeError(error) });
    }
  }

  function onWatchReady() {
    const health: ClipboardHealth = { enabled: true, status: "healthy", watcher: "wl-paste --watch" };
    options.onHealthChange?.(health);
    logger.info("clipboard_watch_ready", { watcher: health.watcher });
  }

  function onWatchFailure(error: Error) {
    const message = describeError(error);
    const health: ClipboardHealth = {
      enabled: true,
      status: "degraded",
      watcher: "wl-paste --watch",
      error: message,
    };
    options.onHealthChange?.(health);
    logger.error("clipboard_watch_failed", {
      watcher: health.watcher,
      error: message,
      guidance: clipboardWatchGuidance(message),
    });
    if (stopped) return;
    // Without a watcher, copies on the laptop go nowhere until the relay is
    // restarted by hand. One that keeps dying is retried ever more slowly.
    if (options.now() - watchingSince > maxWatchRestartMs) {
      restartDelayMs = options.watchRestartMs ?? defaultWatchRestartMs;
    }
    restartTimer = setTimeout(startWatching, restartDelayMs);
    restartDelayMs = Math.min(restartDelayMs * 2, maxWatchRestartMs);
  }

  startWatching();

  const unsubscribe = options.pool.subscribe((frame, source) => {
    if (source === options.origin || frame.origin === options.origin) return;
    if (options.isPaused?.()) {
      logger.info("clipboard_skipped_paused", {
        direction: "write",
        nonce: frame.nonce,
        frameTs: frame.ts,
      });
      return;
    }
    // Do not await the Wayland write on the pool publish path. A stuck
    // wl-copy/magick would otherwise hold the phone's ack and freeze the
    // relay socket until the service is restarted.
    void writeIncoming(frame);
  });

  async function writeIncoming(frame: PayloadFrame) {
    // The pool fans out through Promise.allSettled, which swallows listener
    // rejections — every failure must be caught and logged here.
    let data: Uint8Array;
    try {
      data = await decryptPayload(frame, pairingSecretValue(options.pairingSecret));
    } catch (error) {
      logger.error("clipboard_write_failed", {
        nonce: frame.nonce,
        frameTs: frame.ts,
        stage: "decrypt",
        error: describeError(error),
      });
      return;
    }

    // A large image takes longer to open and convert than the text copied after
    // it, so without this the older payload lands last and stays.
    let superseded = false;
    const isCurrent = () => {
      superseded = options.pool.current !== frame;
      return !superseded;
    };
    const logSuperseded = () =>
      logger.info("clipboard_write_superseded", { nonce: frame.nonce, frameTs: frame.ts });
    if (!isCurrent()) {
      logSuperseded();
      return;
    }

    // Recorded before the write resolves: wl-copy detaches, and the watcher can
    // report the change before this promise settles.
    const echo: IncomingWrite = { digests: new Set([contentDigest(data)]) };
    incoming.push(echo);
    const forget = () => {
      incoming = incoming.filter((write) => write !== echo);
    };
    try {
      const written = await options.clipboard.write(
        { type: frame.type, mime: frame.mime, data },
        isCurrent,
      );
      if (superseded) {
        forget();
        logSuperseded();
        return;
      }
      // An image re-encoded to PNG reads back as the PNG bytes, not ours.
      if (written && written.data !== data) echo.digests.add(contentDigest(written.data));
      echo.landedAt = options.now();
      if (written?.png) {
        void written.png.then((png) => {
          if (!png) return;
          echo.digests.add(contentDigest(png));
          logger.info("clipboard_image_converted", {
            nonce: frame.nonce,
            frameTs: frame.ts,
            e2eMs: options.now() - frame.ts,
          });
        });
      }
    } catch (error) {
      forget();
      logger.error("clipboard_write_failed", {
        nonce: frame.nonce,
        frameTs: frame.ts,
        stage: "write",
        error: describeError(error),
      });
      return;
    }
    logger.info("clipboard_write", {
      type: frame.type,
      mime: frame.mime,
      bytes: encodedPayloadBytes(frame),
      nonce: frame.nonce,
      frameTs: frame.ts,
      e2eMs: options.now() - frame.ts,
    });

    if (frame.type === "link") {
      // Fire and forget, for the same reason the write above is not awaited by
      // the pool: a browser that takes seconds to surface must not hold the
      // phone's ack. The clipboard already has the URL, so a failed launch
      // costs a tab, not the payload.
      void openLinkFrom(frame, data);
    }
  }

  async function openLinkFrom(frame: PayloadFrame, data: Uint8Array) {
    const openLink = options.openLink;
    if (!openLink) return;
    const url = new TextDecoder().decode(data).trim();
    // The phone chose the type, but the relay is the side actually handing this
    // string to a process, so it does not take the claim on trust.
    if (!isOpenableLink(url)) {
      logger.error("link_open_skipped", {
        nonce: frame.nonce,
        frameTs: frame.ts,
        reason: "not an http or https URL",
      });
      return;
    }
    try {
      await openLink(url);
      logger.info("link_opened", { nonce: frame.nonce, frameTs: frame.ts, url });
    } catch (error) {
      logger.error("link_open_failed", {
        nonce: frame.nonce,
        frameTs: frame.ts,
        error: describeError(error),
      });
    }
  }

  return () => {
    stopped = true;
    clearTimeout(restartTimer);
    stopWatcher();
    unsubscribe();
  };
}

function contentDigest(data: Uint8Array): string {
  return createHash("sha256").update(data).digest("hex");
}

function describeError(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function clipboardWatchGuidance(error: string): string {
  if (error.includes("wlroots data-control protocol")) {
    return "Install wl-clipboard 2.3 or newer for ext-data-control-v1 compositor support.";
  }
  return "Check WAYLAND_DISPLAY and wl-paste availability; see docs/TROUBLESHOOTING.md.";
}
