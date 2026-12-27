import { mkdir, open, readFile, realpath, rename, unlink } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, isAbsolute, join } from "node:path";

export type LogLevel = "debug" | "info" | "warn" | "error";

export interface PairingSecretRef {
  value: string;
}

export function pairingSecretValue(secret: string | PairingSecretRef): string {
  return typeof secret === "string" ? secret : secret.value;
}

export function pairingSecretRef(secret: string | PairingSecretRef): PairingSecretRef {
  return typeof secret === "string" ? { value: secret } : secret;
}

export function createPairingSecret(): string {
  return randomSecret();
}

export interface RelayConfig {
  pairingSecret: string;
  port: number;
  maxPayloadBytes: number;
  deviceId: string;
  logLevel: LogLevel;
  transferDestination: string;
  maxTransferFileBytes: number;
  /** Folders the phone may browse and pull from (ADR 0026). Empty turns browsing off. */
  sharedFolders: string[];
}

export const defaultRelayPort = 17321;
export const defaultMaxPayloadBytes = 25 * 1024 * 1024;
export const defaultMaxTransferFileBytes = 1024 * 1024 * 1024;

export function defaultSharedFolders(): string[] {
  return ["Desktop", "Documents", "Downloads", "Music", "Pictures", "Videos"].map(
    (name) => join(homedir(), name),
  );
}

export async function loadOrCreateRelayConfig(path: string): Promise<RelayConfig> {
  try {
    const parsed = JSON.parse(await readFile(path, "utf8")) as Partial<RelayConfig>;
    const config = normalizeConfig(parsed);
    if (
      parsed.transferDestination !== config.transferDestination ||
      parsed.maxTransferFileBytes !== config.maxTransferFileBytes ||
      parsed.sharedFolders === undefined
    ) {
      await writeRelayConfig(path, config);
    }
    return config;
  } catch (error) {
    if (!isMissingFile(error)) throw error;
  }

  const config: RelayConfig = {
    pairingSecret: createPairingSecret(),
    port: defaultRelayPort,
    maxPayloadBytes: defaultMaxPayloadBytes,
    deviceId: "laptop",
    logLevel: "info",
    transferDestination: join(homedir(), "Downloads", "Vidyut"),
    maxTransferFileBytes: defaultMaxTransferFileBytes,
    sharedFolders: defaultSharedFolders(),
  };
  await writeRelayConfig(path, config);
  return config;
}

function normalizeConfig(config: Partial<RelayConfig>): RelayConfig {
  if (
    typeof config.pairingSecret !== "string" ||
    typeof config.port !== "number" ||
    typeof config.maxPayloadBytes !== "number" ||
    typeof config.deviceId !== "string" ||
    !isLogLevel(config.logLevel)
  ) {
    throw new Error("Relay config is missing required fields.");
  }
  return {
    pairingSecret: config.pairingSecret,
    port: config.port,
    maxPayloadBytes: config.maxPayloadBytes,
    deviceId: config.deviceId,
    logLevel: config.logLevel,
    transferDestination:
      typeof config.transferDestination === "string" &&
      config.transferDestination.length > 0
        ? config.transferDestination
        : join(homedir(), "Downloads", "Vidyut"),
    maxTransferFileBytes:
      typeof config.maxTransferFileBytes === "number" &&
      Number.isSafeInteger(config.maxTransferFileBytes) &&
      config.maxTransferFileBytes > 0
        ? config.maxTransferFileBytes
        : defaultMaxTransferFileBytes,
    sharedFolders:
      Array.isArray(config.sharedFolders) &&
      config.sharedFolders.every(
        (folder) => typeof folder === "string" && isAbsolute(folder),
      )
        ? config.sharedFolders
        : defaultSharedFolders(),
  };
}

/**
 * Replaces the file in one step. It holds the pairing secret, and a relay that
 * finds half a file does not start.
 */
export async function writeRelayConfig(path: string, config: RelayConfig): Promise<void> {
  await mkdir(dirname(path), { recursive: true });
  // A config kept in a dotfiles repo is a symlink, and must stay one.
  const target = await realpath(path).catch(() => path);
  const temporaryPath = `${target}.${crypto.randomUUID()}.tmp`;
  try {
    const file = await open(temporaryPath, "wx", 0o600);
    try {
      await file.writeFile(`${JSON.stringify(config, null, 2)}\n`);
      await file.sync();
    } finally {
      await file.close();
    }
    await rename(temporaryPath, target);
  } catch (error) {
    await unlink(temporaryPath).catch(() => undefined);
    throw error;
  }
}

/**
 * The config while the relay runs. Changes are written one at a time, each on
 * top of the last, and take effect only once they are on disk. A folder change
 * written beside a secret rotation could otherwise put the old secret back,
 * which unpairs every phone at the next start.
 */
export class RelayConfigFile {
  #tail: Promise<void> = Promise.resolve();

  constructor(
    private readonly path: string,
    readonly current: RelayConfig,
  ) {}

  update(change: Partial<RelayConfig>): Promise<void> {
    const written = this.#tail.then(async () => {
      await writeRelayConfig(this.path, { ...this.current, ...change });
      Object.assign(this.current, change);
    });
    this.#tail = written.catch(() => undefined);
    return written;
  }
}

function isLogLevel(value: unknown): value is LogLevel {
  return (
    value === "debug" ||
    value === "info" ||
    value === "warn" ||
    value === "error"
  );
}

function randomSecret(): string {
  return Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url");
}

function isMissingFile(error: unknown): boolean {
  return Boolean(error && typeof error === "object" && "code" in error && error.code === "ENOENT");
}
