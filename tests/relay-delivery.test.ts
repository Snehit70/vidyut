import { afterEach, describe, expect, test } from "bun:test";
import { connect, createServer, type Socket } from "node:net";
import { createRelay, type RelayHandle } from "../src/relay/relay";
import { createAuthMessage } from "../src/shared/auth";
import { encodedPayloadBytes, type PayloadFrame, type RelayMessage } from "../src/shared/wire";
import { authenticateRawClient, connectRawWebSocket } from "./helpers/raw-ws-client";

const secret = "pairing-secret-for-tests";
const transferId = "transfer_0123456789";
const fileId = "file_0123456789abc";

let relay: RelayHandle | undefined;
const cleanups: Array<() => void> = [];

afterEach(async () => {
  for (const cleanup of cleanups.splice(0)) cleanup();
  await relay?.stop();
  relay = undefined;
});

async function startRelay(options: Partial<Parameters<typeof createRelay>[0]> = {}) {
  relay = await createRelay({
    hostname: "127.0.0.1",
    port: 0,
    pairingSecret: secret,
    maxPayloadBytes: 25 * 1024 * 1024,
    ...options,
  });
  return relay;
}

function frameOf(size: number, nonce: string, ts: number): PayloadFrame {
  return {
    v: 1,
    type: "image",
    mime: "image/png",
    origin: "laptop",
    ts,
    nonce,
    payload: Buffer.alloc(size, 7).toString("base64"),
  };
}

/** A TCP hop in front of the relay whose downstream can be stopped, like WiFi at the edge of range. */
async function slowLink(url: string) {
  const target = new URL(url);
  const upstreams: Socket[] = [];
  const server = createServer((client) => {
    const upstream = connect(Number(target.port), target.hostname);
    upstreams.push(upstream);
    client.pipe(upstream);
    upstream.on("data", (chunk) => client.write(chunk));
    client.on("error", () => upstream.destroy());
    upstream.on("error", () => client.destroy());
    upstream.on("close", () => client.destroy());
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  cleanups.push(() => {
    for (const upstream of upstreams) upstream.destroy();
    server.close();
  });
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("no port");
  return {
    url: `ws://127.0.0.1:${address.port}`,
    pause: () => upstreams.forEach((upstream) => upstream.pause()),
    resume: () => upstreams.forEach((upstream) => upstream.resume()),
  };
}

/** Holds every HMAC check until released, which is where an auth waits. */
function holdProofChecks() {
  const original = crypto.subtle.sign;
  let release = () => {};
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  let waiting = 0;
  crypto.subtle.sign = (async (...args: Parameters<typeof original>) => {
    waiting += 1;
    await gate;
    return original.apply(crypto.subtle, args);
  }) as typeof original;
  cleanups.push(() => {
    release();
    crypto.subtle.sign = original;
  });
  return { release, waiting: () => waiting };
}

async function until(condition: () => boolean, what: string) {
  const deadline = Date.now() + 8_000;
  while (!condition()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(2);
  }
}

describe("delivery to a slow device", () => {
  test("keeps control messages behind a large payload, and skips payloads it never needed", async () => {
    const handle = await startRelay();
    const link = await slowLink(handle.url);
    const received: string[] = [];
    // Not the raw client: it re-copies everything it holds on each TCP chunk.
    const phone = new WebSocket(link.url);
    phone.onmessage = async (event) => {
      const message = JSON.parse(String(event.data)) as RelayMessage;
      received.push(message.kind === "payload" ? message.frame.nonce : message.kind);
      if (message.kind === "hello") {
        phone.send(JSON.stringify(await createAuthMessage(secret, message.challenge, "phone")));
      }
    };
    await until(() => received.includes("telemetry"), "the session");
    link.pause();

    // More than Bun's 16 MiB default backlog, past which it discards sends.
    await handle.pool.publish(frameOf(20 * 1024 * 1024, "first", 1), "laptop");
    await handle.pool.publish(frameOf(20 * 1024 * 1024, "second", 2), "laptop");
    await handle.pool.publish(frameOf(16, "third", 3), "laptop");
    handle.publishTransferControl({ v: 1, kind: "transfer_pause", transferId });
    link.resume();

    await until(
      () => received.includes("third") && received.includes("transfer_pause"),
      "what was queued behind the payload",
    );
    expect(received).toContain("first");
    expect(received).not.toContain("second");
    phone.close();
  }, 20_000);
});

describe("messages that arrive while another is handled", () => {
  test("transfer control is handled and forwarded in the order it was sent", async () => {
    const order: string[] = [];
    let finishFirst = () => {};
    const first = new Promise<void>((resolve) => {
      finishFirst = resolve;
    });
    const handle = await startRelay({
      transferControl: async (message) => {
        order.push(`start ${message.kind}`);
        if (message.kind === "transfer_resume") await first;
        order.push(`end ${message.kind}`);
      },
    });
    const phone = await connectRawWebSocket(handle.url);
    await authenticateRawClient(phone, secret, "phone");
    const other = await connectRawWebSocket(handle.url);
    await authenticateRawClient(other, secret, "other");

    phone.send({ v: 1, kind: "transfer_resume", transferId, fileId });
    phone.send({ v: 1, kind: "transfer_cancel", transferId, fileId });
    await until(() => order.length > 0, "the first message");
    await Bun.sleep(30);
    finishFirst();

    const forwarded: string[] = [];
    await other.next((message) => {
      if (message.kind !== "telemetry") forwarded.push(message.kind);
      return forwarded.length === 2;
    });
    expect(order).toEqual([
      "start transfer_resume",
      "end transfer_resume",
      "start transfer_cancel",
      "end transfer_cancel",
    ]);
    expect(forwarded).toEqual(["transfer_resume", "transfer_cancel"]);
    phone.close();
    other.close();
  });

  test("a second auth cannot run beside the first and restart the sealed counters", async () => {
    let connected = 0;
    const handle = await startRelay({ deviceConnected: () => void (connected += 1) });
    const phone = await connectRawWebSocket(handle.url);
    const hello = await phone.next();
    if (hello.kind !== "hello") throw new Error("expected hello");
    const auth = {
      ...(await createAuthMessage(secret, hello.challenge, "phone")),
      clientChallenge: Buffer.alloc(24, 1).toString("base64"),
      features: ["sealed_control"],
    } as RelayMessage;
    const checks = holdProofChecks();

    phone.send(auth);
    phone.send(auth);
    await until(() => checks.waiting() > 0, "the first check");
    await Bun.sleep(30);
    expect(checks.waiting()).toBe(1);
    checks.release();
    await Bun.sleep(30);
    expect(connected).toBe(0);
  });

  test("a phone that hangs up during its proof check is not left connected", async () => {
    const events: string[] = [];
    const handle = await startRelay({
      deviceConnected: () => void events.push("connected"),
      deviceDisconnected: () => void events.push("disconnected"),
    });
    const phone = await connectRawWebSocket(handle.url);
    const hello = await phone.next();
    if (hello.kind !== "hello") throw new Error("expected hello");
    const auth = await createAuthMessage(secret, hello.challenge, "phone");
    const checks = holdProofChecks();
    phone.send(auth);
    await until(() => checks.waiting() === 1, "the check");
    phone.close();
    await Bun.sleep(50);
    checks.release();
    await Bun.sleep(50);

    expect(events).toEqual([]);
  });

  test("a payload published during the proof check still reaches the phone", async () => {
    const handle = await startRelay();
    await handle.pool.publish(frameOf(8, "old", 1), "laptop");
    const phone = await connectRawWebSocket(handle.url);
    const hello = await phone.next();
    if (hello.kind !== "hello") throw new Error("expected hello");
    const auth = await createAuthMessage(secret, hello.challenge, "phone");
    const checks = holdProofChecks();
    phone.send(auth);
    await until(() => checks.waiting() === 1, "the check");
    await handle.pool.publish(frameOf(8, "new", 2), "laptop");
    checks.release();

    const payload = await phone.next((message) => message.kind === "payload");
    expect(payload).toMatchObject({ frame: { nonce: "new" } });
    phone.close();
  });
});

test("the payload size comes from the base64 length and matches decoding it", () => {
  for (let size = 0; size < 9; size += 1) {
    const padded = Buffer.alloc(size, 0xab).toString("base64");
    for (const payload of [padded, padded.replace(/=+$/, "")]) {
      const frame = { ...frameOf(0, "n", 1), payload };
      expect(encodedPayloadBytes(frame)).toBe(size);
      expect(
        encodedPayloadBytes({ ...frame, alt: { mime: "text/html", nonce: "a", payload } }),
      ).toBe(size * 2);
    }
  }
});
