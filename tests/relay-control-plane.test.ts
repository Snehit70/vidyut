import { afterEach, describe, expect, test } from "bun:test";
import { chmod, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { connectDevice } from "../src/relay/client";
import {
  loadOrCreateRelayConfig,
  writeRelayConfig,
  type RelayConfig,
} from "../src/relay/config";
import { getLanIPv4Addresses } from "../src/relay/network";
import { createRelay, type RelayHandle } from "../src/relay/relay";
import { ClipboardPause, withPause } from "../src/relay/clipboard-pause";
import { encryptPayload } from "../src/shared/crypto";

const secret = "pairing-secret-CONTROL-PLANE-xyz";
const pairingHost = "10.0.0.4";

function lanClientHost(): string {
  const host = getLanIPv4Addresses()[0];
  if (!host) {
    throw new Error(
      "need a non-loopback IPv4 to prove LAN 404 and secret-free /health",
    );
  }
  return host;
}

let relay: RelayHandle | undefined;

afterEach(async () => {
  await relay?.stop();
  relay = undefined;
});

async function startRelay(
  options: Partial<Parameters<typeof createRelay>[0]> = {},
): Promise<RelayHandle> {
  relay = await createRelay({
    hostname: "0.0.0.0",
    port: 0,
    pairingSecret: { value: secret },
    maxPayloadBytes: 1024 * 1024,
    pairingHost,
    relayName: "framework",
    ...options,
  });
  return relay;
}

function httpUrl(handle: RelayHandle, host: string, path: string): string {
  const url = new URL(handle.url.replace("ws://", "http://"));
  return `http://${host}:${url.port}${path}`;
}

async function fetchPath(
  handle: RelayHandle,
  host: string,
  path: string,
  init?: RequestInit,
): Promise<Response> {
  return fetch(httpUrl(handle, host, path), init);
}

describe("relay loopback control plane", () => {
  test("loopback GET /control/v1/state is 200 and includes the pairing secret", async () => {
    const handle = await startRelay({
      clipboardHealth: () => ({
        enabled: true,
        status: "healthy",
        watcher: "wl-paste --watch",
      }),
    });
    const phone = await connectDevice({
      url: handle.url.replace("0.0.0.0", "127.0.0.1"),
      pairingSecret: secret,
      deviceId: "phone",
    });
    const frame = await encryptPayload(
      { type: "text", mime: "text/plain", origin: "phone", ts: Date.now() },
      new TextEncoder().encode("hello"),
      secret,
    );
    await phone.publish(frame);

    const response = await fetchPath(handle, "127.0.0.1", "/control/v1/state");
    expect(response.status).toBe(200);
    const state = (await response.json()) as Record<string, unknown>;
    expect(state.relayName).toBe("framework");
    expect(state.host).toBe(pairingHost);
    expect(state.port).toBe(Number(new URL(handle.url.replace("ws://", "http://")).port));
    expect(state.pairingSecret).toBe(secret);
    expect(state.manual).toBe(
      `host=${pairingHost} port=${state.port} secret=${secret}`,
    );
    expect(state.syncState).toBe("ready");
    expect(state.clipboard).toEqual({
      enabled: true,
      status: "healthy",
      watcher: "wl-paste --watch",
    });
    expect(state.authenticatedDeviceCount).toBe(1);
    expect(state.pool).toEqual({
      type: "text",
      mime: "text/plain",
      bytes: expect.any(Number),
      origin: "phone",
      ageSeconds: expect.any(Number),
    });
    expect(JSON.stringify(state.pool)).not.toContain(frame.payload);
    phone.close();
  });

  test("a non-loopback client gets 404 and the body has no pairing secret", async () => {
    const handle = await startRelay();
    const loopback = await fetchPath(handle, "127.0.0.1", "/control/v1/state");
    expect(loopback.status).toBe(200);
    expect(JSON.stringify(await loopback.json())).toContain(secret);

    const remote = await fetchPath(handle, lanClientHost(), "/control/v1/state");
    expect(remote.status).toBe(404);
    const body = await remote.text();
    expect(body).not.toContain(secret);
  });

  test("GET / and GET /ui/ are branded HTML on loopback and 404 off loopback", async () => {
    const handle = await startRelay();
    for (const path of ["/", "/ui/", "/ui"]) {
      const local = await fetchPath(handle, "127.0.0.1", path);
      expect(local.status).toBe(200);
      expect(local.headers.get("content-type")).toMatch(/text\/html/);
      const html = await local.text();
      expect(html).toContain("Vidyut");
      expect(html).toContain(secret);
      expect(html).toContain("/control/v1/qr.svg");
      expect(html).toContain('font-family: "Manrope"');
      expect(html).toContain("#C83861");
      expect(html).toContain("#FDF0F4");
      expect(html).toContain("Ready");
      expect(html).toContain("Sync needs attention");
      expect(html).toContain("Relay down");
      expect(html).toContain("Send files");
      expect(html).toContain("Transfer history");
      expect(html).toContain("Laptop setup status");
      expect(html).toContain("Rotate pairing secret");
      expect(html).toContain("Every phone must scan");
      expect(html).toContain("Closing this window does not stop the Relay");
      expect(html).toContain("Open releases");
      expect(html).toContain("https://github.com/Snehit70/vidyut/releases");
      expect(html).toContain("dnf or apt");
      expect(html).toContain("open_releases");
      expect(html).toContain("Start relay");
      expect(html).toContain("Stop relay");
      expect(html).toContain('id="start-relay"');
      expect(html).toContain('id="stop-relay"');
      expect(html).toContain('invoke("start_relay")');
      expect(html).toContain('invoke("stop_relay")');
      expect(html).toContain("pick_and_send_files");
      expect(html).not.toContain("Plus Jakarta Sans");
      expect(html).not.toMatch(/fonts\.googleapis|fonts\.gstatic/);
      expect(html).not.toMatch(/Recent activity|Activity timeline/);
    }

    const stillUp = await fetchPath(handle, "127.0.0.1", "/health");
    expect(stillUp.status).toBe(200);

    for (const path of ["/", "/ui/", "/control/v1/qr.svg"]) {
      const remote = await fetchPath(handle, lanClientHost(), path);
      expect(remote.status).toBe(404);
      expect(await remote.text()).not.toContain(secret);
    }
  });

  test("GET /control/v1/qr.svg is a pairing QR, not ascii from qrcode-terminal", async () => {
    const handle = await startRelay();
    const response = await fetchPath(handle, "127.0.0.1", "/control/v1/qr.svg");
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toMatch(/image\/svg\+xml/);
    const svg = await response.text();
    expect(svg).toContain("<svg");
    expect(svg).not.toMatch(/[\u2580\u2584\u2588]/);
  });

  test("loopback and LAN /health stay 200 and never include the pairing secret", async () => {
    const handle = await startRelay();
    for (const host of ["127.0.0.1", lanClientHost()]) {
      const response = await fetchPath(handle, host, "/health");
      expect(response.status).toBe(200);
      const health = await response.json();
      expect(JSON.stringify(health)).not.toContain(secret);
      expect(health).not.toHaveProperty("pairingSecret");
    }
  });

  test("LAN /health says only whether the relay is up", async () => {
    const handle = await startRelay();
    const response = await fetchPath(handle, lanClientHost(), "/health");
    expect(await response.json()).toEqual({ status: "ok" });
    const local = await (await fetchPath(handle, "127.0.0.1", "/health")).json();
    expect(local).toHaveProperty("devices");
    expect(local).toHaveProperty("pool");
  });

  test("POST /control/v1/rotate-secret persists a new secret and rejects the old one", async () => {
    const dir = await mkdtemp(join(tmpdir(), "vidyut-rotate-"));
    const path = join(dir, "relay.json");
    const config: RelayConfig = {
      pairingSecret: secret,
      port: 17321,
      maxPayloadBytes: 1024,
      deviceId: "laptop",
      logLevel: "info",
      transferDestination: join(dir, "Downloads"),
      maxTransferFileBytes: 1024,
      sharedFolders: [],
    };
    await writeRelayConfig(path, config);
    const pairingSecret = { value: secret };

    const handle = await startRelay({
      pairingSecret,
      persistPairingSecret: async (next) => {
        config.pairingSecret = next;
        await writeRelayConfig(path, config);
      },
    });

    const response = await fetchPath(
      handle,
      "127.0.0.1",
      "/control/v1/rotate-secret",
      { method: "POST" },
    );
    expect(response.status).toBe(200);
    const state = (await response.json()) as { pairingSecret: string };
    expect(state.pairingSecret).not.toBe(secret);
    expect(state.pairingSecret.length).toBeGreaterThan(30);
    expect(pairingSecret.value).toBe(state.pairingSecret);

    const stored = JSON.parse(await readFile(path, "utf8")) as RelayConfig;
    expect(stored.pairingSecret).toBe(state.pairingSecret);
    expect((await stat(path)).mode & 0o777).toBe(0o600);
    expect((await loadOrCreateRelayConfig(path)).pairingSecret).toBe(
      state.pairingSecret,
    );

    const health = await fetchPath(handle, "127.0.0.1", "/health");
    expect(health.status).toBe(200);

    await expect(
      connectDevice({
        url: handle.url.replace("0.0.0.0", "127.0.0.1"),
        pairingSecret: secret,
        deviceId: "phone",
      }),
    ).rejects.toThrow(/auth_failed/);

    const phone = await connectDevice({
      url: handle.url.replace("0.0.0.0", "127.0.0.1"),
      pairingSecret: state.pairingSecret,
      deviceId: "phone",
    });
    phone.close();
    await rm(dir, { recursive: true, force: true });
  });

  test("GET /control/v1/transfers returns stored history on loopback only", async () => {
    const snapshot = {
      v: 1 as const,
      batches: [
        {
          transferId: "transfer_loopback_1",
          batchId: "batch_1",
          origin: "laptop",
          direction: "laptop_to_phone" as const,
          createdAtMs: 1,
          updatedAtMs: 1,
          expiresAtMs: 2,
          status: "completed" as const,
          files: [],
        },
      ],
    };
    const handle = await startRelay({
      transferSnapshot: () => snapshot,
    });
    const local = await fetchPath(handle, "127.0.0.1", "/control/v1/transfers");
    expect(local.status).toBe(200);
    await expect(local.json()).resolves.toEqual(snapshot);

    const remote = await fetchPath(handle, lanClientHost(), "/control/v1/transfers");
    expect(remote.status).toBe(404);
    expect(await remote.text()).not.toContain(secret);
  });

  test("GET /control/v1/transfers answers 304 until the history changes", async () => {
    let snapshot = { v: 1, batches: [{ transferId: "a" }] };
    const handle = await startRelay({ transferSnapshot: () => snapshot });
    const first = await fetchPath(handle, "127.0.0.1", "/control/v1/transfers");
    const etag = first.headers.get("etag") ?? "";
    expect(etag).not.toBe("");
    const again = () =>
      fetchPath(handle, "127.0.0.1", "/control/v1/transfers", {
        headers: { "if-none-match": etag },
      });
    const same = await again();
    expect(same.status).toBe(304);
    expect(await same.text()).toBe("");

    snapshot = { v: 1, batches: [{ transferId: "a" }, { transferId: "b" }] };
    const changed = await again();
    expect(changed.status).toBe(200);
    await expect(changed.json()).resolves.toEqual(snapshot);
  });

  test("GET /control/v1/state?seen= is held until the state moves", async () => {
    const handle = await startRelay();
    const read = async (seen: string) =>
      (await (await fetchPath(handle, "127.0.0.1", `/control/v1/state?seen=${seen}`)).json()) as {
        stateKey: string;
        authenticatedDeviceCount: number;
      };
    // A key that is already out of date is answered at once.
    const { stateKey } = await read("stale");

    let answered = false;
    const held = read(stateKey).then((state) => {
      answered = true;
      return state;
    });
    await Bun.sleep(100);
    expect(answered).toBe(false);

    const phone = await connectDevice({
      url: handle.url.replace("0.0.0.0", "127.0.0.1"),
      pairingSecret: secret,
      deviceId: "phone",
    });
    const connected = await held;
    expect(connected.authenticatedDeviceCount).toBe(1);

    const next = read(connected.stateKey);
    phone.close();
    expect((await next).authenticatedDeviceCount).toBe(0);
  });

  test("the pairing address follows the laptop to another network", async () => {
    let host = "192.168.1.5";
    const handle = await startRelay({ pairingHost: () => host });
    const read = async () =>
      (await (await fetchPath(handle, "127.0.0.1", "/control/v1/state")).json()) as { host: string; manual: string };
    expect((await read()).host).toBe("192.168.1.5");
    host = "10.0.0.7";
    expect((await read()).manual).toContain("host=10.0.0.7 ");
  });

  test("the setup firewall row asks about the port this relay listens on", async () => {
    const bin = await mkdtemp(join(tmpdir(), "vidyut-firewall-"));
    const command = join(bin, "firewall-cmd");
    await writeFile(command, '#!/bin/sh\n[ "$1" = "--state" ] && echo running && exit 0\nexit 1\n');
    await chmod(command, 0o755);
    // Bun.which keeps the PATH the process started with.
    const which = Bun.which;
    Object.assign(Bun, { which: (name: string) => (name === "firewall-cmd" ? command : null) });
    try {
      const handle = await startRelay();
      const response = await fetchPath(handle, "127.0.0.1", "/control/v1/setup");
      const { rows } = (await response.json()) as { rows: Array<{ id: string; detail: string }> };
      expect(rows.find((row) => row.id === "firewall")?.detail).toContain(`${new URL(handle.url).port}/tcp`);
    } finally {
      Object.assign(Bun, { which });
      await rm(bin, { recursive: true, force: true });
    }
  });

  test("a rebound Host header gets only the liveness word from /health", async () => {
    const handle = await startRelay();
    const response = await fetchPath(handle, "127.0.0.1", "/health", {
      headers: { host: "attacker.example" },
    });
    expect(await response.json()).toEqual({ status: "ok" });
  });

  test("POST /control/v1/transfers/enqueue uses the laptop enqueue path on loopback only", async () => {
    const seen: string[][] = [];
    const handle = await startRelay({
      enqueueLaptopFiles: async (paths) => {
        seen.push(paths);
        return { transferId: "transfer_enqueued" };
      },
    });
    const local = await fetchPath(
      handle,
      "127.0.0.1",
      "/control/v1/transfers/enqueue",
      {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ paths: ["/tmp/report.pdf"] }),
      },
    );
    expect(local.status).toBe(202);
    expect(seen).toEqual([["/tmp/report.pdf"]]);

    const remote = await fetchPath(
      handle,
      lanClientHost(),
      "/control/v1/transfers/enqueue",
      {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ paths: ["/tmp/secret-should-not-leak"] }),
      },
    );
    expect(remote.status).toBe(404);
    expect(await remote.text()).not.toContain(secret);
    expect(seen).toHaveLength(1);
  });

  test("shared folders can be listed, added and removed on loopback only", async () => {
    const calls: string[] = [];
    const handle = await startRelay({
      sharedFolders: {
        list: async () => [{ path: "/home/a/Pictures", exists: true }],
        add: async (path) => {
          calls.push(`add ${path}`);
          if (path === "nope") throw new Error("That folder does not exist.");
          return [{ path, exists: true }];
        },
        remove: async (path) => {
          calls.push(`remove ${path}`);
          return [];
        },
      },
    });
    const post = (body: unknown, host = "127.0.0.1") =>
      fetchPath(handle, host, "/control/v1/shared-folders", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
      });

    const listed = await fetchPath(handle, "127.0.0.1", "/control/v1/shared-folders");
    expect(await listed.json()).toEqual({
      folders: [{ path: "/home/a/Pictures", exists: true }],
    });
    expect(await (await post({ add: "/home/a/Music" })).json()).toEqual({
      folders: [{ path: "/home/a/Music", exists: true }],
    });
    expect(await (await post({ remove: "/home/a/Music" })).json()).toEqual({ folders: [] });
    expect(calls).toEqual(["add /home/a/Music", "remove /home/a/Music"]);

    const rejected = await post({ add: "nope" });
    expect(rejected.status).toBe(400);
    expect(await rejected.json()).toMatchObject({
      code: "shared_folder_rejected",
      message: "That folder does not exist.",
    });
    for (const body of [{}, { add: "a", remove: "b" }, { add: "" }, { add: 3 }]) {
      expect((await post(body)).status).toBe(400);
    }
    const plain = await fetchPath(handle, "127.0.0.1", "/control/v1/shared-folders", {
      method: "POST",
      headers: { "content-type": "text/plain" },
      body: "{}",
    });
    expect(plain.status).toBe(415);

    const remote = await post({ add: "/etc" }, lanClientHost());
    expect(remote.status).toBe(404);
    expect(calls).toHaveLength(3);
  });

  test("POST /control/v1/clipboard/pause and resume drive the pause and report it", async () => {
    const pause = new ClipboardPause({ now: () => 1_800_000_000_000 });
    const handle = await startRelay({
      clipboardPause: pause,
      clipboardHealth: () =>
        withPause({ enabled: true, status: "healthy", watcher: "wl-paste --watch" }, pause),
    });
    const post = (path: string, body: unknown, host = "127.0.0.1") =>
      fetchPath(handle, host, path, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
      });

    const timed = await post("/control/v1/clipboard/pause", { minutes: 15 });
    expect(timed.status).toBe(200);
    expect(await timed.json()).toMatchObject({
      syncState: "sync_paused",
      clipboard: { paused: true, pausedUntil: 1_800_000_000_000 + 15 * 60_000 },
    });

    const open = await post("/control/v1/clipboard/pause", {});
    expect((await open.json()).clipboard).toEqual({
      enabled: true,
      status: "healthy",
      watcher: "wl-paste --watch",
      paused: true,
    });

    for (const minutes of [0, 1.5, 24 * 60 + 1, "15"]) {
      const bad = await post("/control/v1/clipboard/pause", { minutes });
      expect(bad.status, `minutes ${JSON.stringify(minutes)}`).toBe(400);
    }
    const plainText = await fetchPath(handle, "127.0.0.1", "/control/v1/clipboard/resume", {
      method: "POST",
      headers: { "content-type": "text/plain" },
      body: "{}",
    });
    expect(plainText.status).toBe(415);
    expect((await post("/control/v1/clipboard/resume", {}, lanClientHost())).status).toBe(404);
    expect(pause.paused).toBe(true);

    const resumed = await post("/control/v1/clipboard/resume", {});
    expect(await resumed.json()).toMatchObject({ syncState: "ready" });
    expect(pause.paused).toBe(false);
  });

  test("a degraded watcher outranks a pause in the sync state", async () => {
    const pause = new ClipboardPause({ now: Date.now });
    pause.pause();
    const handle = await startRelay({
      clipboardPause: pause,
      clipboardHealth: () => withPause({ enabled: true, status: "degraded", error: "no wl-paste" }, pause),
    });
    const state = await (await fetchPath(handle, "127.0.0.1", "/control/v1/state")).json();
    expect(state.syncState).toBe("sync_needs_attention");
    expect(state.clipboard.paused).toBe(true);
  });

  test("GET /control/v1/setup returns laptop setup status rows on loopback only", async () => {
    const handle = await startRelay();
    const local = await fetchPath(handle, "127.0.0.1", "/control/v1/setup");
    expect(local.status).toBe(200);
    const body = (await local.json()) as {
      rows: Array<{ id: string; ok: boolean }>;
    };
    const ids = body.rows.map((row) => row.id);
    expect(ids).toEqual([
      "relay_running",
      "wayland",
      "wl_clipboard",
      "imagemagick",
      "autostart",
      "firewall",
      "screen_player",
    ]);
    expect(body.rows[0]).toMatchObject({ id: "relay_running", ok: true });
    expect(JSON.stringify(body)).not.toContain(secret);

    const remote = await fetchPath(handle, lanClientHost(), "/control/v1/setup");
    expect(remote.status).toBe(404);
    expect(await remote.text()).not.toContain(secret);
  });

  test("LAN POST /control/v1/rotate-secret is 404 and does not rotate", async () => {
    const pairingSecret = { value: secret };
    let persisted: string | undefined;
    const handle = await startRelay({
      pairingSecret,
      persistPairingSecret: async (next) => {
        persisted = next;
      },
    });
    const remote = await fetchPath(
      handle,
      lanClientHost(),
      "/control/v1/rotate-secret",
      { method: "POST" },
    );
    expect(remote.status).toBe(404);
    expect(await remote.text()).not.toContain(secret);
    expect(pairingSecret.value).toBe(secret);
    expect(persisted).toBeUndefined();
  });
});

test("writeRelayConfig keeps mode 600", async () => {
  const dir = await mkdtemp(join(tmpdir(), "vidyut-config-mode-"));
  const path = join(dir, "relay.json");
  await writeFile(
    path,
    JSON.stringify({
      pairingSecret: "old",
      port: 17321,
      maxPayloadBytes: 1,
      deviceId: "laptop",
      logLevel: "info",
    }),
  );
  const config = await loadOrCreateRelayConfig(path);
  config.pairingSecret = "rotated";
  await writeRelayConfig(path, config);
  expect((await stat(path)).mode & 0o777).toBe(0o600);
  expect(JSON.parse(await readFile(path, "utf8")).pairingSecret).toBe("rotated");
  await rm(dir, { recursive: true, force: true });
});

describe("desktop shell content security policy", () => {
  test("the served shell is locked down and declares no remote origins", async () => {
    const handle = await startRelay();
    const local = await fetchPath(handle, "127.0.0.1", "/");
    const csp = local.headers.get("content-security-policy") ?? "";

    expect(csp).toContain("default-src 'none'");
    expect(csp).toContain("base-uri 'none'");
    expect(csp).toContain("frame-ancestors 'none'");
    // Inline style and script are the shell's only script/style sources.
    expect(csp).toContain("script-src 'unsafe-inline'");
    expect(csp).toContain("style-src 'unsafe-inline'");
    // Every asset is same-origin, so no wildcard or remote host is permitted.
    expect(csp).not.toMatch(/https?:/);
    expect(csp).not.toContain("*");
    expect(csp).toContain("img-src 'self' data:");
    expect(csp).toContain("font-src 'self'");
    expect(csp).toContain("connect-src 'self'");

    expect(local.headers.get("x-content-type-options")).toBe("nosniff");
    expect(local.headers.get("referrer-policy")).toBe("no-referrer");
  });
});

describe("control plane rejects browser callers from other origins", () => {
  test("a rebound Host header cannot read the pairing secret", async () => {
    const handle = await startRelay();
    const rebound = await fetchPath(handle, "127.0.0.1", "/control/v1/state", {
      headers: { host: "evil.example" },
    });
    expect(rebound.status).toBe(403);
    expect(await rebound.text()).not.toContain(secret);

    const port = new URL(handle.url.replace("ws://", "http://")).port;
    for (const host of [`127.0.0.1:${port}`, `localhost:${port}`, "localhost"]) {
      const local = await fetchPath(handle, "127.0.0.1", "/control/v1/state", {
        headers: { host },
      });
      expect(local.status).toBe(200);
    }
    const wrongPort = await fetchPath(handle, "127.0.0.1", "/control/v1/state", {
      headers: { host: "127.0.0.1:1" },
    });
    expect(wrongPort.status).toBe(403);
  });

  test("a cross-site simple POST cannot rotate the secret or enqueue files", async () => {
    const seen: string[][] = [];
    const persisted: string[] = [];
    const handle = await startRelay({
      enqueueLaptopFiles: async (paths) => {
        seen.push(paths);
        return { transferId: "transfer_enqueued" };
      },
      persistPairingSecret: async (next) => {
        persisted.push(next);
      },
    });
    const rotate = await fetchPath(handle, "127.0.0.1", "/control/v1/rotate-secret", {
      method: "POST",
      headers: { origin: "https://evil.example", "content-type": "text/plain" },
    });
    expect(rotate.status).toBe(403);

    const crossSite = await fetchPath(handle, "127.0.0.1", "/control/v1/rotate-secret", {
      method: "POST",
      headers: { "sec-fetch-site": "cross-site" },
    });
    expect(crossSite.status).toBe(403);
    expect(persisted).toEqual([]);

    const plainText = await fetchPath(
      handle,
      "127.0.0.1",
      "/control/v1/transfers/enqueue",
      {
        method: "POST",
        headers: { "content-type": "text/plain" },
        body: JSON.stringify({ paths: ["/etc/hostname"] }),
      },
    );
    expect(plainText.status).toBe(415);
    expect(seen).toEqual([]);
  });

  test("the shell's own same-origin POST still rotates the secret", async () => {
    const handle = await startRelay({ persistPairingSecret: async () => undefined });
    const port = new URL(handle.url.replace("ws://", "http://")).port;
    const rotate = await fetchPath(handle, "127.0.0.1", "/control/v1/rotate-secret", {
      method: "POST",
      headers: { origin: `http://127.0.0.1:${port}`, "sec-fetch-site": "same-origin" },
    });
    expect(rotate.status).toBe(200);
  });

  test("a WebSocket handshake from a foreign origin is refused", async () => {
    const handle = await startRelay();
    const port = Number(new URL(handle.url.replace("ws://", "http://")).port);
    const handshake = (origin?: string) =>
      rawHandshakeStatus(port, origin);
    expect(await handshake("https://evil.example")).toBe(403);
    expect(await handshake(`http://127.0.0.1:${port}`)).toBe(101);
    // The phone's dart:io client sends no Origin at all.
    expect(await handshake()).toBe(101);
  });
});

// Bun's WebSocket client does not let a test set Origin, so speak the
// handshake by hand and read only the status line.
async function rawHandshakeStatus(port: number, origin?: string): Promise<number> {
  const { connect } = await import("node:net");
  return new Promise((resolve, reject) => {
    const socket = connect(port, "127.0.0.1", () => {
      socket.write(
        [
          "GET / HTTP/1.1",
          `Host: 127.0.0.1:${port}`,
          "Upgrade: websocket",
          "Connection: Upgrade",
          "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
          "Sec-WebSocket-Version: 13",
          ...(origin ? [`Origin: ${origin}`] : []),
          "",
          "",
        ].join("\r\n"),
      );
    });
    socket.once("data", (chunk) => {
      socket.destroy();
      resolve(Number(String(chunk).split(" ")[1]));
    });
    socket.once("error", reject);
  });
}
