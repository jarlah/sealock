# record-demo

Re-records the terminal videos embedded in the landing page (`docs/media/sealock-startup.*` and `docs/media/sealock-egress.*`).

```sh
cd tools/record-demo
npm install          # once: installs xterm.js
./record-demo.sh
```

## Requirements

- `bash`, `python3` (3.9+), `node`, `curl`, and `ffmpeg` built with `libx264` and `libvpx-vp9`
- [Playwright](https://playwright.dev) with Chromium, resolvable from this directory (`npm install playwright && npx playwright install chromium`, or a global install)
- The JetBrains Mono font installed locally (the page uses it; without it the renderer warns and falls back to another monospace font)
- Internet access for the one allowed request in the egress demo (`repo1.maven.org`)

No Docker or Podman is needed, and nothing is built or pulled.

## How it works

| Step | File | What happens |
| --- | --- | --- |
| Record | `record.py` | Runs the real `./sealock` in a pseudo-terminal of a fixed size and saves its output with timestamps. |
| Runtime | `sim-runtime` | Passed to Sealock as `RUNTIME`. Image builds are sleeps. The egress proxy is the real `egress/proxy.mjs`, started on `127.0.0.1` with the allowlist Sealock computed; the `-c` command runs on the host through that proxy. |
| Render | `render.js` | Replays the recording in xterm.js inside headless Chromium, captures frames, and encodes MP4, WebM and a poster PNG with `ffmpeg`. |

What is real in the videos: everything Sealock prints (the animation, the summary line, the block summary) and every allow/deny decision.

What is not: build durations, the container (commands run on the host), the `$` prompt with the typed command (added before the recording starts), and the workspace path, which is displayed as `/home/dev/billing-api`.

## After recording

`record-demo.sh` overwrites the files in `docs/media/` and prints the final screen of each video. In `docs/index.html`:

- Update the hidden transcript (`<pre class="sr-only">`) next to each `<video>` if the output changed.
- Update the `width`/`height` attributes if the renderer reports different dimensions (it prints the values to use).

To change what is recorded, edit the `STARTUP_*` and `EGRESS_*` variables at the top of `record-demo.sh`. The terminal must be at least 48 columns by 13 rows for Sealock to draw the animation.

Intermediate files go to `.work/` (ignored by git).
