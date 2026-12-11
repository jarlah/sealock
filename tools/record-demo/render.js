#!/usr/bin/env node
// Replays a recording made by record.py in xterm.js (headless Chromium via
// Playwright) and encodes it as <out>.mp4, <out>.webm and a poster <out>.png.
// The final screen text is written to <out>.txt for the page transcript.
//
// usage: render.js --recording <rec.json> --out <basename> --typed <command>
//                  [--poster sealed|last] [--end-prompt]
//                  [--replace <from>=<to>]...
//
//   --typed       Command shown being typed after a "$ " prompt before the
//                 recording starts (the recording itself begins at Enter).
//   --poster      "sealed": first frame showing the sealed lock (default);
//                 "last": the final frame.
//   --end-prompt  Show a fresh "$ " prompt after the session ends.
//   --replace     Byte-for-byte substitution applied to the recorded output,
//                 e.g. to show a short workspace path.

'use strict';

const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');

const FPS = 20;
const SCALE = 2; // device pixel ratio of the captured frames
const FONT_FAMILY = 'JetBrains Mono';
const FONT_SIZE = 15;
const BACKGROUND = '#070e18'; // .terminal background in docs/styles.css
const PROMPT = '\x1b[36m$\x1b[0m ';
const THEME = {
  background: BACKGROUND, foreground: '#cbd5e1', cursor: '#94a3b8', cursorAccent: BACKGROUND,
  black: '#0b1525', red: '#fb7185', green: '#34d399', yellow: '#fbbf24', blue: '#38bdf8',
  magenta: '#c084fc', cyan: '#22d3ee', white: '#cbd5e1', brightBlack: '#64748b',
  brightYellow: '#fbbf24', brightWhite: '#f8fafc',
};

function parseArgs(argv) {
  const opts = { poster: 'sealed', endPrompt: false, replace: [] };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const value = () => {
      if (i + 1 >= argv.length) throw new Error(`${arg} needs a value`);
      return argv[++i];
    };
    if (arg === '--recording') opts.recording = value();
    else if (arg === '--out') opts.out = value();
    else if (arg === '--typed') opts.typed = value();
    else if (arg === '--poster') opts.poster = value();
    else if (arg === '--end-prompt') opts.endPrompt = true;
    else if (arg === '--replace') {
      const pair = value();
      const eq = pair.indexOf('=');
      if (eq < 1) throw new Error('--replace expects <from>=<to>');
      opts.replace.push([Buffer.from(pair.slice(0, eq)), Buffer.from(pair.slice(eq + 1))]);
    } else throw new Error(`unknown argument: ${arg}`);
  }
  if (!opts.recording || !opts.out || opts.typed === undefined) {
    throw new Error('--recording, --out and --typed are required');
  }
  if (!['sealed', 'last'].includes(opts.poster)) throw new Error('--poster must be "sealed" or "last"');
  return opts;
}

function replaceAll(buf, from, to) {
  const parts = [];
  let at = 0;
  for (;;) {
    const hit = buf.indexOf(from, at);
    if (hit === -1) break;
    parts.push(buf.subarray(at, hit), to);
    at = hit + from.length;
  }
  parts.push(buf.subarray(at));
  return Buffer.concat(parts);
}

// Timeline of [seconds, bytes]: a typed prompt line, then the real recording.
function buildTimeline(rec, opts) {
  const timeline = [];
  let t = 0.4;
  timeline.push([t, Buffer.from(PROMPT)]);
  t += 0.5;
  const perChar = Math.min(0.04, 2.0 / Math.max(1, opts.typed.length));
  for (const ch of opts.typed) {
    timeline.push([t, Buffer.from(ch)]);
    t += perChar;
  }
  t += 0.45;
  timeline.push([t, Buffer.from('\r\n')]);
  t += 0.15;
  const offset = t;
  let last = t;
  for (const [ts, b64] of rec.events) {
    let chunk = Buffer.from(b64, 'base64');
    for (const [from, to] of opts.replace) chunk = replaceAll(chunk, from, to);
    timeline.push([offset + ts, chunk]);
    last = offset + ts;
  }
  if (opts.endPrompt) {
    last += 0.3;
    timeline.push([last, Buffer.from(PROMPT)]);
  }
  return { timeline, duration: last + 3.0 }; // hold the final screen before looping
}

function pageHtml(rec) {
  const xtermDir = path.dirname(require.resolve('@xterm/xterm/package.json'));
  const css = fs.readFileSync(path.join(xtermDir, 'css/xterm.css'), 'utf8');
  const js = fs.readFileSync(path.join(xtermDir, 'lib/xterm.js'), 'utf8');
  return `<!doctype html><meta charset="utf-8">
<style>${css}
html, body { margin: 0; background: ${BACKGROUND}; }
#wrap { display: inline-block; padding: 18px 20px; background: ${BACKGROUND}; }
.xterm-viewport { overflow: hidden !important; }
.xterm, .xterm * { font-variant-ligatures: none !important; font-feature-settings: "liga" 0, "calt" 0 !important; }
</style>
<div id="wrap"><div id="term"></div></div>
<script>${js}</script>
<script>
const term = new Terminal({
  cols: ${rec.cols}, rows: ${rec.rows},
  fontFamily: ${JSON.stringify(`"${FONT_FAMILY}", monospace`)}, fontSize: ${FONT_SIZE}, lineHeight: 1.3,
  cursorBlink: false, cursorStyle: 'block', scrollback: 0, allowTransparency: false,
  theme: ${JSON.stringify(THEME)},
});
term.open(document.getElementById('term'));
window.feed = (b64) => new Promise((resolve) => {
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  term.write(bytes, () => requestAnimationFrame(() => requestAnimationFrame(resolve)));
});
window.screenText = () => {
  const buffer = term.buffer.active;
  let text = '';
  for (let i = 0; i < term.rows; i++) text += buffer.getLine(i).translateToString(true) + '\\n';
  return text;
};
</script>`;
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const rec = JSON.parse(fs.readFileSync(opts.recording, 'utf8'));
  if (rec.exit !== 0) console.warn(`warning: recorded command exited with ${rec.exit}`);
  const { timeline, duration } = buildTimeline(rec, opts);

  const { chromium } = require('playwright');
  const browser = await chromium.launch();
  const page = await browser.newPage({ deviceScaleFactor: SCALE, viewport: { width: 1400, height: 900 } });
  await page.setContent(pageHtml(rec));
  const fontOk = await page.evaluate(async (font) => {
    await document.fonts.load(font);
    await document.fonts.ready;
    return document.fonts.check(font);
  }, `${FONT_SIZE}px "${FONT_FAMILY}"`);
  if (!fontOk) {
    console.warn(`warning: font "${FONT_FAMILY}" is not installed; the recording will use a fallback monospace font`);
  }
  await page.waitForTimeout(200);

  const box = await (await page.$('#wrap')).boundingBox();
  // H.264 needs even pixel dimensions.
  const clip = { x: box.x, y: box.y, width: Math.ceil(box.width / 2) * 2, height: Math.ceil(box.height / 2) * 2 };

  const framesDir = `${opts.out}-frames`;
  fs.rmSync(framesDir, { recursive: true, force: true });
  fs.mkdirSync(framesDir, { recursive: true });
  const frameCount = Math.ceil(duration * FPS);
  let next = 0;
  let poster = null;
  for (let f = 0; f < frameCount; f++) {
    const now = f / FPS;
    const due = [];
    while (next < timeline.length && timeline[next][0] <= now) due.push(timeline[next++][1]);
    if (due.length) await page.evaluate((b64) => window.feed(b64), Buffer.concat(due).toString('base64'));
    const file = path.join(framesDir, `f${String(f).padStart(4, '0')}.png`);
    await page.screenshot({ path: file, clip });
    if (opts.poster === 'last') poster = file;
    else if (!poster && (await page.evaluate(() => window.screenText())).includes('chamber sealed')) poster = file;
  }
  const transcript = (await page.evaluate(() => window.screenText())).replace(/\s+$/, '') + '\n';
  await browser.close();
  if (!poster) throw new Error('no frame showed the sealed lock; use --poster last or check the recording');

  const input = ['-loglevel', 'error', '-y', '-framerate', String(FPS), '-i', path.join(framesDir, 'f%04d.png')];
  execFileSync('ffmpeg', [...input, '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-crf', '24', '-preset', 'veryslow',
    '-tune', 'animation', '-movflags', '+faststart', '-an', `${opts.out}.mp4`]);
  execFileSync('ffmpeg', [...input, '-c:v', 'libvpx-vp9', '-pix_fmt', 'yuv420p', '-crf', '38', '-b:v', '0',
    '-row-mt', '1', '-an', `${opts.out}.webm`]);
  fs.copyFileSync(poster, `${opts.out}.png`);
  fs.writeFileSync(`${opts.out}.txt`, transcript);
  fs.rmSync(framesDir, { recursive: true, force: true });

  const kb = (file) => `${Math.round(fs.statSync(file).size / 1024)} KB`;
  console.log(`rendered ${path.basename(opts.out)}: ${duration.toFixed(1)}s, ` +
    `${clip.width * SCALE}x${clip.height * SCALE} px (embed at width="${clip.width}" height="${clip.height}"), ` +
    `mp4 ${kb(`${opts.out}.mp4`)}, webm ${kb(`${opts.out}.webm`)}, poster ${kb(`${opts.out}.png`)}`);
}

main().catch((err) => {
  console.error(`render.js: ${err.message}`);
  process.exit(1);
});
