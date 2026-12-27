import {
  createPairingSecret,
  pairingSecretValue,
  type PairingSecretRef,
} from "./config";
import { desktopShellHtml } from "./desktop-shell-page";
import { manropeFontBytes } from "./shell-assets";
import {
  createPairingQrSvg,
  pairingManualLine,
  type PairingCodeOptions,
} from "./pairing";
import {
  createSetupStatusReader,
  type LaptopSetupStatus,
  type SetupStatusReader,
} from "./setup-status";
import type { ClipboardHealth } from "./clipboard-sync";
import type { ScreenMirrorControl, ScreenMirrorStatus } from "./screen-mirror";
import { maxPauseMinutes, type ClipboardPause } from "./clipboard-pause";
import { encodedPayloadBytes, type PayloadFrame } from "../shared/wire";

export type DesktopSyncState =
  | "ready"
  | "sync_paused"
  | "sync_needs_attention"
  | "relay_down";

export interface ControlPoolMeta {
  type: PayloadFrame["type"];
  mime: string;
  bytes: number;
  origin: string;
  ageSeconds: number;
}

export interface ControlState {
  relayName: string;
  host: string;
  port: number;
  pairingSecret: string;
  manual: string;
  syncState: DesktopSyncState;
  clipboard: ClipboardHealth | undefined;
  authenticatedDeviceCount: number;
  pool: ControlPoolMeta | null;
  /** Null when this relay cannot show the phone screen. */
  screen: ScreenMirrorStatus | null;
  /** Everything the tray shows. Sent back as `?seen=` to wait for it to move. */
  stateKey: string;
}

/**
 * How long a `?seen=` read is held open. The tray learns of a change, or of
 * the Relay dying, at once; this only bounds how long a Relay that is stuck
 * but still connected can pass for healthy.
 */
export const stateHoldMs = 15_000;

/** One folder the phone may browse (ADR 0026), as the desktop shell shows it. */
export interface SharedFolderInfo {
  path: string;
  /** False when the folder was moved or unmounted since it was shared. */
  exists: boolean;
}

/** Backs the shell's "Shared with the phone" list. Rejections carry a user-facing message. */
export interface SharedFolderControl {
  list(): Promise<SharedFolderInfo[]>;
  add(path: string): Promise<SharedFolderInfo[]>;
  remove(path: string): Promise<SharedFolderInfo[]>;
}

export interface ControlPlaneContext {
  pairingSecret: PairingSecretRef;
  pairingHost: string;
  port: number;
  relayName: string;
  clipboardHealth?: () => ClipboardHealth;
  authenticatedDeviceCount(): number;
  currentPayload(): PayloadFrame | undefined;
  /** Resolves when the state may have moved, after `ms`, or when the caller hangs up. */
  waitForStateChange?: (ms: number, signal: AbortSignal) => Promise<void>;
  persistPairingSecret?: (secret: string) => Promise<void>;
  kickDevices?: () => void;
  transferSnapshot?: () => unknown;
  enqueueLaptopFiles?: (paths: string[]) => Promise<unknown>;
  sharedFolders?: SharedFolderControl;
  setupStatus?: SetupStatusReader;
  clipboardPause?: ClipboardPause;
  screen?: ScreenMirrorControl;
}

export function isControlPath(pathname: string): boolean {
  return (
    pathname === "/" ||
    pathname === "/ui" ||
    pathname === "/ui/" ||
    pathname.startsWith("/ui/") ||
    pathname.startsWith("/control/v1/")
  );
}

export async function handleControlRequest(
  request: Request,
  context: ControlPlaneContext,
): Promise<Response> {
  const url = new URL(request.url);
  const path = url.pathname;
  if (
    request.method === "GET" &&
    (path === "/" || path === "/ui" || path === "/ui/")
  ) {
    return htmlShellResponse(controlState(context));
  }
  if (request.method === "GET" && path === "/control/v1/state") {
    const seen = url.searchParams.get("seen");
    if (seen !== null) await holdWhileUnchanged(seen, request.signal, context);
    return Response.json(controlState(context));
  }
  if (request.method === "GET" && path === "/ui/manrope.ttf") {
    return manropeFontResponse();
  }
  if (request.method === "GET" && path === "/control/v1/qr.svg") {
    return new Response(createPairingQrSvg(pairingOptions(context)), {
      headers: {
        "content-type": "image/svg+xml; charset=utf-8",
        "cache-control": "no-store",
      },
    });
  }
  if (request.method === "POST" && path === "/control/v1/rotate-secret") {
    return rotatePairingSecret(context);
  }
  if (request.method === "POST" && path === "/control/v1/clipboard/pause") {
    return pauseClipboard(request, context);
  }
  if (request.method === "POST" && path === "/control/v1/clipboard/resume") {
    return resumeClipboard(request, context);
  }
  if (request.method === "GET" && path === "/control/v1/transfers") {
    return transferHistoryResponse(request, context);
  }
  if (request.method === "POST" && path === "/control/v1/transfers/enqueue") {
    return enqueueTransfers(request, context);
  }
  if (path === "/control/v1/shared-folders") {
    if (request.method === "GET") return listSharedFolders(context);
    if (request.method === "POST") return changeSharedFolders(request, context);
  }
  if (request.method === "POST" && path === "/control/v1/screen/stop") {
    if (!context.screen) {
      return Response.json({ code: "screen_unavailable" }, { status: 404 });
    }
    context.screen.stopByLaptop();
    return Response.json({ ok: true });
  }
  if (request.method === "GET" && path === "/control/v1/setup") {
    // Probing shells out to several processes, so the default read is cached.
    // An explicit refresh=1 is how the user says "I just changed something".
    const force = url.searchParams.get("refresh") === "1";
    const status = await (context.setupStatus ?? fallbackSetupStatus(context.port))(
      force,
    );
    return Response.json(status);
  }
  return new Response("Not found", { status: 404 });
}

/**
 * Only used when a caller drives the control plane without supplying a reader.
 * createRelay always supplies one. Keyed by port because the firewall probe
 * needs the port the Relay is actually listening on.
 */
const fallbackReaders = new Map<number, SetupStatusReader>();

function fallbackSetupStatus(port: number): SetupStatusReader {
  let reader = fallbackReaders.get(port);
  if (!reader) {
    reader = createSetupStatusReader({ deps: { port } });
    fallbackReaders.set(port, reader);
  }
  return reader;
}

/** The history can be hundreds of KB and rarely changes, so a caller that has it gets a 304. */
function transferHistoryResponse(request: Request, context: ControlPlaneContext): Response {
  const body = JSON.stringify(context.transferSnapshot?.() ?? { v: 1, batches: [] });
  const etag = `"${Bun.hash(body).toString(36)}"`;
  if (request.headers.get("if-none-match") === etag) {
    return new Response(null, { status: 304, headers: { etag } });
  }
  return new Response(body, {
    headers: { "content-type": "application/json;charset=utf-8", etag },
  });
}

async function holdWhileUnchanged(
  seen: string,
  signal: AbortSignal,
  context: ControlPlaneContext,
): Promise<void> {
  const deadline = Date.now() + stateHoldMs;
  while (context.waitForStateChange && !signal.aborted && stateKey(context) === seen) {
    const left = deadline - Date.now();
    if (left <= 0) return;
    await context.waitForStateChange(left, signal);
  }
}

function stateKey(context: ControlPlaneContext): string {
  return `${syncStateOf(context.clipboardHealth?.())}:${context.authenticatedDeviceCount()}`;
}

function syncStateOf(clipboard: ClipboardHealth | undefined): DesktopSyncState {
  // A broken watcher outranks a pause: resuming would not fix it.
  if (clipboard?.status === "degraded") return "sync_needs_attention";
  return clipboard?.paused ? "sync_paused" : "ready";
}

export function controlState(context: ControlPlaneContext): ControlState {
  const pairing = pairingOptions(context);
  const clipboard = context.clipboardHealth?.();
  const payload = context.currentPayload();
  const now = Date.now();
  return {
    relayName: context.relayName,
    host: context.pairingHost,
    port: context.port,
    pairingSecret: pairingSecretValue(context.pairingSecret),
    manual: pairingManualLine(pairing),
    syncState: syncStateOf(clipboard),
    clipboard,
    authenticatedDeviceCount: context.authenticatedDeviceCount(),
    pool: payload
      ? {
          type: payload.type,
          mime: payload.mime,
          bytes: encodedPayloadBytes(payload),
          origin: payload.origin,
          ageSeconds: Math.floor((now - payload.ts) / 1000),
        }
      : null,
    screen: context.screen?.status() ?? null,
    stateKey: stateKey(context),
  };
}

function pairingOptions(context: ControlPlaneContext): PairingCodeOptions {
  return {
    host: context.pairingHost,
    port: context.port,
    pairingSecret: pairingSecretValue(context.pairingSecret),
    relayName: context.relayName,
  };
}

async function rotatePairingSecret(
  context: ControlPlaneContext,
): Promise<Response> {
  const next = createPairingSecret();
  const previous = context.pairingSecret.value;
  context.pairingSecret.value = next;
  try {
    await context.persistPairingSecret?.(next);
  } catch (error) {
    context.pairingSecret.value = previous;
    return Response.json(
      {
        code: "rotate_failed",
        message: error instanceof Error ? error.message : String(error),
      },
      { status: 500 },
    );
  }
  context.kickDevices?.();
  return Response.json(controlState(context));
}

async function listSharedFolders(context: ControlPlaneContext): Promise<Response> {
  if (!context.sharedFolders) {
    return Response.json({ code: "shared_folders_unavailable" }, { status: 503 });
  }
  return Response.json({ folders: await context.sharedFolders.list() });
}

async function changeSharedFolders(
  request: Request,
  context: ControlPlaneContext,
): Promise<Response> {
  if (!context.sharedFolders) {
    return Response.json({ code: "shared_folders_unavailable" }, { status: 503 });
  }
  if (!isJsonRequest(request)) {
    return Response.json({ code: "unsupported_media_type" }, { status: 415 });
  }
  let body: { add?: unknown; remove?: unknown } | null;
  try {
    body = (await request.json()) as typeof body;
  } catch {
    return Response.json({ code: "invalid_json" }, { status: 400 });
  }
  const add = body?.add;
  const remove = body?.remove;
  if (
    (typeof add === "string") === (typeof remove === "string") ||
    (add ?? remove) === ""
  ) {
    return Response.json({ code: "invalid_request" }, { status: 400 });
  }
  try {
    const folders =
      typeof add === "string"
        ? await context.sharedFolders.add(add)
        : await context.sharedFolders.remove(remove as string);
    return Response.json({ folders });
  } catch (error) {
    return Response.json(
      {
        code: "shared_folder_rejected",
        message: error instanceof Error ? error.message : String(error),
      },
      { status: 400 },
    );
  }
}

async function enqueueTransfers(
  request: Request,
  context: ControlPlaneContext,
): Promise<Response> {
  if (!context.enqueueLaptopFiles) {
    return Response.json({ code: "enqueue_unavailable" }, { status: 503 });
  }
  if (!isJsonRequest(request)) {
    return Response.json({ code: "unsupported_media_type" }, { status: 415 });
  }
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return Response.json({ code: "invalid_json" }, { status: 400 });
  }
  const paths =
    body && typeof body === "object" && "paths" in body
      ? (body as { paths: unknown }).paths
      : undefined;
  if (
    !Array.isArray(paths) ||
    paths.length === 0 ||
    paths.length > 100 ||
    paths.some((path) => typeof path !== "string" || path.length === 0)
  ) {
    return Response.json({ code: "invalid_paths" }, { status: 400 });
  }
  try {
    const offer = await context.enqueueLaptopFiles(paths);
    return Response.json({ offer }, { status: 202 });
  } catch (error) {
    return Response.json(
      {
        code: "enqueue_failed",
        message: error instanceof Error ? error.message : String(error),
      },
      { status: 400 },
    );
  }
}

/**
 * A JSON content type cannot be sent cross-site without a CORS preflight,
 * which the Relay never answers. text/plain could be.
 */
function isJsonRequest(request: Request): boolean {
  const contentType = request.headers.get("content-type") ?? "";
  return /^application\/json\s*(;|$)/i.test(contentType);
}

/** Body `{minutes?}`: whole minutes up to a day, or omitted to pause until resumed. */
async function pauseClipboard(
  request: Request,
  context: ControlPlaneContext,
): Promise<Response> {
  const pause = context.clipboardPause;
  if (!pause) {
    return Response.json({ code: "pause_unavailable" }, { status: 503 });
  }
  if (!isJsonRequest(request)) {
    return Response.json({ code: "unsupported_media_type" }, { status: 415 });
  }
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return Response.json({ code: "invalid_json" }, { status: 400 });
  }
  const minutes =
    body && typeof body === "object" && "minutes" in body
      ? (body as { minutes: unknown }).minutes
      : undefined;
  if (
    minutes !== undefined &&
    (typeof minutes !== "number" ||
      !Number.isInteger(minutes) ||
      minutes < 1 ||
      minutes > maxPauseMinutes)
  ) {
    return Response.json({ code: "invalid_minutes" }, { status: 400 });
  }
  pause.pause(minutes === undefined ? undefined : minutes * 60_000);
  return Response.json(controlState(context));
}

async function resumeClipboard(
  request: Request,
  context: ControlPlaneContext,
): Promise<Response> {
  const pause = context.clipboardPause;
  if (!pause) {
    return Response.json({ code: "pause_unavailable" }, { status: 503 });
  }
  if (!isJsonRequest(request)) {
    return Response.json({ code: "unsupported_media_type" }, { status: 415 });
  }
  pause.resume();
  return Response.json(controlState(context));
}

/**
 * The shell renders no remote assets: Manrope is served from this Relay and
 * the icons are inline SVG. Everything it needs is same-origin, so the policy
 * can start from 'none'. The page holds the pairing secret, and it is also
 * reachable by any browser on loopback, so it gets a real policy rather than
 * none at all.
 */
export const SHELL_CSP = [
  "default-src 'none'",
  "script-src 'unsafe-inline'",
  "style-src 'unsafe-inline'",
  "img-src 'self' data:",
  "font-src 'self'",
  "connect-src 'self'",
  "base-uri 'none'",
  "form-action 'none'",
  "frame-ancestors 'none'",
].join("; ");

/**
 * The policy for the bundled boot page, which Tauri serves from
 * tauri://localhost before the shell navigates to the Relay.
 *
 * It differs from the Relay-served policy in exactly one place, and the
 * difference is required: the boot page polls the Relay's /health endpoint
 * over loopback while it waits for the service to answer, so its connect-src
 * has to name the relay origin. The Relay-served shell talks only to its own
 * origin and keeps the tighter `connect-src 'self'`.
 *
 * tauri.conf.json cannot import this, so tests/design-tokens.test.ts asserts
 * the bundled page matches. If the two policies are edited apart, that test
 * fails rather than the difference quietly becoming a second accident.
 */
export function bundledPageCsp(loopbackOriginPattern: string): string {
  return SHELL_CSP.replace(
    "connect-src 'self'",
    `connect-src 'self' ${loopbackOriginPattern}`,
  );
}

function htmlShellResponse(state: ControlState): Response {
  return new Response(desktopShellHtml(state), {
    headers: {
      "content-type": "text/html; charset=utf-8",
      "cache-control": "no-store",
      "content-security-policy": SHELL_CSP,
      "x-content-type-options": "nosniff",
      "referrer-policy": "no-referrer",
    },
  });
}

/**
 * Manrope is served from the Relay rather than a font CDN. The shell is a LAN
 * product, and ADR 0011 requires the product typeface to be locally packaged.
 * The bytes are baked into the compiled binary, so this works with no network
 * and no installed font.
 */
async function manropeFontResponse(): Promise<Response> {
  try {
    return new Response(await manropeFontBytes(), {
      headers: {
        "content-type": "font/ttf",
        "cache-control": "public, max-age=31536000, immutable",
      },
    });
  } catch (error) {
    return new Response("Font unavailable", { status: 500 });
  }
}
