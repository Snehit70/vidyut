import { describe, expect, test } from "bun:test";
import {
  BunProcessRunner,
  createWaylandClipboardAdapter,
  maxAlternativeBytes,
  type ProcessRunner,
  type RunOptions,
} from "../src/relay/clipboard";
import { jpegHeaders, ppm, readPng } from "./jpeg-fixtures";

class FakeRunner implements ProcessRunner {
  calls: Array<{ command: string; args: string[]; input?: Uint8Array; options?: RunOptions }> = [];
  watches: Array<{ command: string; args: string[] }> = [];
  outputs = new Map<string, Uint8Array>();
  errors = new Map<string, string>();
  exitCodes = new Map<string, number>();
  onWatchChange: (() => void | Promise<void>) | undefined;
  onWatchExit: ((result: { exitCode: number; stdout: Uint8Array; stderr: string }) => void) | undefined;

  async run(command: string, args: string[], input?: Uint8Array, options?: RunOptions) {
    this.calls.push({ command, args, ...(input && { input }), ...(options && { options }) });
    const key = [command, ...args].join(" ");
    return {
      exitCode: this.exitCodes.get(key) ?? 0,
      stdout: this.outputs.get(key) ?? new Uint8Array(),
      stderr: this.errors.get(key) ?? "",
    };
  }

  watch(
    command: string,
    args: string[],
    onChange: () => void | Promise<void>,
    onExit?: (result: { exitCode: number; stdout: Uint8Array; stderr: string }) => void,
  ) {
    this.watches.push({ command, args });
    this.onWatchChange = onChange;
    this.onWatchExit = onExit;
    return () => {
      this.onWatchChange = undefined;
      this.onWatchExit = undefined;
    };
  }
}

describe("Wayland clipboard adapter", () => {
  test("writes text payloads with wl-copy", async () => {
    const runner = new FakeRunner();
    const clipboard = createWaylandClipboardAdapter(runner);
    const data = new TextEncoder().encode("paste me");

    await clipboard.write({ type: "text", mime: "text/plain", data });

    expect(runner.calls).toEqual([
      {
        command: "wl-copy",
        args: ["--type", "text/plain"],
        input: data,
        options: { detachOutput: true },
      },
    ]);
  });

  test("re-encodes non-PNG images to PNG before writing", async () => {
    const runner = new FakeRunner();
    const jpeg = new Uint8Array([0xff, 0xd8, 0xff]);
    const png = new Uint8Array([137, 80, 78, 71]);
    runner.outputs.set("magick - -quality 11 png:-", png);
    const clipboard = createWaylandClipboardAdapter(runner);

    await clipboard.write({ type: "image", mime: "image/jpeg", data: jpeg });

    expect(runner.calls).toEqual([
      {
        command: "magick",
        args: ["-", "-quality", "11", "png:-"],
        input: jpeg,
        options: { timeoutMs: 30_000 },
      },
      {
        command: "wl-copy",
        args: ["--type", "image/png"],
        input: png,
        options: { detachOutput: true },
      },
    ]);
  });

  test("converts an ordinary JPEG with djpeg", async () => {
    const runner = new FakeRunner();
    runner.outputs.set("djpeg -rgb -pnm", ppm(1, 1, [10, 20, 30]));
    const clipboard = createWaylandClipboardAdapter(runner);

    await clipboard.write({ type: "image", mime: "image/jpeg", data: jpegHeaders() });

    expect(runner.calls.map((call) => call.command)).toEqual(["djpeg", "wl-copy"]);
    expect(runner.calls[1]!.args).toEqual(["--type", "image/png"]);
    expect(readPng(runner.calls[1]!.input!).pixels).toEqual([10, 20, 30]);
  });

  test("uses ImageMagick when djpeg cannot convert the image", async () => {
    const runner = new FakeRunner();
    const png = new Uint8Array([137, 80, 78, 71]);
    runner.exitCodes.set("djpeg -rgb -pnm", 2);
    runner.outputs.set("magick - -quality 11 png:-", png);
    const clipboard = createWaylandClipboardAdapter(runner);

    await clipboard.write({ type: "image", mime: "image/jpeg", data: jpegHeaders() });

    expect(runner.calls.map((call) => call.command)).toEqual(["djpeg", "magick", "wl-copy"]);
    expect(runner.calls[2]!.input).toEqual(png);
  });

  test("puts a JPEG on the clipboard before its PNG is ready", async () => {
    const runner = new FakeRunner();
    let finishConversion = () => {};
    const converting = new Promise<void>((resolve) => {
      finishConversion = resolve;
    });
    const run = runner.run.bind(runner);
    runner.run = async (command, args, input, options) => {
      const result = await run(command, args, input, options);
      if (command === "djpeg") await converting;
      return result;
    };
    runner.outputs.set("djpeg -rgb -pnm", ppm(1, 1, [10, 20, 30]));
    const offers: Array<{ mime: string; data: Uint8Array }> = [];
    const clipboard = createWaylandClipboardAdapter(runner, async (image) => {
      offers.push(image);
      return true;
    });
    const jpeg = jpegHeaders();

    const written = await clipboard.write({ type: "image", mime: "image/*", data: jpeg });

    expect(offers).toEqual([{ mime: "image/jpeg", data: jpeg }]);
    finishConversion();
    expect(readPng((await written!.png)!).pixels).toEqual([10, 20, 30]);
    expect(runner.calls.map((call) => call.command)).toEqual(["djpeg"]);
  });

  test("leaves the JPEG alone on the clipboard when its PNG cannot be made", async () => {
    const runner = new FakeRunner();
    runner.exitCodes.set("djpeg -rgb -pnm", 1);
    runner.exitCodes.set("magick - -quality 11 png:-", 1);
    const clipboard = createWaylandClipboardAdapter(runner, async () => true);

    const written = await clipboard.write({ type: "image", mime: "image/jpeg", data: jpegHeaders() });
    expect(await written!.png).toBeUndefined();
    await Bun.sleep(0);

    expect(runner.calls.at(-1)).toMatchObject({ command: "wl-copy", args: ["--type", "image/jpeg"] });
  });

  test("converts first when the image cannot be offered early", async () => {
    const runner = new FakeRunner();
    runner.outputs.set("djpeg -rgb -pnm", ppm(1, 1, [10, 20, 30]));
    const clipboard = createWaylandClipboardAdapter(runner, async () => false);

    await clipboard.write({ type: "image", mime: "image/jpeg", data: jpegHeaders() });

    expect(runner.calls.at(-1)).toMatchObject({ command: "wl-copy", args: ["--type", "image/png"] });
  });

  test("does not read back an image it put on the clipboard", async () => {
    const runner = new FakeRunner();
    runner.outputs.set(
      "wl-paste --list-types",
      new TextEncoder().encode("image/png\nimage/jpeg\napplication/x-vidyut-incoming\n"),
    );
    const clipboard = createWaylandClipboardAdapter(runner);

    expect(await clipboard.read()).toBeUndefined();
    expect(runner.calls).toHaveLength(1);
  });

  test("a conversion in progress neither delays reads nor overwrites what replaced it", async () => {
    const runner = new FakeRunner();
    let finishConversion = () => {};
    const converting = new Promise<void>((resolve) => {
      finishConversion = resolve;
    });
    const run = runner.run.bind(runner);
    runner.run = async (command, args, input, options) => {
      const result = await run(command, args, input, options);
      if (command === "magick") await converting;
      return result;
    };
    runner.outputs.set("wl-paste --list-types", new TextEncoder().encode("text/plain\n"));
    runner.outputs.set("wl-paste --type text/plain -n", new TextEncoder().encode("newer copy"));
    const clipboard = createWaylandClipboardAdapter(runner);

    let current = true;
    const write = clipboard.write(
      { type: "image", mime: "image/jpeg", data: new Uint8Array([0xff, 0xd8, 0xff]) },
      () => current,
    );
    const read = await clipboard.read();
    expect(new TextDecoder().decode(read?.data)).toBe("newer copy");

    current = false;
    finishConversion();
    await write;
    expect(runner.calls.some((call) => call.command === "wl-copy")).toBe(false);
  });

  test("writes PNG images directly without re-encoding", async () => {
    const runner = new FakeRunner();
    const png = new Uint8Array([137, 80, 78, 71]);
    const clipboard = createWaylandClipboardAdapter(runner);

    await clipboard.write({ type: "image", mime: "image/png", data: png });

    expect(runner.calls).toEqual([
      {
        command: "wl-copy",
        args: ["--type", "image/png"],
        input: png,
        options: { detachOutput: true },
      },
    ]);
  });

  test("falls back to the original bytes when re-encoding fails", async () => {
    const runner = new FakeRunner();
    const jpeg = new Uint8Array([0xff, 0xd8, 0xff]);
    runner.exitCodes.set("magick - -quality 11 png:-", 1);
    const clipboard = createWaylandClipboardAdapter(runner);

    await clipboard.write({ type: "image", mime: "image/jpeg", data: jpeg });

    expect(runner.calls.at(-1)).toEqual({
      command: "wl-copy",
      args: ["--type", "image/jpeg"],
      input: jpeg,
      options: { detachOutput: true },
    });
  });

  test("reads the first supported clipboard payload type", async () => {
    const runner = new FakeRunner();
    runner.outputs.set(
      "wl-paste --list-types",
      new TextEncoder().encode("application/octet-stream\nimage/png\ntext/plain\n"),
    );
    runner.outputs.set("wl-paste --type image/png -n", new Uint8Array([137, 80, 78, 71]));
    const clipboard = createWaylandClipboardAdapter(runner);

    await expect(clipboard.read()).resolves.toEqual({
      type: "image",
      mime: "image/png",
      data: new Uint8Array([137, 80, 78, 71]),
    });
    // The read must pass -n so wl-paste emits exact bytes and never appends a
    // trailing newline to text payloads.
    expect(runner.calls.at(-1)?.args).toEqual(["--type", "image/png", "-n"]);
  });

  test("reads a text copy's HTML formatting alongside it", async () => {
    const runner = new FakeRunner();
    runner.outputs.set("wl-paste --list-types", new TextEncoder().encode("text/html\ntext/plain\n"));
    runner.outputs.set("wl-paste --type text/plain -n", new TextEncoder().encode("bold"));
    runner.outputs.set("wl-paste --type text/html -n", new TextEncoder().encode("<b>bold</b>"));
    const clipboard = createWaylandClipboardAdapter(runner);

    await expect(clipboard.read()).resolves.toEqual({
      type: "text",
      mime: "text/plain",
      data: new TextEncoder().encode("bold"),
      alternative: { mime: "text/html", data: new TextEncoder().encode("<b>bold</b>") },
    });
  });

  test("sends plain text alone when the HTML is too large or unreadable", async () => {
    const runner = new FakeRunner();
    runner.outputs.set("wl-paste --list-types", new TextEncoder().encode("text/html\ntext/plain\n"));
    runner.outputs.set("wl-paste --type text/plain -n", new TextEncoder().encode("big"));
    runner.outputs.set("wl-paste --type text/html -n", new Uint8Array(maxAlternativeBytes + 1));
    const clipboard = createWaylandClipboardAdapter(runner);
    expect((await clipboard.read())?.alternative).toBeUndefined();

    runner.exitCodes.set("wl-paste --type text/html -n", 1);
    runner.outputs.delete("wl-paste --type text/html -n");
    expect((await clipboard.read())?.alternative).toBeUndefined();
  });

  test("does not read HTML for an image copy", async () => {
    const runner = new FakeRunner();
    runner.outputs.set("wl-paste --list-types", new TextEncoder().encode("image/png\ntext/html\n"));
    runner.outputs.set("wl-paste --type image/png -n", new Uint8Array([137, 80, 78, 71]));
    const clipboard = createWaylandClipboardAdapter(runner);

    expect((await clipboard.read())?.alternative).toBeUndefined();
    expect(runner.calls.map((call) => call.args.join(" "))).not.toContain("--type text/html -n");
  });

  test("treats an empty clipboard as no payload", async () => {
    const runner = new FakeRunner();
    runner.exitCodes.set("wl-paste --list-types", 1);
    runner.errors.set("wl-paste --list-types", "Nothing is copied\n");
    const clipboard = createWaylandClipboardAdapter(runner);

    await expect(clipboard.read()).resolves.toBeUndefined();
    expect(runner.calls).toHaveLength(1);
  });

  test("watches clipboard changes with wl-paste, swallowing the startup fire", async () => {
    const runner = new FakeRunner();
    const clipboard = createWaylandClipboardAdapter(runner);
    let changes = 0;
    let ready = false;

    const stop = clipboard.watch(() => {
      changes += 1;
    }, () => {
      ready = true;
    });
    // wl-paste --watch emits once for the pre-existing selection on startup;
    // that fire must not count as a change.
    await runner.onWatchChange?.();
    expect(changes).toBe(0);
    expect(ready).toBeTrue();
    // Every subsequent fire is a real clipboard change.
    await runner.onWatchChange?.();
    await runner.onWatchChange?.();
    stop();

    expect(runner.watches).toEqual([
      {
        command: "wl-paste",
        args: ["--watch", "sh", "-c", "printf changed"],
      },
    ]);
    expect(changes).toBe(2);
    expect(runner.onWatchChange).toBeUndefined();
  });

  test("surfaces an incompatible compositor when wl-paste watch exits", () => {
    const runner = new FakeRunner();
    const clipboard = createWaylandClipboardAdapter(runner);
    let failure: Error | undefined;

    clipboard.watch(
      () => undefined,
      undefined,
      (error) => {
        failure = error;
      },
    );
    runner.onWatchExit?.({
      exitCode: 1,
      stdout: new Uint8Array(),
      stderr: "Watch mode requires a compositor that supports the wlroots data-control protocol\n",
    });

    expect(failure?.message).toBe(
      "wl-paste --watch failed: Watch mode requires a compositor that supports the wlroots data-control protocol",
    );
  });
});

describe("BunProcessRunner", () => {
  // wl-copy forks a daemon that inherits the pipes and holds them until it
  // loses the selection; the shell background job stands in for that daemon.
  test("detachOutput resolves on the direct child's exit despite a grandchild holding the pipes", async () => {
    const runner = new BunProcessRunner();
    const start = performance.now();

    const result = await runner.run("sh", ["-c", "sleep 5 & exit 0"], undefined, {
      detachOutput: true,
    });

    expect(result.exitCode).toBe(0);
    expect(performance.now() - start).toBeLessThan(2000);
  });

  test("detachOutput still surfaces stderr from a failing command", async () => {
    const runner = new BunProcessRunner();

    const result = await runner.run("sh", ["-c", "echo boom >&2; exit 3"], undefined, {
      detachOutput: true,
    });

    expect(result.exitCode).toBe(3);
    expect(result.stderr.trim()).toBe("boom");
  });

  test("watch reports an unexpected child exit with stderr", async () => {
    const runner = new BunProcessRunner();

    const result = await new Promise<{ exitCode: number; stdout: Uint8Array; stderr: string }>((resolve) => {
      runner.watch("sh", ["-c", "echo unsupported >&2; exit 7"], () => undefined, resolve);
    });

    expect(result.exitCode).toBe(7);
    expect(result.stderr.trim()).toBe("unsupported");
  });

  test("run kills a hung clipboard process instead of waiting forever", async () => {
    const runner = new BunProcessRunner();
    const start = performance.now();

    await expect(runner.run("sleep", ["30"], undefined, { timeoutMs: 200 })).rejects.toThrow(/timed out after 200ms/);
    expect(performance.now() - start).toBeLessThan(2000);
  });

  test("watch keeps firing after onChange throws", async () => {
    const runner = new BunProcessRunner();
    let calls = 0;

    const stop = runner.watch(
      process.execPath,
      [
        "-e",
        "await Bun.stdout.write('one'); await Bun.sleep(50); await Bun.stdout.write('two'); await Bun.sleep(200);",
      ],
      () => {
        calls += 1;
        if (calls === 1) throw new Error("clipboard read failed");
      },
    );

    const deadline = Date.now() + 1000;
    while (calls < 2 && Date.now() < deadline) {
      await Bun.sleep(20);
    }
    stop();

    expect(calls).toBeGreaterThanOrEqual(2);
  });
});
