import { open } from "node:fs/promises";

const readBytes = 1024 * 1024;

/**
 * SHA-256 of what a file holds now, read back to its end. `expectedBytes` only
 * sizes the buffer. `Bun.file().stream()` hands out small pieces, which made
 * the read-back of a large file several times slower than the hashing.
 */
export async function hashFile(
  path: string,
  expectedBytes: number,
): Promise<string> {
  const hasher = new Bun.CryptoHasher("sha256");
  const buffer = new Uint8Array(
    Math.max(1, Math.min(readBytes, expectedBytes)),
  );
  const file = await open(path, "r");
  try {
    for (let offset = 0; ; ) {
      const { bytesRead } = await file.read(buffer, 0, buffer.length, offset);
      if (bytesRead === 0) return hasher.digest("hex");
      hasher.update(buffer.subarray(0, bytesRead));
      offset += bytesRead;
    }
  } finally {
    await file.close();
  }
}
