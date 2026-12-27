# Phone images are offered before they are converted

> Status: accepted

Phone screenshots arrive as JPEG, and many Linux apps only paste PNG. The
relay converted each one before touching the clipboard, which was the longest
step left between a screenshot and a paste. `wl-copy` cannot avoid it: it
offers one type, with bytes it already has.

## What changed

- **`vidyut-clip`**, a small Rust program in `src-clip`, takes the clipboard as
  soon as the JPEG arrives and offers both `image/png` and `image/jpeg`. The
  relay converts meanwhile and hands the PNG over. An app that asks for the PNG
  first waits for it instead of pasting what was copied before.
- **Marker type.** The offer also lists `application/x-vidyut-incoming`. The
  relay skips a clipboard that carries it, so the image is not read back or
  sent to the phone again.
- **Fallback.** Without the helper, on a compositor without a data-control
  protocol, or if it does not answer within a second, the relay converts first
  and uses `wl-copy` as before. If the conversion fails, the JPEG is written
  alone. Text, links and PNGs always use `wl-copy`.

## Consequences

- `clipboard_write` now logs the moment the image can be pasted.
  `clipboard_image_converted` follows when its PNG is ready.
- The helper lives until something else is copied, like `wl-copy`.
- `scripts/test-clipboard-helper.py` checks it against a headless sway in CI.
