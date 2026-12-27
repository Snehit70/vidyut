import {
  mkdir,
  readFile,
  rename,
  stat,
  unlink,
  writeFile,
} from "node:fs/promises";
import { dirname } from "node:path";
import type {
  TransferDirection,
  TransferFileOffer,
  TransferOffer,
  TransferTimingSummary,
} from "../shared/wire";
import {
  isSha256Hex,
  isTransferOffer,
  unknownTransferSha256,
} from "../shared/wire";
import { partialPathFor } from "./transfer-paths";

export type TransferFileStatus =
  | "queued"
  | "active"
  | "verifying"
  | "finalizing"
  | "paused"
  | "completed"
  | "failed"
  | "cancelled";

export type TransferBatchStatus =
  | "queued"
  | "active"
  | "paused"
  | "completed"
  | "completed_with_issues"
  | "cancelled"
  | "expired";

export interface TransferFileRecord extends TransferFileOffer {
  sourcePath?: string;
  destinationPath?: string;
  finalizingPath?: string;
  maxChunkBytes?: number;
  status: TransferFileStatus;
  confirmedOffset: number;
  errorCode?: string;
  timing?: TransferTimingSummary;
}

export const transferTimingStage = {
  firstPayloadByte: "first_payload_byte",
  lastPayloadByte: "last_payload_byte",
  receiverVerification: "receiver_verification",
  publishFinalization: "publish_finalization",
  durableCompletion: "durable_completion",
} as const;

export interface TransferBatchRecord {
  transferId: string;
  batchId: string;
  origin: string;
  direction: TransferDirection;
  sourceDeviceId?: string;
  createdAtMs: number;
  updatedAtMs: number;
  expiresAtMs: number;
  status: TransferBatchStatus;
  files: TransferFileRecord[];
}

export interface TransferQueueSnapshot {
  v: 1;
  batches: TransferBatchRecord[];
}

export interface TransferQueueStorage {
  load(): Promise<TransferQueueSnapshot | undefined>;
  /**
   * Batches and files that did not change since the last save are the same
   * objects as last time, and the queue never edits one it handed over.
   */
  save(snapshot: TransferQueueSnapshot): Promise<void>;
}

export interface EnqueueTransferFile {
  filename: string;
  mime: string;
  size: number;
  lastModifiedMs: number;
  sha256: string;
  sourcePath?: string;
  destinationPath?: string;
  folder?: string;
}

export interface TransferClaim {
  batch: TransferBatchRecord;
  file: TransferFileRecord;
}

const sevenDaysMs = 7 * 24 * 60 * 60 * 1000;

export class TransferQueue {
  private readonly monotonicAnchors = new Map<string, number>();
  private persistTail: Promise<void> = Promise.resolve();
  /** A save that has not read the state yet, so it covers later changes too. */
  private pendingSave: Promise<void> | undefined;
  private readonly savedBatches = new WeakMap<
    TransferBatchRecord,
    TransferBatchRecord
  >();
  private readonly savedFiles = new WeakMap<
    TransferFileRecord,
    TransferFileRecord
  >();
  private readonly changeWaiters = new Set<() => void>();
  private readonly claimListeners: Array<(transferId: string) => void> = [];
  private constructor(
    private readonly storage: TransferQueueStorage,
    private state: TransferQueueSnapshot,
    private readonly now: () => number,
    private readonly id: (prefix: string) => string,
    private readonly monotonicNow: () => number,
  ) {}

  static async open({
    storage,
    now = Date.now,
    id = defaultId,
    monotonicNow = () => performance.now(),
  }: {
    storage: TransferQueueStorage;
    now?: () => number;
    id?: (prefix: string) => string;
    monotonicNow?: () => number;
  }): Promise<TransferQueue> {
    const state = (await storage.load()) ?? { v: 1, batches: [] };
    assertSnapshot(state);
    const queue = new TransferQueue(storage, state, now, id, monotonicNow);
    await queue.recoverInterrupted();
    await queue.expire();
    return queue;
  }

  snapshot(): TransferQueueSnapshot {
    return structuredClone(this.state);
  }

  /** One batch, without copying the history around it. */
  batch(transferId: string): TransferBatchRecord | undefined {
    const batch = this.state.batches.find(
      (candidate) => candidate.transferId === transferId,
    );
    return batch && { ...batch, files: batch.files.map((file) => ({ ...file })) };
  }

  /** One file, without copying the history around it. */
  file(
    transferId: string,
    fileId: string,
    direction?: TransferDirection,
  ): TransferFileRecord | undefined {
    const batch = this.state.batches.find(
      (candidate) => candidate.transferId === transferId,
    );
    if (!batch || (direction !== undefined && batch.direction !== direction)) {
      return undefined;
    }
    const file = batch.files.find((candidate) => candidate.fileId === fileId);
    return file && { ...file };
  }

  /** Calls `listener` with the transfer each time one of its files starts. */
  onClaim(listener: (transferId: string) => void): void {
    this.claimListeners.push(listener);
  }

  /**
   * Whether an active file reaches exactly `offset` confirmed bytes within
   * `timeoutMs`. Gives up early when the file stops being active.
   */
  async waitForConfirmedOffset(
    transferId: string,
    fileId: string,
    offset: number,
    timeoutMs: number,
  ): Promise<boolean> {
    const deadline = performance.now() + timeoutMs;
    for (;;) {
      const file = this.file(transferId, fileId);
      if (file?.status !== "active") return false;
      if (file.confirmedOffset >= offset) return file.confirmedOffset === offset;
      const remaining = deadline - performance.now();
      if (remaining <= 0) return false;
      await new Promise<void>((resolve) => {
        const wake = () => {
          clearTimeout(timer);
          this.changeWaiters.delete(wake);
          resolve();
        };
        const timer = setTimeout(wake, remaining);
        this.changeWaiters.add(wake);
      });
    }
  }

  async enqueue({
    direction,
    origin,
    files,
    sourceDeviceId,
  }: {
    direction: TransferDirection;
    origin: string;
    files: EnqueueTransferFile[];
    sourceDeviceId?: string;
  }): Promise<TransferBatchRecord> {
    if (files.length === 0) throw new RangeError("A batch needs at least one file.");
    const timestamp = this.now();
    const batchId = this.id("batch");
    const transferId = this.id("transfer");
    const batch: TransferBatchRecord = {
      transferId,
      batchId,
      origin,
      direction,
      ...(sourceDeviceId === undefined ? {} : { sourceDeviceId }),
      createdAtMs: timestamp,
      updatedAtMs: timestamp,
      expiresAtMs: timestamp + sevenDaysMs,
      status: "queued",
      files: files.map((file) => ({
        ...file,
        fileId: this.id("file"),
        status: "queued",
        confirmedOffset: 0,
        timing: this.newTiming(),
      })),
    };
    assertBatch(batch);
    this.state.batches.push(batch);
    await this.persist(batch);
    return structuredClone(batch);
  }

  async acceptOffer(
    offer: TransferOffer,
    destinationPaths: ReadonlyMap<string, string>,
    sourceDeviceId?: string,
  ): Promise<TransferBatchRecord> {
    if (!isTransferOffer(offer)) throw new Error("Invalid transfer offer.");
    if (offer.files.some((file) => !destinationPaths.get(file.fileId))) {
      throw new Error("Every received file needs a destination path.");
    }
    const existing = this.state.batches.find(
      (batch) => batch.transferId === offer.transferId,
    );
    if (existing) {
      if (!offersMatch(this.offer(existing.transferId), offer)) {
        throw new Error("Transfer identity conflicts with an existing offer.");
      }
      if (sourceDeviceId !== undefined && existing.sourceDeviceId === undefined) {
        existing.sourceDeviceId = sourceDeviceId;
        await this.persist(existing, []);
      }
      return structuredClone(existing);
    }
    const timestamp = this.now();
    const batch: TransferBatchRecord = {
      ...offer,
      ...(sourceDeviceId === undefined ? {} : { sourceDeviceId }),
      updatedAtMs: timestamp,
      expiresAtMs: timestamp + sevenDaysMs,
      status: "queued",
      files: offer.files.map((file) => ({
        ...file,
        destinationPath: destinationPaths.get(file.fileId)!,
        status: "queued",
        confirmedOffset: 0,
        timing: this.newTiming(),
      })),
    };
    assertBatch(batch);
    this.state.batches.push(batch);
    await this.persist(batch);
    return structuredClone(batch);
  }

  async associateSourceDevice(
    transferId: string,
    sourceDeviceId: string,
  ): Promise<void> {
    const batch = this.findBatch(transferId);
    if (batch.sourceDeviceId !== undefined) return;
    batch.sourceDeviceId = sourceDeviceId;
    this.touch(batch);
    await this.persist(batch, []);
  }

  offer(transferId: string): TransferOffer {
    const batch = this.findBatch(transferId);
    return {
      transferId: batch.transferId,
      batchId: batch.batchId,
      origin: batch.origin,
      direction: batch.direction,
      createdAtMs: batch.createdAtMs,
      files: batch.files.map(
        ({
          fileId,
          filename,
          mime,
          size,
          lastModifiedMs,
          lastModifiedKnown,
          sha256,
          senderTiming,
          folder,
        }) => ({
          fileId,
          filename,
          mime,
          size,
          lastModifiedMs,
          ...(lastModifiedKnown === undefined ? {} : { lastModifiedKnown }),
          sha256,
          ...(senderTiming === undefined ? {} : { senderTiming }),
          ...(folder === undefined ? {} : { folder }),
        }),
      ),
    };
  }

  async claimNext(): Promise<TransferClaim | undefined> {
    await this.expire();
    if (
      this.state.batches.some((batch) =>
        batch.files.some(
          (file) =>
            file.status === "active" ||
            file.status === "verifying" ||
            file.status === "finalizing",
        ),
      )
    ) {
      return undefined;
    }
    for (const batch of this.state.batches) {
      if (isTerminalBatch(batch.status) || batch.status === "paused") continue;
      const file = batch.files.find((candidate) => candidate.status === "queued");
      if (!file) continue;
      file.status = "active";
      batch.status = "active";
      this.touch(batch);
      for (const listener of this.claimListeners) listener(batch.transferId);
      await this.persist(batch, [file]);
      return { batch: this.batch(batch.transferId)!, file: { ...file } };
    }
    return undefined;
  }

  async confirmProgress(
    transferId: string,
    fileId: string,
    confirmedOffset: number,
    maxChunkBytes?: number,
  ): Promise<void> {
    const { batch, file } = this.findFile(transferId, fileId);
    if (file.status !== "active") {
      throw new Error("Only an active file can confirm progress.");
    }
    if (
      !Number.isSafeInteger(confirmedOffset) ||
      confirmedOffset < file.confirmedOffset ||
      confirmedOffset > file.size
    ) {
      throw new RangeError("Confirmed offset must be monotonic and within the file.");
    }
    if (
      maxChunkBytes !== undefined &&
      (!Number.isSafeInteger(maxChunkBytes) || maxChunkBytes <= 0)
    ) {
      throw new RangeError("Maximum chunk bytes must be a positive integer.");
    }
    file.confirmedOffset = confirmedOffset;
    if (maxChunkBytes !== undefined) file.maxChunkBytes = maxChunkBytes;
    this.touch(batch);
    await this.persist(batch, [file]);
  }

  async complete(
    transferId: string,
    fileId: string,
    verifiedSha256: string,
  ): Promise<void> {
    const { batch, file } = this.findFile(transferId, fileId);
    if (
      file.status !== "active" &&
      file.status !== "verifying" &&
      file.status !== "finalizing"
    ) {
      throw new Error(
        "Only an active, verifying, or finalizing file can complete.",
      );
    }
    if (file.confirmedOffset !== file.size) {
      throw new Error("A file cannot complete before every byte is confirmed.");
    }
    if (file.sha256 === unknownTransferSha256) {
      if (
        verifiedSha256 === unknownTransferSha256 ||
        !isSha256Hex(verifiedSha256)
      ) {
        throw new Error("Whole-file hash does not match the offer.");
      }
      file.sha256 = verifiedSha256;
    } else if (verifiedSha256 !== file.sha256) {
      throw new Error("Whole-file hash does not match the offer.");
    }
    if (file.finalizingPath) {
      file.destinationPath = file.finalizingPath;
      delete file.finalizingPath;
    }
    file.status = "completed";
    this.markTiming(
      transferId,
      fileId,
      file,
      transferTimingStage.publishFinalization,
      true,
    );
    this.markTiming(
      transferId,
      fileId,
      file,
      transferTimingStage.durableCompletion,
      true,
    );
    delete file.errorCode;
    this.deriveBatchStatus(batch);
    await this.persist(batch, [file]);
  }

  async beginVerification(
    transferId: string,
    fileId: string,
    confirmedOffset: number,
  ): Promise<void> {
    const { batch, file } = this.findFile(transferId, fileId);
    if (file.status !== "active") {
      throw new Error("Only an active file can begin verification.");
    }
    if (confirmedOffset !== file.size || confirmedOffset < file.confirmedOffset) {
      throw new RangeError(
        "Verification can begin only after every byte is confirmed.",
      );
    }
    file.confirmedOffset = confirmedOffset;
    file.status = "verifying";
    this.markTiming(
      transferId,
      fileId,
      file,
      transferTimingStage.receiverVerification,
      false,
    );
    this.deriveBatchStatus(batch);
    await this.persist(batch, [file]);
  }

  /**
   * `verifiedSha256` fills in a digest the offer left unknown, so a restart
   * between linking the file and completing it still knows what was received.
   */
  async beginFinalization(
    transferId: string,
    fileId: string,
    destinationPath: string,
    verifiedSha256?: string,
  ): Promise<void> {
    if (!destinationPath) throw new Error("Final destination cannot be empty.");
    const { batch, file } = this.findFile(transferId, fileId);
    if (file.status !== "verifying" && file.status !== "finalizing") {
      throw new Error("Only a verifying file can begin finalization.");
    }
    file.status = "finalizing";
    this.markTiming(
      transferId,
      fileId,
      file,
      transferTimingStage.receiverVerification,
      true,
    );
    this.markTiming(
      transferId,
      fileId,
      file,
      transferTimingStage.publishFinalization,
      false,
    );
    file.finalizingPath = destinationPath;
    if (
      file.sha256 === unknownTransferSha256 &&
      isSha256Hex(verifiedSha256)
    ) {
      file.sha256 = verifiedSha256;
    }
    this.deriveBatchStatus(batch);
    await this.persist(batch, [file]);
  }

  async markStage(
    transferId: string,
    fileId: string,
    stage: string,
    end = false,
  ): Promise<void> {
    this.noteStage(transferId, fileId, stage, end);
    await this.persist(this.findBatch(transferId), []);
  }

  /**
   * Marks a timing stage that the next save carries. Timings only describe a
   * transfer, so they are not worth rewriting the history for on their own.
   */
  noteStage(
    transferId: string,
    fileId: string,
    stage: string,
    end = false,
  ): void {
    const { batch, file } = this.findFile(transferId, fileId);
    this.markTiming(transferId, fileId, file, stage, end);
    this.touch(batch);
    this.forgetSaved(batch, [file]);
  }

  async fail(
    transferId: string,
    fileId: string,
    errorCode: string,
  ): Promise<void> {
    const { batch, file } = this.findFile(transferId, fileId);
    if (isTerminalFile(file.status)) return;
    file.status = "failed";
    file.errorCode = errorCode;
    delete file.finalizingPath;
    this.deriveBatchStatus(batch);
    await this.persist(batch, [file]);
  }

  async pause(transferId: string, fileId?: string): Promise<void> {
    const batch = this.findBatch(transferId);
    if (fileId) {
      const file = this.findFile(transferId, fileId).file;
      if (file.status === "queued" || file.status === "active") {
        file.status = "paused";
      }
      this.deriveBatchStatus(batch);
    } else {
      for (const file of batch.files) {
        if (file.status === "queued" || file.status === "active") {
          file.status = "paused";
        }
      }
      batch.status = "paused";
      this.touch(batch);
    }
    await this.persist(batch);
  }

  async resume(transferId: string, fileId?: string): Promise<void> {
    const batch = this.findBatch(transferId);
    const files = fileId
      ? [this.findFile(transferId, fileId).file]
      : batch.files;
    for (const file of files) {
      if (file.status === "paused") file.status = "queued";
    }
    this.deriveBatchStatus(batch);
    await this.persist(batch);
  }

  async cancel(transferId: string, fileId?: string): Promise<void> {
    const batch = this.findBatch(transferId);
    const files = fileId
      ? [this.findFile(transferId, fileId).file]
      : batch.files;
    for (const file of files) {
      if (!isTerminalFile(file.status)) {
        file.status = "cancelled";
        delete file.errorCode;
      }
    }
    this.deriveBatchStatus(batch);
    await this.persist(batch);
  }

  async retry(transferId: string, fileId?: string): Promise<void> {
    const batch = this.findBatch(transferId);
    const files = fileId
      ? [this.findFile(transferId, fileId).file]
      : batch.files;
    for (const file of files) {
      if (file.status === "failed" || file.status === "cancelled") {
        const timing = file.timing ?? this.newTiming();
        const attempt = (timing.attempts.at(-1)?.attempt ?? -1) + 1;
        file.status = "queued";
        file.confirmedOffset = 0;
        file.timing = {
          ...timing,
          attempts: [...timing.attempts, { attempt, stages: {} }].slice(-4),
        };
        delete file.errorCode;
        delete file.finalizingPath;
        if (file.destinationPath) {
          await unlink(
            partialPathFor(file.destinationPath, file.fileId),
          ).catch(() => undefined);
        }
      }
    }
    this.deriveBatchStatus(batch);
    await this.persist(batch);
  }

  async setDestinationPath(
    transferId: string,
    fileId: string,
    destinationPath: string,
  ): Promise<void> {
    if (!destinationPath) throw new Error("Destination path cannot be empty.");
    const { batch, file } = this.findFile(transferId, fileId);
    file.destinationPath = destinationPath;
    this.touch(batch);
    await this.persist(batch, [file]);
  }

  async expire(): Promise<void> {
    const now = this.now();
    let saved: Promise<void> | undefined;
    for (const batch of this.state.batches) {
      if (!isTerminalBatch(batch.status) && batch.expiresAtMs <= now) {
        batch.status = "expired";
        for (const file of batch.files) {
          if (!isTerminalFile(file.status)) {
            file.status = "failed";
            file.errorCode = "transfer_expired";
          }
        }
        batch.updatedAtMs = now;
        saved = this.persist(batch);
      }
    }
    await saved;
  }

  private async recoverInterrupted(): Promise<void> {
    let saved: Promise<void> | undefined;
    for (const batch of this.state.batches) {
      if (isTerminalBatch(batch.status)) continue;
      let batchChanged = false;
      for (const file of batch.files) {
        if (file.status === "finalizing") {
          const partialPath = file.destinationPath
            ? partialPathFor(file.destinationPath, file.fileId)
            : undefined;
          if (
            partialPath &&
            file.finalizingPath &&
            await pathsShareInode(partialPath, file.finalizingPath)
          ) {
            const finalizedPath = file.finalizingPath;
            file.destinationPath = finalizedPath;
            delete file.finalizingPath;
            delete file.errorCode;
            file.status = "completed";
            this.deriveBatchStatus(batch);
            await this.persist(batch);
            await unlink(partialPath).catch(() => undefined);
          } else {
            if (partialPath) {
              await unlink(partialPath).catch(() => undefined);
            }
            delete file.finalizingPath;
            file.status = "failed";
            file.errorCode = "finalization_interrupted";
            batchChanged = true;
          }
        } else if (
          file.status === "verifying" ||
          (file.status === "active" &&
            file.size > 0 &&
            file.confirmedOffset === file.size)
        ) {
          if (file.destinationPath) {
            await unlink(
              partialPathFor(file.destinationPath, file.fileId),
            ).catch(() => undefined);
          }
          file.status = "failed";
          file.errorCode = "verification_interrupted";
          batchChanged = true;
        } else if (file.status === "active") {
          file.status = "queued";
          batchChanged = true;
        }
      }
      if (batchChanged) {
        this.deriveBatchStatus(batch);
        saved = this.persist(batch);
        // The await below reports a failure; this keeps one that lands during
        // a later batch's file work from counting as unhandled.
        saved.catch(() => undefined);
      }
    }
    await saved;
  }

  private deriveBatchStatus(batch: TransferBatchRecord): void {
    if (batch.files.every((file) => file.status === "completed")) {
      batch.status = "completed";
    } else if (batch.files.every((file) => file.status === "cancelled")) {
      batch.status = "cancelled";
    } else if (batch.files.every((file) => isTerminalFile(file.status))) {
      batch.status = "completed_with_issues";
    } else if (
      batch.files.some(
        (file) =>
          file.status === "active" ||
          file.status === "verifying" ||
          file.status === "finalizing",
      )
    ) {
      batch.status = "active";
    } else if (
      batch.files.some((file) => file.status === "queued")
    ) {
      batch.status = "queued";
    } else {
      batch.status = "paused";
    }
    this.touch(batch);
  }

  private touch(batch: TransferBatchRecord): void {
    const timestamp = this.now();
    batch.updatedAtMs = timestamp;
    batch.expiresAtMs = timestamp + sevenDaysMs;
  }

  private findBatch(transferId: string): TransferBatchRecord {
    const batch = this.state.batches.find(
      (candidate) => candidate.transferId === transferId,
    );
    if (!batch) throw new Error(`Unknown transfer: ${transferId}`);
    return batch;
  }

  private findFile(
    transferId: string,
    fileId: string,
  ): { batch: TransferBatchRecord; file: TransferFileRecord } {
    const batch = this.findBatch(transferId);
    const file = batch.files.find((candidate) => candidate.fileId === fileId);
    if (!file) throw new Error(`Unknown file: ${fileId}`);
    return { batch, file };
  }

  /**
   * Resolves once a save that includes this change is done. Changes made while
   * another save is running share the next one.
   */
  private persist(
    batch: TransferBatchRecord,
    files: readonly TransferFileRecord[] = batch.files,
  ): Promise<void> {
    this.forgetSaved(batch, files);
    for (const wake of [...this.changeWaiters]) wake();
    if (!this.pendingSave) {
      const save = this.persistTail.then(() => {
        this.pendingSave = undefined;
        return this.storage.save(this.savedSnapshot());
      });
      this.pendingSave = save;
      this.persistTail = save.catch(() => undefined);
    }
    return this.pendingSave;
  }

  private forgetSaved(
    batch: TransferBatchRecord,
    files: readonly TransferFileRecord[],
  ): void {
    this.savedBatches.delete(batch);
    for (const file of files) this.savedFiles.delete(file);
  }

  /** The state as saved: only what changed since the last save is copied. */
  private savedSnapshot(): TransferQueueSnapshot {
    return {
      ...this.state,
      batches: this.state.batches.map((batch) => {
        let saved = this.savedBatches.get(batch);
        if (!saved) {
          saved = {
            ...batch,
            files: batch.files.map((file) => {
              let copy = this.savedFiles.get(file);
              if (!copy) {
                copy = { ...file };
                this.savedFiles.set(file, copy);
              }
              return copy;
            }),
          };
          this.savedBatches.set(batch, saved);
        }
        return saved;
      }),
    };
  }

  private newTiming(): TransferTimingSummary {
    return { v: 1, wallAnchorMs: this.now(), attempts: [] };
  }

  private markTiming(
    transferId: string,
    fileId: string,
    file: TransferFileRecord,
    stage: string,
    end: boolean,
  ): void {
    // Copies of a file share its timing, so a new mark replaces it instead of
    // editing it.
    const timing = file.timing ?? this.newTiming();
    const attempt = timing.attempts.at(-1) ?? { attempt: 0, stages: {} };
    const now = this.monotonicNow();
    const key = `${transferId}:${fileId}`;
    const anchor = this.monotonicAnchors.get(key) ?? now;
    this.monotonicAnchors.set(key, anchor);
    const elapsed = Math.max(0, Math.round(now - anchor));
    const current = attempt.stages[stage];
    const startMs = current?.startMs ?? elapsed;
    const span = {
      startMs,
      ...(end
        ? { endMs: Math.max(startMs, elapsed) }
        : current?.endMs === undefined
        ? {}
        : { endMs: current.endMs }),
    };
    file.timing = {
      ...timing,
      attempts: [
        ...timing.attempts.slice(0, -1),
        { ...attempt, stages: { ...attempt.stages, [stage]: span } },
      ].slice(-4),
    };
  }
}

function offersMatch(known: TransferOffer, offered: TransferOffer): boolean {
  // The phone keeps offering the placeholder until it hears that a file is
  // complete, by which time the queue may already hold the real digest.
  const undecided = new Set(
    offered.files
      .filter((file) => file.sha256 === unknownTransferSha256)
      .map((file) => file.fileId),
  );
  const normalize = (offer: TransferOffer) => ({
    transferId: offer.transferId,
    origin: offer.origin,
    direction: offer.direction,
    files: [...offer.files]
      .map(({ senderTiming: _senderTiming, ...file }) =>
        undecided.has(file.fileId)
          ? { ...file, sha256: unknownTransferSha256 }
          : file,
      )
      .sort((a, b) => a.fileId.localeCompare(b.fileId)),
  });
  return JSON.stringify(normalize(known)) === JSON.stringify(normalize(offered));
}

export class JsonTransferQueueStorage implements TransferQueueStorage {
  // A save rewrites the file, but only re-serializes what changed.
  private readonly text = new WeakMap<object, string>();

  constructor(private readonly path: string) {}

  async load(): Promise<TransferQueueSnapshot | undefined> {
    try {
      return JSON.parse(
        await readFile(this.path, "utf8"),
      ) as TransferQueueSnapshot;
    } catch (error) {
      if (isMissing(error)) return undefined;
      throw error;
    }
  }

  async save(snapshot: TransferQueueSnapshot): Promise<void> {
    const text = `${this.serialize(snapshot)}\n`;
    const temporaryPath = `${this.path}.${crypto.randomUUID()}.tmp`;
    try {
      await writeFile(temporaryPath, text, { mode: 0o600 });
    } catch (error) {
      if (!isMissing(error)) throw error;
      await mkdir(dirname(this.path), { recursive: true });
      await writeFile(temporaryPath, text, { mode: 0o600 });
    }
    await rename(temporaryPath, this.path);
  }

  /** The same text as `JSON.stringify(snapshot, null, 2)`. */
  private serialize(snapshot: TransferQueueSnapshot): string {
    return withItems(
      snapshot,
      "batches",
      snapshot.batches.map((batch) =>
        this.cached(batch, () =>
          withItems(
            batch,
            "files",
            batch.files.map((file) =>
              this.cached(file, () => JSON.stringify(file, null, 2)),
            ),
          ),
        ),
      ),
    );
  }

  /** The text of one array item, indented to sit two levels down. */
  private cached(value: object, serialize: () => string): string {
    let text = this.text.get(value);
    if (text === undefined) {
      text = serialize().replaceAll("\n", "\n    ");
      this.text.set(value, text);
    }
    return text;
  }
}

/** Pretty JSON of `value`, with `items` as the text of its `key` array. */
function withItems(value: object, key: string, items: string[]): string {
  const text = JSON.stringify({ ...value, [key]: [] }, null, 2);
  if (items.length === 0) return text;
  // Only a top-level key follows a newline and exactly two spaces: JSON
  // escapes newlines inside strings.
  return text.replace(
    `\n  "${key}": []`,
    () => `\n  "${key}": [\n    ${items.join(",\n    ")}\n  ]`,
  );
}

function isMissing(error: unknown): boolean {
  return (
    error !== null &&
    typeof error === "object" &&
    "code" in error &&
    error.code === "ENOENT"
  );
}

function defaultId(prefix: string): string {
  return `${prefix}_${crypto.randomUUID().replaceAll("-", "")}`;
}

function isTerminalFile(status: TransferFileStatus): boolean {
  return (
    status === "completed" ||
    status === "failed" ||
    status === "cancelled"
  );
}

function isTerminalBatch(status: TransferBatchStatus): boolean {
  return (
    status === "completed" ||
    status === "completed_with_issues" ||
    status === "cancelled" ||
    status === "expired"
  );
}

async function pathsShareInode(left: string, right: string): Promise<boolean> {
  try {
    const [leftStat, rightStat] = await Promise.all([stat(left), stat(right)]);
    return leftStat.dev === rightStat.dev && leftStat.ino === rightStat.ino;
  } catch {
    return false;
  }
}

function assertSnapshot(snapshot: TransferQueueSnapshot): void {
  if (
    snapshot.v !== 1 ||
    !Array.isArray(snapshot.batches)
  ) {
    throw new Error("Invalid transfer queue snapshot.");
  }
  snapshot.batches.forEach(assertBatch);
}

function assertBatch(batch: TransferBatchRecord): void {
  if (
    batch.files.length === 0 ||
    new Set(batch.files.map((file) => file.fileId)).size !==
      batch.files.length
  ) {
    throw new Error("Invalid transfer batch.");
  }
  for (const file of batch.files) {
    if (
      !Number.isSafeInteger(file.size) ||
      file.size < 0 ||
      !Number.isSafeInteger(file.confirmedOffset) ||
      file.confirmedOffset < 0 ||
      file.confirmedOffset > file.size
      || (file.maxChunkBytes !== undefined &&
        (!Number.isSafeInteger(file.maxChunkBytes) || file.maxChunkBytes <= 0))
    ) {
      throw new Error("Invalid transfer file progress.");
    }
    if (file.timing !== undefined && !isTiming(file.timing)) {
      throw new Error("Invalid transfer timing summary.");
    }
  }
}

function isTiming(value: TransferTimingSummary): boolean {
  return value.v === 1 && Number.isSafeInteger(value.wallAnchorMs) &&
    Array.isArray(value.attempts) && value.attempts.length <= 4 &&
    value.attempts.every((attempt) => Number.isSafeInteger(attempt.attempt) &&
      Object.values(attempt.stages).every((span) =>
        Number.isFinite(span.startMs) &&
        (span.endMs === undefined || span.endMs >= span.startMs)));
}
