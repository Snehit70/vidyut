import { verifyPairingProof } from "../shared/auth";
import {
  createRelayProof,
  deriveSessionKey,
  isClientChallenge,
  SessionSealer,
  travelsUnsealed,
} from "../shared/session-seal";
import {
  pairingSecretRef,
  type PairingSecretRef,
} from "./config";
import {
  handleControlRequest,
  isControlPath,
  type SharedFolderControl,
} from "./control-plane";
import {
  isLoopbackHost,
  isTrustedWebSocketOrigin,
  rejectUntrustedControlRequest,
} from "./local-origin";
import { noopLogger, type Logger } from "./logger";
import { getPairingHost } from "./network";
import { PayloadPool } from "./payload-pool";
import {
  createSetupStatusReader,
  type LaptopSetupStatus,
  type SetupStatusReader,
} from "./setup-status";
import {
  encodedPayloadBytes,
  isBrowseKind,
  isBrowseRequest,
  isPayloadFrame,
  isScreenStart,
  isTransferControlMessage,
  type BrowseAnswer,
  type BrowseRequest,
  type PayloadFrame,
  type RelayHealth,
  type LaptopTelemetry,
  type RelayFeature,
  type RelayMessage,
  type SessionFeature,
  type TransferControlMessage,
} from "../shared/wire";
import type { ClipboardHealth } from "./clipboard-sync";
import type { ClipboardPause } from "./clipboard-pause";
import { sampleLaptopTelemetry } from "./telemetry";
import type { ScreenMirror, ScreenStream } from "./screen-mirror";
import { maxScreenRecordBytes } from "../shared/screen-seal";

interface RelayOptions {
  hostname: string;
  port: number;
  pairingSecret: string | PairingSecretRef;
  maxPayloadBytes: number;
  pool?: PayloadPool;
  heartbeatIntervalMs?: number;
  staleAfterMs?: number;
  authTimeoutMs?: number;
  logger?: Logger;
  clipboardHealth?: () => ClipboardHealth;
  relayName?: string;
  /** A function is asked on every read, so a laptop that changes networks shows its new address. */
  pairingHost?: string | (() => string);
  persistPairingSecret?: (secret: string) => Promise<void>;
  transferSnapshot?: () => unknown;
  enqueueLaptopFiles?: (paths: string[]) => Promise<unknown>;
  sharedFolders?: SharedFolderControl;
  setupStatus?: SetupStatusReader;
  clipboardPause?: ClipboardPause;
  transferControl?: (
    message: TransferControlMessage,
    sourceDeviceId: string,
  ) => void | Promise<void>;
  deviceDisconnected?: (deviceId: string) => void | Promise<void>;
  deviceConnected?: (
    deviceId: string,
    publishControl: (message: TransferControlMessage) => void,
  ) => void | Promise<void>;
  transferHttp?: (
    request: Request,
    context: { isLoopback: boolean },
  ) => Promise<Response | undefined>;
  telemetry?: () => Promise<LaptopTelemetry>;
  /** Answers the phone reading the laptop's shared folders (ADR 0026). */
  browse?: (request: BrowseRequest) => Promise<BrowseAnswer>;
  /** Shows the phone's screen in a laptop window (ADR 0030). */
  screen?: ScreenMirror;
}

const defaultHeartbeatIntervalMs = 30_000;
const defaultStaleAfterMs = 90_000;
// The phone answers hello within one round trip. A socket that has not proved
// the secret by now is a scanner or a stuck client, and holding it open only
// lets it sit on a challenge.
const defaultAuthTimeoutMs = 10_000;
const telemetryIntervalMs = 5_000;
/**
 * A device this far behind gets only the newest payload, once it catches up.
 * The Pool is latest-wins, so queueing the older ones would spend the phone's
 * WiFi on images it is about to replace.
 */
const payloadBacklogBytes = 1024 * 1024;

interface DeviceSocketData {
  connId: string;
  remote: string;
  challenge: string;
  authenticated: boolean;
  /** Set while an `auth` is being checked, so a second one cannot run beside it. */
  authenticating?: boolean;
  deviceId?: string;
  connectedAt: number;
  lastSeen: number;
  telemetrySubscribed: boolean;
  authTimer?: ReturnType<typeof setTimeout>;
  /** Settles when every transfer control message received so far has been handled. */
  controlTail?: Promise<void>;
  /** The newest payload this device was too far behind to take. */
  waitingPayload?: string | undefined;
  /** Set once `sealed_control` is negotiated; every later control message goes through it. */
  sealer?: SessionSealer;
  /** Set on a screen mirror socket, which carries video records and nothing else. */
  screenStreamId?: string;
  screen?: ScreenStream;
}

type RelaySocket = Bun.ServerWebSocket<DeviceSocketData>;

export interface RelayHandle {
  url: string;
  pool: PayloadPool;
  publishHealth(): void;
  publishTransferControl(message: TransferControlMessage): void;
  stop(): Promise<void>;
}

export async function createRelay(options: RelayOptions): Promise<RelayHandle> {
  const pool = options.pool ?? new PayloadPool();
  const logger = options.logger ?? noopLogger;
  const pairingSecret = pairingSecretRef(options.pairingSecret);
  const devices = new Set<RelaySocket>();
  const startedAt = Date.now();
  const heartbeatIntervalMs = options.heartbeatIntervalMs ?? defaultHeartbeatIntervalMs;
  const staleAfterMs = options.staleAfterMs ?? defaultStaleAfterMs;
  const unsubscribe = pool.subscribe((frame, source) => {
    logger.info("payload_published", {
      ...publisherIdentity(source),
      ...frameIdentity(frame),
      relayLagMs: Date.now() - frame.ts,
    });
    const recipients = broadcastPayload(logger, devices, source, frame);
    logger.info("payload_broadcast", { nonce: frame.nonce, frameTs: frame.ts, recipients, replay: false });
  });

  // Reap sockets whose peer went away without a close frame (WiFi drop,
  // phone killed). Pings keep lastSeen fresh on healthy connections; a
  // socket that stays silent past staleAfterMs is terminated.
  const heartbeat = setInterval(() => {
    const now = Date.now();
    for (const socket of devices) {
      const idleMs = now - socket.data.lastSeen;
      if (idleMs > staleAfterMs) {
        devices.delete(socket);
        logger.warn("socket_reaped", {
          connId: socket.data.connId,
          deviceId: socket.data.deviceId,
          idleMs,
          staleAfterMs,
        });
        notifyDeviceDisconnected(
          devices,
          options.deviceDisconnected,
          socket.data.deviceId,
        );
        stateChanged();
        socket.terminate();
        continue;
      }
      socket.ping();
    }
  }, heartbeatIntervalMs);
  const stateWaiters = new Set<() => void>();
  const stateChanged = () => {
    for (const wake of [...stateWaiters]) wake();
  };
  const waitForStateChange = (ms: number, signal: AbortSignal) =>
    new Promise<void>((resolve) => {
      const done = () => {
        clearTimeout(timer);
        stateWaiters.delete(done);
        signal.removeEventListener("abort", done);
        resolve();
      };
      const timer = setTimeout(done, ms);
      stateWaiters.add(done);
      signal.addEventListener("abort", done);
    });
  const sampleTelemetry = options.telemetry ?? sampleLaptopTelemetry;
  const sendTelemetry = (candidates: RelaySocket[]) => {
    const recipients = candidates.filter(isTelemetryRecipient);
    if (recipients.length === 0) return;
    void sampleTelemetry().then(
      (telemetry) => {
        for (const socket of recipients) {
          if (isTelemetryRecipient(socket)) send(logger, socket, telemetry);
        }
      },
      (error) => logger.error("telemetry_sampling_failed", {
        error: error instanceof Error ? error.message : String(error),
      }),
    );
  };
  // Sampling reads /proc and /sys, and every sample wakes the phone's radio.
  // Only phones showing the numbers right now get them, and with none the
  // timer stops, so an idle Relay stays asleep.
  let telemetryInterval: ReturnType<typeof setInterval> | undefined;
  const startTelemetry = (socket: RelaySocket) => {
    if (!isTelemetryRecipient(socket)) return;
    sendTelemetry([socket]);
    telemetryInterval ??= setInterval(() => {
      const recipients = [...devices].filter(isTelemetryRecipient);
      if (recipients.length === 0) {
        clearInterval(telemetryInterval);
        telemetryInterval = undefined;
        return;
      }
      sendTelemetry(recipients);
    }, telemetryIntervalMs);
  };

  const server = Bun.serve<DeviceSocketData>({
    hostname: options.hostname,
    port: options.port,
    async fetch(request, bunServer) {
      const address = bunServer.requestIP(request);
      const now = Date.now();
      if (
        request.headers.get("upgrade")?.toLowerCase() === "websocket" &&
        !isTrustedWebSocketOrigin(request.headers.get("origin"), bunServer.port ?? options.port)
      ) {
        logger.warn("websocket_origin_rejected", {
          remote: address ? `${address.address}:${address.port}` : "unknown",
        });
        return new Response("Forbidden", { status: 403 });
      }
      const socketData: DeviceSocketData = {
        connId: randomConnId(),
        remote: address ? `${address.address}:${address.port}` : "unknown",
        challenge: randomBase64(24),
        authenticated: false,
        telemetrySubscribed: false,
        connectedAt: now,
        lastSeen: now,
      };
      const pathname = new URL(request.url).pathname;
      if (pathname.startsWith(screenPathPrefix)) {
        // The stream id was handed out on a sealed session, so holding it is
        // the proof; each id admits one socket.
        const streamId = pathname.slice(screenPathPrefix.length);
        if (
          request.headers.get("upgrade")?.toLowerCase() !== "websocket" ||
          !options.screen?.claim(streamId)
        ) {
          return Response.json({ code: "screen_not_found" }, { status: 404 });
        }
        if (bunServer.upgrade(request, { data: { ...socketData, screenStreamId: streamId } })) {
          return undefined;
        }
        // The ticket is spent, so drop the mirror it was for.
        options.screen?.stop();
        return Response.json({ code: "screen_upgrade_failed" }, { status: 400 });
      }
      if (bunServer.upgrade(request, { data: socketData })) {
        return undefined;
      }
      const isLoopback = isLoopbackAddress(address?.address);
      if (pathname.startsWith("/transfer/v1/")) {
        // Bun drops a request whose handler is quiet for 10 s, and hashing a
        // few large files takes longer than that before there is an answer.
        if (isLoopback && pathname === "/transfer/v1/local/enqueue") {
          bunServer.timeout(request, 0);
        }
        const response = await options.transferHttp?.(request, {
          isLoopback,
        });
        return (
          response ??
          Response.json(
            { code: "transfer_not_found" },
            { status: 404 },
          )
        );
      }
      if (pathname === "/health") {
        const snapshot = healthSnapshot(startedAt, devices, pool.current, options.clipboardHealth?.());
        // The detail (device IPs, what was last copied and when) is for the
        // person at this laptop. Anyone else on the WiFi learns only that a
        // Relay is up, and so does a web page that reached loopback under its
        // own hostname.
        const local = isLoopback &&
          isLoopbackHost(request.headers.get("host"), bunServer.port ?? options.port);
        return Response.json(local ? snapshot : { status: snapshot.status });
      }
      if (isControlPath(pathname)) {
        if (!isLoopback) {
          return new Response("Not found", { status: 404 });
        }
        const port = bunServer.port;
        if (port === undefined) {
          return new Response("Relay has no listen port.", { status: 500 });
        }
        const rejection = rejectUntrustedControlRequest(request, port);
        if (rejection) {
          logger.warn("control_request_rejected", { method: request.method, pathname });
          return rejection;
        }
        // Both answer later than Bun's 10 s cut-off: one hashes files first,
        // the other holds until the state moves.
        if (pathname === "/control/v1/transfers/enqueue" || pathname === "/control/v1/state") {
          bunServer.timeout(request, 0);
        }
        return handleControlRequest(request, {
          pairingSecret,
          pairingHost: currentPairingHost(options),
          port,
          relayName: options.relayName ?? "Vidyut Relay",
          authenticatedDeviceCount: () =>
            [...devices].filter((socket) => socket.data.authenticated).length,
          currentPayload: () => pool.current,
          waitForStateChange,
          kickDevices() {
            for (const socket of devices) {
              socket.close(1008, "pairing_secret_rotated");
            }
            // Its key was handed out under the old secret.
            options.screen?.stop();
          },
          ...(options.clipboardHealth && {
            clipboardHealth: options.clipboardHealth,
          }),
          ...(options.persistPairingSecret && {
            persistPairingSecret: options.persistPairingSecret,
          }),
          ...(options.transferSnapshot && {
            transferSnapshot: options.transferSnapshot,
          }),
          ...(options.enqueueLaptopFiles && {
            enqueueLaptopFiles: options.enqueueLaptopFiles,
          }),
          ...(options.screen && { screen: options.screen }),
          ...(options.sharedFolders && {
            sharedFolders: options.sharedFolders,
          }),
          ...(options.clipboardPause && {
            clipboardPause: options.clipboardPause,
          }),
          setupStatus,
        });
      }
      return new Response("Vidyut relay", { status: 200 });
    },
    websocket: {
      // Bun's default cap is 16 MiB per message, and a publish carries the
      // ciphertext as base64 inside JSON, so the default silently dropped the
      // socket (1006) for anything over ~12 MiB of plaintext. Size the cap from
      // maxPayloadBytes so an over-limit frame reaches the payload_too_large
      // check below instead.
      maxPayloadLength: Math.max(
        websocketMessageLimit(options.maxPayloadBytes),
        maxScreenRecordBytes + websocketEnvelopeBytes,
      ),
      // Bun's default is 16 MiB, past which it silently discards every later
      // message until the backlog drains. One image payload is larger than
      // that, so on slow WiFi the control messages behind it vanished, and a
      // sealed session cannot survive a missing message. Two payloads fit:
      // one going out, and one sent as the first reaches its end.
      backpressureLimit: 2 * websocketMessageLimit(options.maxPayloadBytes),
      open(socket) {
        const screenStreamId = socket.data.screenStreamId;
        if (screenStreamId !== undefined) {
          const stream = options.screen?.attach(screenStreamId, (code, reason) =>
            socket.close(code, reason),
          );
          if (!stream) {
            socket.close(1008, "screen_not_found");
            return;
          }
          socket.data.screen = stream;
          return;
        }
        devices.add(socket);
        logger.info("device_connected", { connId: socket.data.connId, remote: socket.data.remote });
        socket.data.authTimer = setTimeout(() => {
          if (socket.data.authenticated) return;
          logger.warn("auth_failed", {
            connId: socket.data.connId,
            remote: socket.data.remote,
            reason: "auth_timeout",
          });
          socket.close(1008, "auth_timeout");
        }, options.authTimeoutMs ?? defaultAuthTimeoutMs);
        send(logger, socket, {
          v: 1,
          kind: "hello",
          challenge: socket.data.challenge,
          maxPayloadBytes: options.maxPayloadBytes,
          features: [
            ...relayFeatures,
            ...(options.browse ? (["browse_files"] as const) : []),
            ...(options.screen ? (["screen_mirror"] as const) : []),
          ],
        });
      },
      async message(socket, rawMessage) {
        socket.data.lastSeen = Date.now();
        if (socket.data.screenStreamId !== undefined) {
          if (typeof rawMessage === "string" || !socket.data.screen?.receive(rawMessage)) {
            socket.close(1008, "bad_record");
          }
          return;
        }
        let message = parseMessage(rawMessage);
        if (!message) {
          sendError(logger, socket, "bad_message", "Message must be valid JSON.");
          return;
        }
        const sealer = socket.data.sealer;
        if (sealer && message.kind === "sealed") {
          try {
            message = sealer.open(message);
          } catch (error) {
            // The counters cannot resynchronise after a lost or forged
            // message, so the session ends and the phone reconnects.
            logger.warn("sealed_message_rejected", {
              connId: socket.data.connId,
              deviceId: socket.data.deviceId,
              error: error instanceof Error ? error.message : String(error),
            });
            socket.close(1008, "seal_failed");
            return;
          }
        } else if (sealer && !travelsUnsealed(message)) {
          logger.warn("sealed_message_rejected", {
            connId: socket.data.connId,
            deviceId: socket.data.deviceId,
            kind: message.kind,
            error: "unsealed control message on a sealed session",
          });
          socket.close(1008, "seal_required");
          return;
        }

        if (!socket.data.authenticated) {
          if (socket.data.authenticating) {
            socket.close(1008, "auth_required");
            return;
          }
          socket.data.authenticating = true;
          await authenticate(
            logger,
            socket,
            message,
            pairingSecret.value,
            () => devices.has(socket),
            () => pool.current,
            relayHealth(options.relayName ?? "Vidyut Relay", options.clipboardHealth?.()),
          );
          if (socket.data.authenticated) {
            clearTimeout(socket.data.authTimer);
            notifyDeviceConnected(
              options.deviceConnected,
              socket.data.deviceId,
              (message) => send(logger, socket, message),
            );
            startTelemetry(socket);
            stateChanged();
          }
          return;
        }

        if (message.kind === "telemetry_subscribe") {
          const active = message.active === true;
          const changed = socket.data.telemetrySubscribed !== active;
          socket.data.telemetrySubscribed = active;
          if (active && changed) startTelemetry(socket);
          return;
        }

        if (isBrowseKind(message.kind)) {
          await answerBrowse(logger, socket, message, options.browse);
          return;
        }

        if (message.kind === "screen_start") {
          answerScreenStart(logger, socket, message, options.screen);
          return;
        }

        if (isTransferControlMessage(message)) {
          // Bun starts the next message while this one still awaits, and an
          // offer touches the disk before the queue knows it. Unordered, a
          // quick cancel found no such transfer and the offer then started.
          const control = message;
          const routed = (socket.data.controlTail ?? Promise.resolve()).then(() =>
            routeTransferControl(logger, devices, socket, control, options.transferControl),
          );
          socket.data.controlTail = routed.catch(() => undefined);
          await routed;
          return;
        }

        if (message.kind !== "publish" || !isPayloadFrame(message.frame)) {
          sendError(
            logger,
            socket,
            "bad_message",
            "Authenticated devices may publish payload frames or valid transfer control messages.",
          );
          return;
        }

        if (encodedPayloadBytes(message.frame) > options.maxPayloadBytes) {
          sendError(logger, socket, "payload_too_large", `Payload exceeds ${options.maxPayloadBytes} bytes.`);
          return;
        }

        const clockOffsetMs = senderClockOffset(message.sentAt);
        const accepted = await pool.publish(
          message.frame,
          socket,
          message.frame.ts + clockOffsetMs,
        );
        if (!accepted) {
          logger.warn("payload_stale_dropped", {
            connId: socket.data.connId,
            deviceId: socket.data.deviceId,
            ...frameIdentity(message.frame),
            clockOffsetMs,
            currentTs: pool.current?.ts,
          });
        }
        send(logger, socket, {
          v: 1,
          kind: "ack",
          ts: message.frame.ts,
          ...(!accepted && { stale: true as const }),
        });
      },
      drain(socket) {
        const waiting = socket.data.waitingPayload;
        if (waiting === undefined || socket.getBufferedAmount() > payloadBacklogBytes) return;
        socket.data.waitingPayload = undefined;
        deliver(logger, socket, waiting);
      },
      pong(socket) {
        socket.data.lastSeen = Date.now();
      },
      // The phone's own 30s keepalive pings count as liveness too, so reap
      // accuracy no longer depends solely on the relay's outbound ping→pong.
      ping(socket) {
        socket.data.lastSeen = Date.now();
      },
      close(socket, wsCode, wsReason) {
        if (socket.data.screenStreamId !== undefined) {
          socket.data.screen?.closed();
          return;
        }
        clearTimeout(socket.data.authTimer);
        // A reaped socket was already removed by the heartbeat sweep and got
        // its socket_reaped terminal event; skip it so each connection ends
        // with exactly one terminal event.
        if (!devices.delete(socket)) return;
        logger.info("device_disconnected", {
          connId: socket.data.connId,
          deviceId: socket.data.deviceId,
          authenticated: socket.data.authenticated,
          durationMs: Date.now() - socket.data.connectedAt,
          wsCode,
          wsReason,
        });
        if (socket.data.authenticated) stateChanged();
        notifyDeviceDisconnected(
          devices,
          options.deviceDisconnected,
          socket.data.deviceId,
        );
      },
    },
  });

  // One cached probe per Relay. Probing forks several processes, and the
  // control plane is read on a poll, so an uncached read storms the machine.
  // Made after the listen, because the firewall row is about this port.
  const setupStatus: SetupStatusReader = options.setupStatus ??
    createSetupStatusReader({ deps: { port: server.port ?? options.port } });

  return {
    url: `ws://${server.hostname}:${server.port}`,
    pool,
    publishHealth() {
      stateChanged();
      broadcast(
        logger,
        devices,
        undefined,
        {
          v: 1,
          kind: "health",
          health: relayHealth(
            options.relayName ?? "Vidyut Relay",
            options.clipboardHealth?.(),
          ),
        },
      );
    },
    publishTransferControl(message) {
      if (!isTransferControlMessage(message)) {
        throw new TypeError("Invalid transfer control message.");
      }
      const recipients = broadcast(logger, devices, undefined, message);
      logger.info("transfer_control_routed", {
        origin: "local",
        kind: message.kind,
        transferId: transferIdOf(message),
        recipients,
      });
    },
    async stop() {
      clearInterval(heartbeat);
      clearInterval(telemetryInterval);
      unsubscribe();
      options.screen?.stop();
      server.stop(true);
      devices.clear();
      stateChanged();
    },
  };
}

async function routeTransferControl(
  logger: Logger,
  devices: Set<RelaySocket>,
  socket: RelaySocket,
  message: TransferControlMessage,
  transferControl: RelayOptions["transferControl"],
): Promise<void> {
  try {
    await transferControl?.(message, socket.data.deviceId ?? "unknown");
  } catch (error) {
    logger.error("transfer_control_failed", {
      connId: socket.data.connId,
      deviceId: socket.data.deviceId,
      kind: message.kind,
      transferId: transferIdOf(message),
      error: error instanceof Error ? error.message : String(error),
    });
    sendError(
      logger,
      socket,
      "transfer_control_failed",
      "Transfer control could not be processed.",
    );
    return;
  }
  const recipients = broadcast(logger, devices, socket, message);
  logger.info("transfer_control_routed", {
    connId: socket.data.connId,
    deviceId: socket.data.deviceId,
    kind: message.kind,
    transferId: transferIdOf(message),
    recipients,
  });
}

function currentPairingHost(options: RelayOptions): string {
  const host = options.pairingHost;
  if (typeof host === "function") return host();
  return host ?? getPairingHost(options.hostname);
}

/**
 * How far the sender's clock is behind the Relay's (negative when ahead),
 * measured at receipt. Includes the one-way network delay, which is noise at
 * the scale of clipboard races. Senders that predate `sentAt` get 0.
 */
function senderClockOffset(sentAt: unknown): number {
  if (typeof sentAt !== "number" || !Number.isFinite(sentAt)) return 0;
  return Date.now() - sentAt;
}

const websocketEnvelopeBytes = 64 * 1024;

const screenPathPrefix = "/screen/v1/";

export function websocketMessageLimit(maxPayloadBytes: number): number {
  return Math.ceil(maxPayloadBytes / 3) * 4 + websocketEnvelopeBytes;
}

const relayFeatures: readonly RelayFeature[] = [
  "telemetry_subscribe",
  "relay_proof",
  "sealed_control",
  "deferred_file_hash",
];

function isTelemetryRecipient(socket: RelaySocket): boolean {
  return socket.data.authenticated && socket.data.telemetrySubscribed;
}

function notifyDeviceDisconnected(
  devices: Set<RelaySocket>,
  callback: RelayOptions["deviceDisconnected"],
  deviceId: string | undefined,
): void {
  if (!callback || !deviceId) return;
  if ([...devices].some(
    (socket) =>
      socket.data.authenticated && socket.data.deviceId === deviceId,
  )) {
    return;
  }
  void Promise.resolve()
    .then(() => callback(deviceId))
    .catch(() => undefined);
}

function notifyDeviceConnected(
  callback: RelayOptions["deviceConnected"],
  deviceId: string | undefined,
  publishControl: (message: TransferControlMessage) => void,
): void {
  if (!callback || !deviceId) return;
  void Promise.resolve()
    .then(() => callback(deviceId, publishControl))
    .catch(() => undefined);
}

function isLoopbackAddress(address: string | undefined): boolean {
  return (
    address === "127.0.0.1" ||
    address === "::1" ||
    address?.startsWith("127.") === true ||
    address?.startsWith("::ffff:127.") === true
  );
}

async function authenticate(
  logger: Logger,
  socket: RelaySocket,
  message: RelayMessage,
  pairingSecret: string,
  isConnected: () => boolean,
  latestPayload: () => PayloadFrame | undefined,
  health: RelayHealth,
): Promise<void> {
  if (message.kind !== "auth") {
    logger.warn("auth_failed", { connId: socket.data.connId, remote: socket.data.remote, reason: "not_auth_message" });
    sendError(logger, socket, "auth_required", "Device must authenticate before publishing or receiving payloads.");
    socket.close(1008, "auth_required");
    return;
  }

  const valid = await verifyPairingProof(pairingSecret, socket.data.challenge, message.deviceId, message.proof);
  if (!valid) {
    logger.warn("auth_failed", { connId: socket.data.connId, remote: socket.data.remote, reason: "proof_rejected" });
    sendError(logger, socket, "auth_failed", "Pairing secret proof was rejected.");
    socket.close(1008, "auth_failed");
    return;
  }

  // The phone hung up while its proof was checked. Its close already ran, so
  // marking it connected now would leave it connected for good.
  if (!isConnected()) return;

  socket.data.authenticated = true;
  socket.data.deviceId = message.deviceId;
  // A phone that predates telemetry_subscribe never asks, so it keeps the
  // always-on stream it was built against.
  socket.data.telemetrySubscribed = !(
    Array.isArray(message.features) &&
    message.features.includes("telemetry_subscribe")
  );
  // A phone that sends a clientChallenge wants this Relay to prove it holds
  // the secret too. Older phones send none and get the one-way handshake.
  const clientChallenge = isClientChallenge(message.clientChallenge) ? message.clientChallenge : undefined;
  const sessionFeatures: SessionFeature[] =
    clientChallenge && Array.isArray(message.features) && message.features.includes("sealed_control")
      ? ["sealed_control"]
      : [];
  logger.info("auth_ok", {
    connId: socket.data.connId,
    deviceId: message.deviceId,
    msSinceConnect: Date.now() - socket.data.connectedAt,
    relayProof: clientChallenge !== undefined,
    sealed: sessionFeatures.includes("sealed_control"),
  });
  send(logger, socket, {
    v: 1,
    kind: "auth_ok",
    health,
    ...(clientChallenge && {
      relayProof: createRelayProof(
        pairingSecret,
        socket.data.challenge,
        clientChallenge,
        sessionFeatures,
        message.deviceId,
      ),
      features: sessionFeatures,
    }),
  });
  if (clientChallenge && sessionFeatures.includes("sealed_control")) {
    socket.data.sealer = new SessionSealer(
      deriveSessionKey(pairingSecret, socket.data.challenge, clientChallenge, message.deviceId),
      "relay_to_phone",
    );
  }
  // Read only now: a payload published during the check reached the devices
  // that were connected then, which did not include this one.
  const currentPayload = latestPayload();
  if (currentPayload) {
    send(logger, socket, { v: 1, kind: "payload", frame: currentPayload });
    logger.info("payload_broadcast", {
      nonce: currentPayload.nonce,
      frameTs: currentPayload.ts,
      recipients: 1,
      replay: true,
    });
  }
}

function relayHealth(
  relayName: string,
  clipboard?: ClipboardHealth,
): RelayHealth {
  return {
    status: clipboard?.status === "degraded" ? "degraded" : "ok",
    relayName,
    ...(clipboard && { clipboard }),
  };
}

// The one-curl liveness surface (#36): identity and age only — never payload
// content, never the pairing secret.
function healthSnapshot(
  startedAt: number,
  devices: Set<RelaySocket>,
  currentPayload: PayloadFrame | undefined,
  clipboard?: ClipboardHealth,
): Record<string, unknown> {
  const now = Date.now();
  return {
    status: clipboard?.status === "degraded" ? "degraded" : "ok",
    uptimeSeconds: Math.floor((now - startedAt) / 1000),
    ...(clipboard && { clipboard }),
    devices: [...devices]
      .filter((socket) => socket.data.authenticated)
      .map((socket) => ({
        deviceId: socket.data.deviceId,
        remote: socket.data.remote,
        connectedSeconds: Math.floor((now - socket.data.connectedAt) / 1000),
        lastSeenSecondsAgo: Math.floor((now - socket.data.lastSeen) / 1000),
      })),
    pool: currentPayload
      ? {
          type: currentPayload.type,
          mime: currentPayload.mime,
          bytes: encodedPayloadBytes(currentPayload),
          origin: currentPayload.origin,
          ageSeconds: Math.floor((now - currentPayload.ts) / 1000),
        }
      : null,
  };
}

function broadcast(
  logger: Logger,
  devices: Set<RelaySocket>,
  publisher: unknown,
  message: RelayMessage,
): number {
  let recipients = 0;
  for (const device of devices) {
    if (device !== publisher && device.data.authenticated) {
      send(logger, device, message);
      recipients += 1;
    }
  }
  return recipients;
}

/** Payload frames are the same bytes for every device, so they are encoded once. */
function broadcastPayload(
  logger: Logger,
  devices: Set<RelaySocket>,
  publisher: unknown,
  frame: PayloadFrame,
): number {
  const recipients = [...devices].filter(
    (device) => device !== publisher && device.data.authenticated,
  );
  if (recipients.length === 0) return 0;
  const text = JSON.stringify({ v: 1, kind: "payload", frame } satisfies RelayMessage);
  for (const device of recipients) {
    if (device.getBufferedAmount() > payloadBacklogBytes) {
      device.data.waitingPayload = text;
    } else {
      device.data.waitingPayload = undefined;
      deliver(logger, device, text);
    }
  }
  return recipients.length;
}

function publisherIdentity(source: unknown): Record<string, unknown> {
  if (source && typeof source === "object" && "data" in source) {
    const socket = source as RelaySocket;
    return { connId: socket.data.connId, deviceId: socket.data.deviceId };
  }
  return { origin: "local" };
}

function frameIdentity(frame: PayloadFrame): Record<string, unknown> {
  return {
    type: frame.type,
    mime: frame.mime,
    bytes: encodedPayloadBytes(frame),
    nonce: frame.nonce,
    frameTs: frame.ts,
  };
}

async function answerBrowse(
  logger: Logger,
  socket: RelaySocket,
  message: unknown,
  browse: RelayOptions["browse"],
): Promise<void> {
  const raw = message as Record<string, unknown>;
  const requestId = typeof raw.requestId === "string" ? raw.requestId : "";
  const reply = (answer: BrowseAnswer) =>
    send(logger, socket, { v: 1, kind: "browse_result", requestId, ...answer });
  // Listings name the laptop's files, so they travel sealed or not at all.
  if (!socket.data.sealer) {
    reply({ ok: false, code: "seal_required", message: "Update Vidyut on the phone to browse the laptop." });
    return;
  }
  if (!isBrowseRequest(message)) {
    reply({ ok: false, code: "bad_request", message: "The browse request was malformed." });
    return;
  }
  if (!browse) {
    reply({ ok: false, code: "browse_unavailable", message: "This laptop does not share folders." });
    return;
  }
  try {
    const answer = await browse(message);
    if (message.kind === "browse_pull" && answer.ok && "queued" in answer) {
      logger.info("browse_pull_queued", {
        connId: socket.data.connId,
        deviceId: socket.data.deviceId,
        files: answer.queued.files,
        bytes: answer.queued.bytes,
      });
    }
    reply(answer);
  } catch (error) {
    logger.error("browse_failed", {
      connId: socket.data.connId,
      deviceId: socket.data.deviceId,
      kind: message.kind,
      error: error instanceof Error ? error.message : String(error),
    });
    reply({ ok: false, code: "browse_failed", message: "The laptop could not read that." });
  }
}

function answerScreenStart(
  logger: Logger,
  socket: RelaySocket,
  message: unknown,
  screen: ScreenMirror | undefined,
): void {
  const fail = (code: string, text: string) =>
    send(logger, socket, { v: 1, kind: "screen_failed", code, message: text });
  // The reply carries the stream key, so it travels sealed or not at all.
  if (!socket.data.sealer) {
    fail("seal_required", "Update Vidyut on the phone to mirror its screen.");
    return;
  }
  if (!screen) {
    fail("screen_unavailable", "This laptop cannot show the phone screen.");
    return;
  }
  if (!isScreenStart(message)) {
    fail("bad_request", "The screen mirror request was malformed.");
    return;
  }
  const answer = screen.start(socket.data.deviceId ?? "unknown", message.width, message.height);
  if (answer.ok) {
    send(logger, socket, { v: 1, kind: "screen_ready", streamId: answer.streamId, key: answer.key });
  } else {
    fail(answer.code, answer.message);
  }
}

function transferIdOf(message: TransferControlMessage): string {
  return message.kind === "transfer_offer"
    ? message.offer.transferId
    : message.transferId;
}

function send(logger: Logger, socket: RelaySocket, message: RelayMessage): void {
  const sealer = socket.data.sealer;
  deliver(logger, socket, JSON.stringify(sealer && !travelsUnsealed(message) ? sealer.seal(message) : message));
}

/**
 * Bun answers 0 when it threw the message away. On an open socket that means
 * the device stopped reading long ago; it has missed something it will never
 * be sent again, so end the connection and let it reconnect and catch up.
 */
function deliver(logger: Logger, socket: RelaySocket, text: string): void {
  if (socket.send(text) !== 0 || socket.readyState !== WebSocket.OPEN) return;
  logger.warn("send_dropped", {
    connId: socket.data.connId,
    deviceId: socket.data.deviceId,
    bufferedBytes: socket.getBufferedAmount(),
  });
  socket.terminate();
}

function sendError(logger: Logger, socket: RelaySocket, code: string, message: string): void {
  logger.warn("client_error_sent", {
    connId: socket.data.connId,
    deviceId: socket.data.deviceId,
    code,
  });
  send(logger, socket, { v: 1, kind: "error", code, message });
}

function parseMessage(rawMessage: string | Buffer): RelayMessage | undefined {
  try {
    return JSON.parse(String(rawMessage)) as RelayMessage;
  } catch {
    return undefined;
  }
}

function randomConnId(): string {
  return Buffer.from(crypto.getRandomValues(new Uint8Array(4))).toString("hex");
}

function randomBase64(byteLength: number): string {
  return Buffer.from(crypto.getRandomValues(new Uint8Array(byteLength))).toString("base64");
}
