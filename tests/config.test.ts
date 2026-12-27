import { describe, expect, test } from "bun:test";
import { chmod, lstat, mkdtemp, readdir, readFile, rm, symlink, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { loadOrCreateRelayConfig, RelayConfigFile } from "../src/relay/config";

describe("relay config", () => {
  test("creates a persistent pairing secret on first run", async () => {
    const dir = await mkdtemp(join(tmpdir(), "vidyut-config-"));
    const path = join(dir, "relay.json");

    const first = await loadOrCreateRelayConfig(path);
    const second = await loadOrCreateRelayConfig(path);

    expect(first.pairingSecret.length).toBeGreaterThan(30);
    expect(second).toEqual(first);
    expect(first.maxTransferFileBytes).toBe(1024 * 1024 * 1024);
    expect(first.transferDestination).toEndWith("/Downloads/Vidyut");

    await rm(dir, { recursive: true, force: true });
  });

  test("overlapping changes all reach the disk, through a symlink", async () => {
    const dir = await mkdtemp(join(tmpdir(), "vidyut-config-update-"));
    const real = join(dir, "dotfiles.json");
    const path = join(dir, "relay.json");
    const config = await loadOrCreateRelayConfig(real);
    await symlink(real, path);
    const file = new RelayConfigFile(path, config);

    await Promise.all([
      file.update({ sharedFolders: ["/a"] }),
      file.update({ pairingSecret: "rotated" }),
      file.update({ sharedFolders: ["/b"] }),
    ]);

    const saved = JSON.parse(await readFile(real, "utf8"));
    expect(saved).toMatchObject({ pairingSecret: "rotated", sharedFolders: ["/b"] });
    expect(config).toEqual(saved);
    expect((await lstat(path)).isSymbolicLink()).toBe(true);
    expect((await readdir(dir)).sort()).toEqual(["dotfiles.json", "relay.json"]);
    await rm(dir, { recursive: true, force: true });
  });

  test("a change that cannot be written does not take effect", async () => {
    const dir = await mkdtemp(join(tmpdir(), "vidyut-config-readonly-"));
    const path = join(dir, "relay.json");
    const config = await loadOrCreateRelayConfig(path);
    const before = config.pairingSecret;
    const file = new RelayConfigFile(path, config);
    await chmod(dir, 0o500);
    try {
      await expect(file.update({ pairingSecret: "lost" })).rejects.toThrow();
    } finally {
      await chmod(dir, 0o700);
    }
    expect(config.pairingSecret).toBe(before);
    await file.update({ sharedFolders: [] });
    expect((await loadOrCreateRelayConfig(path)).pairingSecret).toBe(before);
    await rm(dir, { recursive: true, force: true });
  });

  test("keeps an empty shared folder list, which turns browsing off", async () => {
    const dir = await mkdtemp(join(tmpdir(), "vidyut-config-shared-"));
    const path = join(dir, "relay.json");
    const first = await loadOrCreateRelayConfig(path);
    await writeFile(path, JSON.stringify({ ...first, sharedFolders: [] }));

    expect((await loadOrCreateRelayConfig(path)).sharedFolders).toEqual([]);

    await writeFile(path, JSON.stringify({ ...first, sharedFolders: ["relative/path"] }));
    expect((await loadOrCreateRelayConfig(path)).sharedFolders).toHaveLength(6);
    await rm(dir, { recursive: true, force: true });
  });

  test("migrates an existing clipboard-only config in place", async () => {
    const dir = await mkdtemp(join(tmpdir(), "vidyut-config-migrate-"));
    const path = join(dir, "relay.json");
    await writeFile(
      path,
      JSON.stringify({
        pairingSecret: "existing-secret",
        port: 17321,
        maxPayloadBytes: 1024,
        deviceId: "laptop",
        logLevel: "info",
      }),
    );

    const config = await loadOrCreateRelayConfig(path);

    expect(config.pairingSecret).toBe("existing-secret");
    expect(config.maxTransferFileBytes).toBe(1024 * 1024 * 1024);
    expect(config.sharedFolders.map((folder) => folder.split("/").at(-1))).toEqual([
      "Desktop",
      "Documents",
      "Downloads",
      "Music",
      "Pictures",
      "Videos",
    ]);
    expect(
      JSON.parse(await readFile(path, "utf8")).transferDestination,
    ).toBe(config.transferDestination);
    await rm(dir, { recursive: true, force: true });
  });
});
