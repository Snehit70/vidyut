import { createHmac, timingSafeEqual } from "node:crypto";

const authWindowMs = 5 * 60 * 1000;

export interface TransferHttpAuthHeaders {
  date: string;
  authorization: string;
}

export async function createTransferHttpAuth({
  pairingSecret,
  method,
  pathAndQuery,
  date = Date.now(),
}: {
  pairingSecret: string;
  method: string;
  pathAndQuery: string;
  date?: number;
}): Promise<TransferHttpAuthHeaders> {
  const dateValue = String(date);
  const signature = sign(
    pairingSecret,
    canonicalRequest(method, pathAndQuery, dateValue),
  );
  return {
    date: dateValue,
    authorization: `Vidyut ${signature}`,
  };
}

export async function verifyTransferHttpAuth({
  request,
  pairingSecret,
  now = Date.now(),
}: {
  request: Request;
  pairingSecret: string;
  now?: number;
}): Promise<boolean> {
  const rawDate = request.headers.get("x-vidyut-date");
  const authorization = request.headers.get("authorization");
  if (!rawDate || !authorization?.startsWith("Vidyut ")) return false;

  const date = Number(rawDate);
  if (!Number.isSafeInteger(date) || Math.abs(now - date) > authWindowMs) {
    return false;
  }

  const url = new URL(request.url);
  const expected = sign(
    pairingSecret,
    canonicalRequest(
      request.method,
      `${url.pathname}${url.search}`,
      rawDate,
    ),
  );
  return safeEqual(expected, authorization.slice("Vidyut ".length));
}

function canonicalRequest(
  method: string,
  pathAndQuery: string,
  date: string,
): string {
  return `${method.toUpperCase()}\n${pathAndQuery}\n${date}`;
}

function sign(pairingSecret: string, value: string): string {
  // createHmac accepts an empty key, which would let anyone sign a request.
  if (pairingSecret === "") throw new Error("A pairing secret is required.");
  return createHmac("sha256", pairingSecret).update(value).digest("base64url");
}

function safeEqual(left: string, right: string): boolean {
  const leftBytes = Buffer.from(left);
  const rightBytes = Buffer.from(right);
  return (
    leftBytes.byteLength === rightBytes.byteLength &&
    timingSafeEqual(leftBytes, rightBytes)
  );
}

