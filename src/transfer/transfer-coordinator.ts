import { mkdir, stat, statfs, unlink } from "node:fs/promises";
import { basename, join } from "node:path";
import type {
  TransferControlMessage,
  TransferOffer,
} from "../shared/wire";
import { isTransferOffer } from "../shared/wire";
import {
  TransferQueue,
  type EnqueueTransferFile,
  type TransferClaim,
} from "./transfer-queue";
import {
  legacyTransferChunkBytes,
  negotiateTransferChunkBytes,
} from "./transfer-chunk-policy";
import {
  ReceiverProgressSessions,
} from "./laptop-data-plane";
import { hashFile } from "./file-hash";
import { partialPathFor } from "./transfer-paths";

export interface TransferCoordinatorOptions {
  queue: TransferQueue;
  destinationDirectory: string;
  maxFileBytes: number;
  maxChunkBytes?: number;
  publishControl(message: TransferControlMessage): void;
  availableBytes?: (path: string) => Promise<number>;
  progressSessions?: ReceiverProgressSessions;
}

/** A laptop file to send, and the subfolder it lands in on the phone. */
export interface LaptopFileEntry {
  path: string;
  folder?: string;
}

const maxOfferFiles = 100;

export class TransferCoordinator {
  constructor(private readonly options: TransferCoordinatorOptions) {}

  async start(): Promise<void> {
    await mkdir(this.options.destinationDirectory, { recursive: true });
    await this.activateNext();
  }

  async handleDeviceConnected(
    deviceId: string,
    publishControl = this.options.publishControl,
  ): Promise<void> {
    const activeOffer = this.options.queue
      .snapshot()
      .batches.find(
        (batch) =>
          batch.direction === "laptop_to_phone" &&
          // A download this phone had accepted is still active when the relay
          // restarted under it. Nothing else would ever continue it.
          (batch.sourceDeviceId === undefined ||
            batch.sourceDeviceId === deviceId) &&
          batch.files.some((file) => file.status === "active"),
      );
    if (activeOffer) {
      publishControl({
        v: 1,
        kind: "transfer_offer",
        offer: this.options.queue.offer(activeOffer.transferId),
      });
      return;
    }
    await this.activateNext();
  }

  async handleDeviceDisconnected(deviceId: string): Promise<void> {
    const activeFiles = this.options.queue
      .snapshot()
      .batches.flatMap((batch) =>
        batch.files
          .filter(
            (file) =>
              batch.sourceDeviceId === deviceId &&
              file.status === "active",
          )
          .map((file) => ({ batch, file })),
      );

    for (const { batch, file } of activeFiles) {
      const cleanup = async () => {
        await this.options.queue.fail(
          batch.transferId,
          file.fileId,
          "peer_disconnected",
        );
        if (file.destinationPath) {
          await unlink(
            partialPathFor(file.destinationPath, file.fileId),
          ).catch(() => undefined);
        }
        this.options.progressSessions?.clear(batch.transferId, file.fileId);
        this.options.publishControl({
          v: 1,
          kind: "transfer_file_failed",
          transferId: batch.transferId,
          fileId: file.fileId,
          code: "peer_disconnected",
        });
      };
      const sessions = this.options.progressSessions;
      if (sessions) {
        try {
          await sessions.checkpointAnd(
            this.options.queue,
            batch.transferId,
            file.fileId,
            cleanup,
          );
        } catch {
          // The checkpoint only records how far it got. Without this a file
          // whose partial is gone stays active, and nothing after it starts.
          await sessions.runExclusive(batch.transferId, file.fileId, cleanup);
        }
      } else {
        await cleanup();
      }
    }
  }

  async enqueueLaptopFiles(paths: string[]): Promise<TransferOffer> {
    if (paths.length === 0) throw new RangeError("Select at least one file.");
    const [offer] = await this.enqueueLaptopEntries(
      paths.map((path) => ({ path })),
    );
    return offer!;
  }

  /**
   * Queues laptop files for the phone, 100 to a batch (the offer limit), with
   * the subfolder each lands in. Every file is checked before any is queued.
   */
  async enqueueLaptopEntries(
    entries: readonly LaptopFileEntry[],
  ): Promise<TransferOffer[]> {
    if (entries.length === 0) throw new RangeError("Select at least one file.");
    const files: EnqueueTransferFile[] = [];
    for (const { path, folder } of entries) {
      const info = await stat(path);
      if (!info.isFile()) {
        throw new Error(`Only regular files can be transferred: ${path}`);
      }
      if (info.size > this.options.maxFileBytes) {
        throw new Error(`File exceeds the receiving limit: ${path}`);
      }
      files.push({
        filename: basename(path),
        mime: mimeForPath(path),
        size: info.size,
        lastModifiedMs: info.mtimeMs,
        sha256: await hashFile(path, info.size),
        sourcePath: path,
        ...(folder === undefined ? {} : { folder }),
      });
    }
    const offers: TransferOffer[] = [];
    for (let start = 0; start < files.length; start += maxOfferFiles) {
      const batch = await this.options.queue.enqueue({
        direction: "laptop_to_phone",
        origin: "laptop",
        files: files.slice(start, start + maxOfferFiles),
      });
      offers.push(this.options.queue.offer(batch.transferId));
    }
    await this.activateNext();
    return offers;
  }

  async handleControl(
    message: TransferControlMessage,
    sourceDeviceId: string,
  ): Promise<void> {
    switch (message.kind) {
      case "transfer_offer":
        {
          const result = await this.acceptPhoneOffer(
            message.offer,
            sourceDeviceId,
          );
          if (result === "rejected") return;
          const activated = await this.activateNext();
          if (result === "existing") {
            this.republishPhoneProgress(
              message.offer.transferId,
              activated === undefined,
            );
          }
        }
        return;
      case "transfer_accept":
        await this.options.queue.associateSourceDevice(
          message.transferId,
          sourceDeviceId,
        );
        await this.acceptReceiverOffset(
          message.transferId,
          message.fileId,
          message.confirmedOffset,
          message.maxChunkBytes,
        );
        return;
      case "transfer_progress":
        if (this.isStaleProgress(message.transferId, message.fileId, message.confirmedOffset)) return;
        await this.options.queue.confirmProgress(
          message.transferId,
          message.fileId,
          message.confirmedOffset,
        );
        return;
      case "transfer_file_complete":
        await this.options.queue.complete(
          message.transferId,
          message.fileId,
          message.sha256,
        );
        await this.activateNext();
        return;
      case "transfer_file_failed":
        await this.options.queue.fail(
          message.transferId,
          message.fileId,
          message.code,
        );
        await this.activateNext();
        return;
      case "transfer_pause":
        try {
          await this.pauseTransfer(message.transferId, message.fileId);
        } catch {
          await this.failProgressControl(
            message.transferId,
            message.fileId,
            "checkpoint_failed",
          );
        }
        await this.activateNext();
        return;
      case "transfer_resume":
        await this.options.queue.resume(message.transferId, message.fileId);
        await this.activateNext();
        return;
      case "transfer_cancel":
        try {
          await this.cancelTransfer(message.transferId, message.fileId);
        } catch {
          await this.failProgressControl(
            message.transferId,
            message.fileId,
            "checkpoint_failed",
          );
        }
        await this.activateNext();
    }
  }

  async activateNext(): Promise<TransferClaim | undefined> {
    const claim = await this.options.queue.claimNext();
    if (!claim) return undefined;
    if (claim.batch.direction === "phone_to_laptop") {
      this.publishPhoneAccept(claim.batch.transferId, claim.file);
    } else {
      this.options.publishControl({
        v: 1,
        kind: "transfer_offer",
        offer: this.options.queue.offer(claim.batch.transferId),
      });
    }
    return claim;
  }

  private republishPhoneProgress(
    transferId: string,
    includeActive: boolean,
  ): void {
    const batch = this.options.queue.batch(transferId);
    if (!batch || batch.direction !== "phone_to_laptop") return;
    for (const file of batch.files) {
      if (file.status === "completed") {
        this.publishPhoneComplete(batch.transferId, file);
      } else if (file.status === "failed") {
        this.publishPhoneFailure(batch.transferId, file);
      } else if (
        includeActive &&
        file.status === "active" &&
        (file.size === 0 || file.confirmedOffset < file.size)
      ) {
        this.publishPhoneAccept(batch.transferId, {
          ...file,
          confirmedOffset: this.options.progressSessions?.liveAcceptedOffset(
            batch.transferId,
            file.fileId,
            file.confirmedOffset,
          ) ?? file.confirmedOffset,
        });
      }
    }
  }

  private publishPhoneAccept(
    transferId: string,
    file: { fileId: string; confirmedOffset: number },
  ): void {
    this.options.publishControl({
      v: 1,
      kind: "transfer_accept",
      transferId,
      fileId: file.fileId,
      confirmedOffset: file.confirmedOffset,
      ...(this.options.maxChunkBytes === undefined
        ? {}
        : { maxChunkBytes: this.options.maxChunkBytes }),
    });
  }

  private publishPhoneComplete(
    transferId: string,
    file: { fileId: string; sha256: string },
  ): void {
    this.options.publishControl({
      v: 1,
      kind: "transfer_file_complete",
      transferId,
      fileId: file.fileId,
      sha256: file.sha256,
    });
  }

  private publishPhoneFailure(
    transferId: string,
    file: { fileId: string; errorCode?: string },
  ): void {
    this.options.publishControl({
      v: 1,
      kind: "transfer_file_failed",
      transferId,
      fileId: file.fileId,
      code: file.errorCode ?? "transfer_failed",
    });
  }

  private async acceptPhoneOffer(
    offer: TransferOffer,
    sourceDeviceId: string,
  ): Promise<"new" | "existing" | "rejected"> {
    if (!isTransferOffer(offer)) {
      throw new Error("Invalid phone transfer offer.");
    }
    if (offer.direction !== "phone_to_laptop") {
      throw new Error("Phone may only offer phone-to-laptop transfers.");
    }
    const existingBatch = this.options.queue.batch(offer.transferId);
    const destinationPaths = new Map(
      offer.files.map((file) => [
        file.fileId,
        join(this.options.destinationDirectory, file.filename),
      ]),
    );
    if (existingBatch) {
      await this.options.queue.acceptOffer(
        offer,
        destinationPaths,
        sourceDeviceId,
      );
    } else {
      const tooLarge = offer.files.find(
        (file) => file.size > this.options.maxFileBytes,
      );
      if (tooLarge) {
        this.options.publishControl({
          v: 1,
          kind: "transfer_file_failed",
          transferId: offer.transferId,
          fileId: tooLarge.fileId,
          code: "file_too_large",
        });
        return "rejected";
      }
    }
    const availableBytes = await (
      this.options.availableBytes ?? defaultAvailableBytes
    )(this.options.destinationDirectory);
    const currentBatch = existingBatch
      ? this.options.queue.batch(offer.transferId)
      : undefined;
    const requiredBytes = currentBatch
      ? currentBatch.files.reduce((total, file) => {
          if (
            file.status === "queued" ||
            file.status === "active" ||
            file.status === "verifying" ||
            file.status === "finalizing" ||
            file.status === "paused"
          ) {
            return total + Math.max(0, file.size - file.confirmedOffset);
          }
          if (file.status === "cancelled") {
            return total + file.size;
          }
          return total;
        }, 0)
      : offer.files.reduce((total, file) => total + file.size, 0);
    if (requiredBytes > availableBytes) {
      if (currentBatch) {
        for (const file of currentBatch.files) {
          if (file.status === "completed") {
            this.publishPhoneComplete(offer.transferId, file);
            continue;
          }
          if (file.status === "failed") {
            this.publishPhoneFailure(offer.transferId, file);
            continue;
          }
          if (file.status === "cancelled") {
            continue;
          }
          await this.options.queue.fail(
            offer.transferId,
            file.fileId,
            "insufficient_storage",
          );
          this.options.publishControl({
            v: 1,
            kind: "transfer_file_failed",
            transferId: offer.transferId,
            fileId: file.fileId,
            code: "insufficient_storage",
          });
        }
      } else {
        for (const file of offer.files) {
          this.options.publishControl({
            v: 1,
            kind: "transfer_file_failed",
            transferId: offer.transferId,
            fileId: file.fileId,
            code: "insufficient_storage",
          });
        }
      }
      return "rejected";
    }
    await mkdir(this.options.destinationDirectory, { recursive: true });
    if (existingBatch) {
      for (const file of existingBatch.files) {
        if (file.status === "cancelled") {
          await this.options.queue.retry(offer.transferId, file.fileId);
        }
      }
    } else {
      await this.options.queue.acceptOffer(
        offer,
        destinationPaths,
        sourceDeviceId,
      );
    }
    return existingBatch ? "existing" : "new";
  }

  /**
   * Progress the phone sent before it heard that the file stopped, or that its
   * next download already confirmed. An error would take the phone offline.
   */
  private isStaleProgress(transferId: string, fileId: string, confirmedOffset: number): boolean {
    const file = this.options.queue.file(transferId, fileId);
    return file !== undefined && (file.status !== "active" || confirmedOffset < file.confirmedOffset);
  }

  private async acceptReceiverOffset(
    transferId: string,
    fileId: string,
    confirmedOffset: number,
    maxChunkBytes?: number,
  ): Promise<void> {
    const file = this.options.queue.file(
      transferId,
      fileId,
      "laptop_to_phone",
    );
    if (!file) {
      throw new Error("Receiver accepted an unknown laptop transfer.");
    }
    if (file.status !== "active") return; // It stopped before the phone answered.
    if (confirmedOffset < file.confirmedOffset || confirmedOffset > file.size) {
      throw new RangeError("Receiver offset is outside known progress.");
    }
    const negotiatedChunkBytes = maxChunkBytes === undefined
      ? undefined
      : negotiateTransferChunkBytes(
          maxChunkBytes,
          this.options.maxChunkBytes ?? legacyTransferChunkBytes,
        );
    if (
      confirmedOffset > file.confirmedOffset ||
      negotiatedChunkBytes !== undefined
    ) {
      await this.options.queue.confirmProgress(
        transferId,
        fileId,
        confirmedOffset,
        negotiatedChunkBytes,
      );
    }
  }

  private async pauseTransfer(
    transferId: string,
    fileId?: string,
  ): Promise<void> {
    if (fileId === undefined) {
      const fileIds = this.options.queue
        .batch(transferId)
        ?.files
        .filter((file) => file.status === "active")
        .map((file) => file.fileId) ?? [];
      for (const id of fileIds) {
        await this.pauseTransfer(transferId, id);
      }
      await this.options.queue.pause(transferId);
      return;
    }
    const sessions = this.options.progressSessions;
    if (!sessions) {
      await this.options.queue.pause(transferId, fileId);
      return;
    }
    await sessions.checkpointAnd(
      this.options.queue,
      transferId,
      fileId,
      () => this.options.queue.pause(transferId, fileId),
    );
  }

  private async cancelTransfer(
    transferId: string,
    fileId?: string,
  ): Promise<void> {
    if (fileId === undefined) {
      // A paused file, or one queued again after a pause, still has a partial
      // and a progress session to drop.
      const fileIds = this.options.queue
        .batch(transferId)
        ?.files
        .filter(
          (file) =>
            file.status === "active" ||
            ((file.status === "paused" || file.status === "queued") &&
              file.confirmedOffset > 0),
        )
        .map((file) => file.fileId) ?? [];
      for (const id of fileIds) {
        await this.cancelTransfer(transferId, id);
      }
      await this.options.queue.cancel(transferId);
      return;
    }
    const sessions = this.options.progressSessions;
    if (!sessions) {
      await this.options.queue.cancel(transferId, fileId);
      return;
    }
    const file = this.options.queue.file(transferId, fileId);
    await sessions.checkpointAnd(
      this.options.queue,
      transferId,
      fileId,
      async () => {
        await this.options.queue.cancel(transferId, fileId);
        if (file?.destinationPath) {
          await unlink(
            partialPathFor(file.destinationPath, fileId),
          ).catch(() => undefined);
        }
        sessions.clear(transferId, fileId);
      },
    );
  }

  private async failProgressControl(
    transferId: string,
    fileId: string | undefined,
    code: string,
  ): Promise<void> {
    const fileIds = fileId === undefined
      ? this.options.queue
          .batch(transferId)
          ?.files
          .filter((file) => file.status === "active")
          .map((file) => file.fileId) ?? []
      : [fileId];
    for (const id of fileIds) {
      await this.options.queue.fail(transferId, id, code);
      this.options.publishControl({
        v: 1,
        kind: "transfer_file_failed",
        transferId,
        fileId: id,
        code,
      });
    }
  }
}

function mimeForPath(path: string): string {
  const extension = path.toLowerCase().match(/\.([a-z0-9]+)$/)?.[1];
  return ({
    txt: "text/plain",
    pdf: "application/pdf",
    json: "application/json",
    csv: "text/csv",
    png: "image/png",
    jpg: "image/jpeg",
    jpeg: "image/jpeg",
    gif: "image/gif",
    webp: "image/webp",
    mp3: "audio/mpeg",
    mp4: "video/mp4",
    zip: "application/zip",
  } as Record<string, string>)[extension ?? ""] ?? "application/octet-stream";
}

async function defaultAvailableBytes(path: string): Promise<number> {
  const info = await statfs(path);
  return info.bavail * info.bsize;
}
