#!/usr/bin/env bun
import { homedir, hostname } from "node:os";
import { dirname, join } from "node:path";
import { readFile } from "node:fs/promises";
import { createImageOffer } from "./clip-helper";
import { BunProcessRunner, createWaylandClipboardAdapter } from "./clipboard";
import { startClipboardSync, type ClipboardHealth } from "./clipboard-sync";
import { ClipboardPause, withPause } from "./clipboard-pause";
import { loadOrCreateRelayConfig, RelayConfigFile, type LogLevel } from "./config";
import { createLogger } from "./logger";
import { startMdnsAdvertisement } from "./mdns";
import { getLanIPv4Addresses, getPairingHost } from "./network";
import { createPairingCode } from "./pairing";
import { ensurePortFree } from "./port-check";
import { createRelay } from "./relay";
import { openLinkWith } from "./open-link";
import { createTransferHttpAuth } from "../shared/transfer-http-auth";
import { sha256Hex } from "../shared/transfer-crypto";
import {
  JsonTransferQueueStorage,
  TransferQueue,
} from "../transfer/transfer-queue";
import { TransferCoordinator } from "../transfer/transfer-coordinator";
import { answerBrowse, LaptopBrowser } from "../transfer/laptop-browser";
import { SharedFolders } from "./shared-folders";
import {
  LaptopTransferDataPlane,
  ReceiverProgressSessions,
} from "../transfer/laptop-data-plane";
import { preferredTransferChunkBytes } from "../transfer/transfer-chunk-policy";
import { ScreenMirror } from "./screen-mirror";

interface CliOptions {
  host: string;
  configPath: string;
  port?: number;
  maxPayloadBytes?: number;
  logLevel?: LogLevel;
  clipboard: boolean;
  sendPaths: string[];
  showTransfers: boolean;
}

const options = parseArgs(Bun.argv.slice(2));
const config = await loadOrCreateRelayConfig(options.configPath);
const configFile = new RelayConfigFile(options.configPath, config);
const host = options.host;
const port = options.port ?? config.port;
const maxPayloadBytes = options.maxPayloadBytes ?? config.maxPayloadBytes;
const logLevel = options.logLevel ?? config.logLevel;
const logger = createLogger(logLevel);
const relayName = hostname().trim() || "Vidyut Relay";
const pairingSecret = { value: config.pairingSecret };

if (options.showTransfers) {
  await printTransfers(options.configPath);
  process.exit(0);
}

if (options.sendPaths.length > 0) {
  await sendFilesToRunningRelay({
    host,
    port,
    pairingSecret: config.pairingSecret,
    paths: options.sendPaths,
  });
  process.exit(0);
}

await ensurePortFree(host, port);

let clipboardHealth: ClipboardHealth = options.clipboard
  ? { enabled: true, status: "starting", watcher: "wl-paste --watch" }
  : { enabled: false, status: "disabled" };
const transferQueue = await TransferQueue.open({
  storage: new JsonTransferQueueStorage(
    join(dirname(options.configPath), "transfers.json"),
  ),
});
let relay: Awaited<ReturnType<typeof createRelay>>;
const clipboardPause = new ClipboardPause({
  now: Date.now,
  logger,
  onChange: () => relay.publishHealth(),
});
const receiverProgressSessions = new ReceiverProgressSessions();
const laptopBrowser = new LaptopBrowser({ folders: config.sharedFolders });
const sharedFolders = new SharedFolders(
  config.sharedFolders,
  (folders) => laptopBrowser.setFolders(folders),
  (folders) => configFile.update({ sharedFolders: folders }),
);
const transferCoordinator = new TransferCoordinator({
  queue: transferQueue,
  destinationDirectory: config.transferDestination,
  maxFileBytes: config.maxTransferFileBytes,
  maxChunkBytes: preferredTransferChunkBytes,
  publishControl: (message) => relay.publishTransferControl(message),
  progressSessions: receiverProgressSessions,
});
const transferDataPlane = new LaptopTransferDataPlane(
  pairingSecret,
  transferQueue,
  preferredTransferChunkBytes,
  (message) => relay.publishTransferControl(message),
  async () => {
    await transferCoordinator.activateNext();
  },
  (paths) => transferCoordinator.enqueueLaptopFiles(paths),
  {},
  receiverProgressSessions,
);
relay = await createRelay({
  hostname: host,
  port,
  pairingSecret,
  pairingHost: () => getPairingHost(host),
  maxPayloadBytes,
  logger,
  relayName,
  clipboardHealth: () => withPause(clipboardHealth, clipboardPause),
  clipboardPause,
  persistPairingSecret: (secret) => configFile.update({ pairingSecret: secret }),
  transferSnapshot: () => transferQueue.snapshot(),
  enqueueLaptopFiles: (paths) => transferCoordinator.enqueueLaptopFiles(paths),
  transferControl: (message, sourceDeviceId) =>
    transferCoordinator.handleControl(message, sourceDeviceId),
  deviceDisconnected: (deviceId) =>
    transferCoordinator.handleDeviceDisconnected(deviceId),
  deviceConnected: (deviceId, publishControl) =>
    transferCoordinator.handleDeviceConnected(deviceId, publishControl),
  transferHttp: transferDataPlane.handle.bind(transferDataPlane),
  sharedFolders,
  screen: new ScreenMirror({ logger }),
  browse: (request) =>
    answerBrowse(
      request,
      laptopBrowser,
      (entries) => {
        transferCoordinator.enqueueLaptopEntries(entries).catch((error) => {
          logger.error("browse_pull_failed", {
            files: entries.length,
            error: error instanceof Error ? error.message : String(error),
          });
        });
      },
      config.maxTransferFileBytes,
    ),
});
await transferCoordinator.start();

const stopClipboard = options.clipboard
  ? startClipboardSync({
      clipboard: createWaylandClipboardAdapter(new BunProcessRunner(), createImageOffer()),
      pool: relay.pool,
      pairingSecret,
      origin: config.deviceId,
      now: Date.now,
      logger,
      isPaused: () => clipboardPause.paused,
      // Reuses the same process runner type the clipboard adapter uses, so a
      // link launch and a clipboard write are bounded the same way and a hung
      // browser cannot stall the relay.
      openLink: (url) => openLinkWith(new BunProcessRunner(), url),
      onHealthChange: (health) => {
        clipboardHealth = health;
        relay.publishHealth();
      },
    })
  : () => undefined;
const stopMdns = startMdnsAdvertisement({
  instanceName: relayName,
  hostName: hostname().replace(/[^a-zA-Z0-9-]/g, "-") || "vidyut-relay",
  port,
  addresses: getLanIPv4Addresses,
  onError: (error) => logger.error("mdns_failed", { error: error.message }),
});

const pairingCode = createPairingCode({
  host: getPairingHost(host),
  port,
  pairingSecret: pairingSecret.value,
  relayName,
});

logger.info("relay_started", { url: relay.url, maxPayloadBytes, clipboard: options.clipboard });
console.log("Vidyut pairing code:");
console.log(pairingCode.qr);
console.log(pairingCode.raw);
console.log("Manual entry: %s", pairingCode.manual);

for (const signal of ["SIGINT", "SIGTERM"] as const) {
  process.on(signal, async () => {
    logger.info("relay_stopping", { signal });
    stopClipboard();
    clipboardPause.stop();
    stopMdns();
    await relay.stop();
    process.exit(0);
  });
}

function parseArgs(args: string[]): CliOptions {
  const options: CliOptions = {
    host: "0.0.0.0",
    configPath: join(homedir(), ".config", "vidyut", "relay.json"),
    clipboard: true,
    sendPaths: [],
    showTransfers: false,
  };

  for (let index = 0; index < args.length; index += 1) {
    const arg = args[index];
    const next = args[index + 1];
    if (arg === "--host" && next) {
      options.host = next;
      index += 1;
    } else if (arg === "--port" && next) {
      options.port = parsePositiveInteger("--port", next);
      index += 1;
    } else if (arg === "--config" && next) {
      options.configPath = next;
      index += 1;
    } else if (arg === "--max-payload-bytes" && next) {
      options.maxPayloadBytes = parsePositiveInteger("--max-payload-bytes", next);
      index += 1;
    } else if (arg === "--log-level" && next && isLogLevel(next)) {
      options.logLevel = next;
      index += 1;
    } else if (arg === "--no-clipboard") {
      options.clipboard = false;
    } else if (arg === "--send" && next) {
      options.sendPaths.push(next);
      index += 1;
    } else if (arg === "--transfers") {
      options.showTransfers = true;
    } else if (arg === "--help") {
      printHelpAndExit();
    } else {
      throw new Error(`Unknown or incomplete argument: ${arg}`);
    }
  }

  return options;
}

function isLogLevel(value: string): value is LogLevel {
  return value === "debug" || value === "info" || value === "warn" || value === "error";
}

function parsePositiveInteger(flag: string, value: string): number {
  const parsed = Number(value);
  if (!Number.isInteger(parsed) || parsed <= 0) {
    throw new Error(`${flag} must be a positive integer.`);
  }
  return parsed;
}

function printHelpAndExit(): never {
  console.log(`Usage: vidyut-relay [options]

Options:
  --host <host>                 Host to bind (default: 0.0.0.0)
  --port <port>                 Relay port (default: config or 17321)
  --config <path>               Relay config path
  --max-payload-bytes <bytes>   Maximum encrypted payload size
  --log-level <level>           debug | info | warn | error
  --no-clipboard                Run protocol relay without Wayland clipboard sync
  --send <path>                 Queue a file through the running relay (repeatable)
  --transfers                   Print transfer queue and history
`);
  process.exit(0);
}

async function printTransfers(configPath: string): Promise<void> {
  let batches: ReturnType<TransferQueue["snapshot"]>["batches"];
  try {
    const snapshot = JSON.parse(
      await readFile(join(dirname(configPath), "transfers.json"), "utf8"),
    ) as ReturnType<TransferQueue["snapshot"]>;
    batches = [...snapshot.batches].reverse();
  } catch (error) {
    if (
      error &&
      typeof error === "object" &&
      "code" in error &&
      error.code === "ENOENT"
    ) {
      console.log("No file transfers yet.");
      return;
    }
    throw error;
  }
  if (batches.length === 0) {
    console.log("No file transfers yet.");
    return;
  }
  for (const batch of batches) {
    const direction =
      batch.direction === "laptop_to_phone" ? "Sent" : "Received";
    console.log(`${direction} · ${batch.status} · ${new Date(batch.createdAtMs).toLocaleString()}`);
    for (const file of batch.files) {
      const progress = file.size === 0
        ? 100
        : Math.floor((file.confirmedOffset / file.size) * 100);
      console.log(`  ${file.filename} · ${file.status} · ${progress}%`);
    }
  }
}

async function sendFilesToRunningRelay({
  host,
  port,
  pairingSecret,
  paths,
}: {
  host: string;
  port: number;
  pairingSecret: string;
  paths: string[];
}): Promise<void> {
  const body = new TextEncoder().encode(JSON.stringify(paths));
  const digest = await sha256Hex(body);
  const pathAndQuery = `/transfer/v1/local/enqueue?digest=${digest}`;
  const auth = await createTransferHttpAuth({
    pairingSecret,
    method: "POST",
    pathAndQuery,
  });
  const localHost = host === "0.0.0.0" || host === "::" ? "127.0.0.1" : host;
  let response: Response;
  try {
    response = await fetch(`http://${localHost}:${port}${pathAndQuery}`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-vidyut-date": auth.date,
        authorization: auth.authorization,
      },
      body: exactArrayBuffer(body),
      signal: AbortSignal.timeout(30_000),
    });
  } catch {
    throw new Error(
      "The Vidyut relay is not running. Start the user service before sending files.",
    );
  }
  const result = (await response.json()) as {
    offer?: { transferId?: string; files?: unknown[] };
    message?: string;
  };
  if (!response.ok) {
    throw new Error(result.message ?? `Relay rejected the files (${response.status}).`);
  }
  console.log(
    `Queued ${result.offer?.files?.length ?? paths.length} file(s) as ${result.offer?.transferId ?? "a transfer"}.`,
  );
}

function exactArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const buffer = new ArrayBuffer(bytes.byteLength);
  new Uint8Array(buffer).set(bytes);
  return buffer;
}
