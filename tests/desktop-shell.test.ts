import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { desktopShellHtml } from "../src/relay/desktop-shell-page";
import SHELL_SCRIPT from "../src/relay/desktop-shell.js" with { type: "text" };

const root = join(import.meta.dir, "..");

const live = {
  relayName: "framework",
  host: "192.168.1.5",
  port: 17321,
  pairingSecret: "s",
  manual: "host=192.168.1.5 port=17321 secret=s",
  syncState: "ready" as const,
  authenticatedDeviceCount: 1,
  screen: null,
};

/** Just enough of a page to run the shell script and count what it does. */
class FakeElement {
  hidden = false;
  disabled = false;
  tabIndex = 0;
  value = "";
  writes = 0;
  #text = "";
  #html = "";
  #attributes = new Map<string, string>();
  readonly listeners = new Map<string, (event: unknown) => void>();

  get textContent() {
    return this.#text;
  }
  set textContent(value: string) {
    this.writes += 1;
    this.#text = value;
  }
  get innerHTML() {
    return this.#html;
  }
  set innerHTML(value: string) {
    this.writes += 1;
    this.#html = value;
  }
  getAttribute(name: string) {
    return this.#attributes.get(name) ?? null;
  }
  setAttribute(name: string, value: string) {
    this.#attributes.set(name, value);
  }
  hasAttribute(name: string) {
    return this.#attributes.has(name);
  }
  removeAttribute(name: string) {
    this.#attributes.delete(name);
  }
  addEventListener(type: string, listener: (event: unknown) => void) {
    this.listeners.set(type, listener);
  }
  closest() {
    return null;
  }
  focus() {}
}

function openShell(answers: { state: () => unknown; batches?: unknown[] }) {
  const elements = new Map<string, FakeElement>();
  const element = (id: string) => {
    let found = elements.get(id);
    if (!found) elements.set(id, (found = new FakeElement()));
    return found;
  };
  const html = desktopShellHtml(live);
  for (const id of ["boot", "shell"]) {
    const start = html.indexOf(`id="${id}">`) + `id="${id}">`.length;
    element(id).textContent = html.slice(start, html.indexOf("</script>", start));
  }
  const events = new Map<string, () => void>();
  const page = {
    hidden: false,
    body: element("body"),
    getElementById: element,
    addEventListener: (type: string, listener: () => void) => events.set(type, listener),
  };
  const intervals = new Map<number, () => void>();
  let nextInterval = 1;
  const requests: string[] = [];
  const fetchFake = async (path: string, init?: { headers?: Record<string, string> }) => {
    requests.push(path);
    if (path === "/control/v1/state") return Response.json(answers.state());
    if (path === "/control/v1/transfers") {
      return init?.headers?.["if-none-match"] === '"1"'
        ? new Response(null, { status: 304 })
        : Response.json({ v: 1, batches: answers.batches ?? [] }, { headers: { etag: '"1"' } });
    }
    if (path === "/control/v1/shared-folders") return Response.json({ folders: [{ path: "/a", exists: true }] });
    return Response.json({ rows: [{ id: "wayland", ok: true, detail: "ok" }], checkedAtMs: Date.now() });
  };
  new Function(
    "document", "window", "navigator", "fetch", "setInterval", "clearInterval", "setTimeout", "clearTimeout",
    SHELL_SCRIPT,
  )(
    page, {}, {}, fetchFake,
    (run: () => void) => (intervals.set(nextInterval, run), nextInterval++),
    (id: number) => intervals.delete(id),
    () => 0,
    () => undefined,
  );
  return {
    element,
    requests,
    intervals,
    async tick() {
      requests.length = 0;
      for (const run of [...intervals.values()]) run();
      await Bun.sleep(10);
    },
    async setHidden(hidden: boolean) {
      requests.length = 0;
      page.hidden = hidden;
      events.get("visibilitychange")?.();
      await Bun.sleep(10);
    },
  };
}

describe("desktop shell polling", () => {
  test("a hidden window asks for nothing, and one that is shown again asks at once", async () => {
    const shell = openShell({ state: () => live });
    await Bun.sleep(10);
    expect(shell.requests).toContain("/control/v1/state");

    await shell.setHidden(true);
    await shell.tick();
    expect(shell.requests).toEqual([]);

    await shell.setHidden(false);
    expect(shell.requests).toContain("/control/v1/state");
    expect(shell.intervals.size).toBe(1);
  });

  test("shown again with the relay gone, it says so without waiting for a second miss", async () => {
    let up = true;
    const shell = openShell({
      state: () => {
        if (!up) throw new Error("refused");
        return live;
      },
    });
    await Bun.sleep(10);
    await shell.setHidden(true);
    up = false;
    await shell.setHidden(false);
    expect(shell.element("status-label").textContent).toBe("Relay down");
  });

  test("a poll reads only the open pane and leaves unchanged parts of the page alone", async () => {
    const shell = openShell({
      state: () => live,
      batches: [{ transferId: "t", status: "completed", createdAtMs: 1_000, files: [] }],
    });
    await Bun.sleep(10);
    const watched = ["transfers", "shared-folders", "setup", "status-label", "endpoint"];
    expect(shell.element("transfers").innerHTML).toContain("History");
    const before = watched.map((id) => shell.element(id).writes);

    await shell.tick();
    expect(shell.requests).toEqual([
      "/control/v1/state",
      "/control/v1/transfers",
      "/control/v1/shared-folders",
    ]);
    expect(watched.map((id) => shell.element(id).writes)).toEqual(before);
  });

  test("the QR code is drawn again when the laptop's address changes", async () => {
    let host = live.host;
    const shell = openShell({ state: () => ({ ...live, host }) });
    await Bun.sleep(10);
    const qr = shell.element("qr") as FakeElement & { src?: string };
    expect(qr.src).toBeUndefined();
    host = "10.0.0.7";
    await shell.tick();
    expect(qr.src).toContain(encodeURIComponent("10.0.0.7"));
  });
});

// The Relay page is a remote origin to Tauri, which refuses any command no
// permission names. The refusal is only visible as a button that does nothing.
test("the shell page may invoke every command the shell registers", () => {
  const source = readFileSync(join(root, "src-tauri/src/lib.rs"), "utf8");
  const handlers = /generate_handler!\[([^\]]*)\]/.exec(source)?.[1] ?? "";
  const commands = handlers.split(",").map((name) => name.trim()).filter(Boolean);
  expect(commands).toContain("quit_shell");
  const permissions = readFileSync(join(root, "src-tauri/permissions/relay.toml"), "utf8");
  const granted = JSON.parse(readFileSync(join(root, "src-tauri/capabilities/default.json"), "utf8"))
    .permissions as string[];
  for (const command of commands) {
    expect(permissions).toContain(`commands.allow = ["${command}"]`);
    expect(granted).toContain(`allow-${command.replaceAll("_", "-")}`);
  }
});
