#!/usr/bin/env python3
"""Runs vidyut-clip against a real compositor: a headless sway of its own.

Usage: test-clipboard-helper.py <path to vidyut-clip>
Needs sway and wl-clipboard. The clipboard of the desktop it is started from is
never touched.
"""

import os
import struct
import subprocess
import sys
import tempfile
import time

JPEG = b"\xff\xd8\xff" + os.urandom(500_000)
PNG = b"\x89PNG" + os.urandom(8_000_000)


def part(data):
    return struct.pack(">I", len(data)) + data


def start_sway(runtime):
    config = os.path.join(runtime, "config")
    open(config, "w").close()
    env = {
        "PATH": os.environ["PATH"],
        "HOME": runtime,
        "XDG_RUNTIME_DIR": runtime,
        "WLR_BACKENDS": "headless",
        "WLR_RENDERER": "pixman",
        "WLR_LIBINPUT_NO_DEVICES": "1",
    }
    log = open(os.path.join(runtime, "sway.log"), "w")
    sway = subprocess.Popen(["sway", "-c", config], env=env, stdout=log, stderr=log)
    for _ in range(100):
        sockets = [n for n in os.listdir(runtime) if n.startswith("wayland-") and "." not in n]
        if sockets:
            return sway, {**env, "WAYLAND_DISPLAY": sockets[0]}
        time.sleep(0.1)
    sway.kill()
    raise SystemExit("sway did not start:\n" + open(log.name).read())


def main():
    helper = os.path.abspath(sys.argv[1])
    with tempfile.TemporaryDirectory() as runtime:
        sway, env = start_sway(runtime)
        try:
            run_checks(helper, env)
        finally:
            sway.terminate()
            sway.wait(5)


def run_checks(helper, env):
    def offer():
        started = time.monotonic()
        process = subprocess.Popen(
            [helper, "image/jpeg", "image/png"],
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )
        process.stdin.write(part(JPEG))
        process.stdin.flush()
        assert process.stdout.readline() == b"ready\n"
        print(f"on the clipboard after {(time.monotonic() - started) * 1000:.0f} ms")
        return process

    def paste(*args):
        return subprocess.run(["wl-paste", *args], env=env, capture_output=True, timeout=10).stdout

    def paste_later(mime):
        return subprocess.Popen(
            ["wl-paste", "--type", mime, "-n"], env=env, stdout=subprocess.PIPE
        )

    first = offer()
    types = paste("--list-types").decode().split()
    assert types == ["image/png", "image/jpeg", "application/x-vidyut-incoming"], types
    assert paste("--type", "image/jpeg", "-n") == JPEG, "the JPEG is there at once"

    early = [paste_later("image/png") for _ in range(2)]
    time.sleep(0.3)
    assert all(process.poll() is None for process in early), "an early PNG paste waits"
    assert paste("--type", "image/jpeg", "-n") == JPEG, "and holds up nobody else"
    first.stdin.write(part(PNG))
    first.stdin.close()
    for process in early:
        assert process.communicate(timeout=10)[0] == PNG, "then gets the whole PNG"
    assert paste("--type", "image/png", "-n") == PNG, "so does a later one"

    second = offer()
    assert first.wait(5) == 0, "a replaced helper stops"
    early = paste_later("image/png")
    time.sleep(0.2)
    second.stdin.write(part(PNG)[:1000])
    second.stdin.close()
    assert early.communicate(timeout=10)[0] == b"", "a failed conversion lets a paste go"
    assert paste("--type", "image/jpeg", "-n") == JPEG, "and keeps the JPEG"

    subprocess.run(["wl-copy", "text"], env=env, check=True)
    assert second.wait(5) == 0, "copying something else stops the helper"
    assert paste("-n") == b"text"
    print("all clipboard helper checks passed")


main()
