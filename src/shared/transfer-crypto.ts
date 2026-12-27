const textEncoder = new TextEncoder();
const kdfSaltPrefix = "vidyut-v1-file-transfer";
const kdfIterations = 200_000;
// One key per transfer. The bound keeps a long-running Relay from holding the
// key of every transfer it has served, and the secret each was derived from.
const keyCache = new Map<string, Promise<CryptoKey>>();
const keyCacheLimit = 8;

export interface TransferChunkMetadata {
  transferId: string;
  fileId: string;
  offset: number;
  plaintextBytes: number;
}

export interface EncryptedTransferChunk extends TransferChunkMetadata {
  nonce: string;
  ciphertext: Uint8Array;
}

/** Starts deriving a transfer's key, so its first chunk does not wait for it. */
export function prepareTransferKey(
  pairingSecret: string,
  transferId: string,
): void {
  // A failure is dropped from the cache, and the first chunk derives again.
  deriveTransferKey(pairingSecret, transferId).catch(() => undefined);
}

export async function encryptTransferChunk(
  metadata: TransferChunkMetadata,
  plaintext: Uint8Array,
  pairingSecret: string,
  nonceBytes: Uint8Array = crypto.getRandomValues(new Uint8Array(12)),
): Promise<EncryptedTransferChunk> {
  if (plaintext.byteLength !== metadata.plaintextBytes) {
    throw new RangeError("Chunk byte count does not match its metadata.");
  }
  const nonce = toBase64(nonceBytes);
  const ciphertext = await crypto.subtle.encrypt(
    {
      name: "AES-GCM",
      iv: bufferSource(nonceBytes),
      additionalData: associatedData(metadata, nonce),
    },
    await deriveTransferKey(pairingSecret, metadata.transferId),
    bufferSource(plaintext),
  );
  return {
    ...metadata,
    nonce,
    ciphertext: new Uint8Array(ciphertext),
  };
}

export async function decryptTransferChunk(
  chunk: EncryptedTransferChunk,
  pairingSecret: string,
): Promise<Uint8Array> {
  const plaintext = new Uint8Array(
    await crypto.subtle.decrypt(
      {
        name: "AES-GCM",
        iv: bufferSource(fromBase64(chunk.nonce)),
        additionalData: associatedData(chunk, chunk.nonce),
      },
      await deriveTransferKey(pairingSecret, chunk.transferId),
      bufferSource(chunk.ciphertext),
    ),
  );
  if (plaintext.byteLength !== chunk.plaintextBytes) {
    throw new Error("Decrypted chunk byte count does not match its metadata.");
  }
  return plaintext;
}

export async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", bufferSource(bytes));
  return Buffer.from(digest).toString("hex");
}

function deriveTransferKey(
  pairingSecret: string,
  transferId: string,
): Promise<CryptoKey> {
  const cacheKey = `${pairingSecret}\u0000${transferId}`;
  const cached = keyCache.get(cacheKey);
  if (cached) {
    // Re-insert so the key evicted first is the one unused for longest.
    keyCache.delete(cacheKey);
    keyCache.set(cacheKey, cached);
    return cached;
  }
  const key = (async () => {
    const baseKey = await crypto.subtle.importKey(
      "raw",
      textEncoder.encode(pairingSecret),
      "PBKDF2",
      false,
      ["deriveKey"],
    );
    return crypto.subtle.deriveKey(
      {
        name: "PBKDF2",
        salt: textEncoder.encode(`${kdfSaltPrefix}\u0000${transferId}`),
        iterations: kdfIterations,
        hash: "SHA-256",
      },
      baseKey,
      { name: "AES-GCM", length: 256 },
      false,
      ["encrypt", "decrypt"],
    );
  })();
  // A failed derivation must not poison the rest of the transfer.
  key.catch(() => {
    if (keyCache.get(cacheKey) === key) keyCache.delete(cacheKey);
  });
  keyCache.set(cacheKey, key);
  while (keyCache.size > keyCacheLimit) {
    keyCache.delete(keyCache.keys().next().value as string);
  }
  return key;
}

function associatedData(
  metadata: TransferChunkMetadata,
  nonce: string,
): BufferSource {
  return textEncoder.encode(
    JSON.stringify({
      v: 1,
      transferId: metadata.transferId,
      fileId: metadata.fileId,
      offset: metadata.offset,
      plaintextBytes: metadata.plaintextBytes,
      nonce,
    }),
  );
}

function toBase64(bytes: Uint8Array): string {
  return Buffer.from(bytes).toString("base64");
}

function fromBase64(value: string): Uint8Array {
  return new Uint8Array(Buffer.from(value, "base64"));
}

/**
 * Web Crypto reads exactly the bytes of a view, so a chunk needs no copy. Its
 * types only refuse a view that might sit on a SharedArrayBuffer.
 */
function bufferSource(bytes: Uint8Array): BufferSource {
  return bytes as Uint8Array<ArrayBuffer>;
}
