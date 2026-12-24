package ai

import (
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html"
	"strings"
	"sync"

	"mohabbat/mohabbat/build/templates"
)

//go:embed assets/oauth_done.gif
var oauthDoneGIF []byte

var (
	oauthDoneGIFOnce    sync.Once
	oauthDoneGIFDataURI string
)

func getOAuthDoneGIFDataURI() string {
	oauthDoneGIFOnce.Do(func() {
		oauthDoneGIFDataURI = "data:image/gif;base64," + base64.StdEncoding.EncodeToString(oauthDoneGIF)
	})
	return oauthDoneGIFDataURI
}

func oauthHTMLPage(title, heading, message string, isError bool) string {
	accentRGB := "76;232;150"
	if isError {
		accentRGB = "240;144;130"
	}
	gifDataURI := ""
	if !isError {
		gifDataURI = getOAuthDoneGIFDataURI()
	}
	headingJSON, _ := json.Marshal(heading)
	messageJSON, _ := json.Marshal(message)
	errorFlag := "false"
	if isError {
		errorFlag = "true"
	}

	hiddenGIF := ""
	if !isError {
		hiddenGIF = fmt.Sprintf(`<img id="done-gif" src="%s" alt="" aria-hidden="true" style="position:fixed;left:0;top:0;width:320px;height:130px;z-index:-1;pointer-events:none;">`, gifDataURI)
	}

	// Escape closing script tags defensively in case any embedded bundle contains them.
	safeScript := func(s string) string {
		return strings.ReplaceAll(s, "</script", `<\/script`)
	}

	return fmt.Sprintf(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="dark">
<title>%s</title>
<style>%s</style>
<style>
  html, body {
    margin: 0;
    padding: 0;
    width: 100%%;
    height: 100%%;
    overflow: hidden;
    background: #07090e;
  }
  #crt-root {
    position: relative;
    width: 100%%;
    height: 100%%;
  }
  #terminal-container {
    width: 100%%;
    height: 100%%;
    overflow: hidden;
    background: transparent;
  }
  .xterm {
    height: 100%%;
  }
  .xterm .xterm-viewport {
    background-color: transparent !important;
    overflow: hidden !important;
  }
</style>
</head>
<body>
<div id="crt-root">
  <div id="terminal-container"></div>
</div>
%s
<script>%s</script>
<script>%s</script>
<script>%s</script>
<script>%s</script>
<script>
(function () {
  'use strict';
  const IS_ERROR = %s;
  const ACCENT_RGB = %q;
  const HEADING = %s;
  const MESSAGE = %s;
  const FONT_FAMILY = 'Consolas, "Cascadia Mono", "Fira Code", Menlo, "Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", monospace';

  const root = document.getElementById('crt-root');
  const terminalContainer = document.getElementById('terminal-container');
  const doneGif = document.getElementById('done-gif');

  const TerminalCtor = globalThis.Terminal;
  const FitAddonCtor = globalThis.FitAddon && (globalThis.FitAddon.FitAddon || globalThis.FitAddon);
  const WebglAddonCtor = globalThis.WebglAddon && (globalThis.WebglAddon.WebglAddon || globalThis.WebglAddon);

  let shuttingDown = false;
  let mode = 'text'; // 'text' | 'gif'
  let subtitle = "So it's done?";
  let flickerUntil = 0;
  let gifRaf = 0;
  let sequenceStarted = false;
  const timers = [];

  function later(fn, ms) {
    const id = setTimeout(fn, ms);
    timers.push(id);
    return id;
  }

  let crt = null;
  function triggerShutdown() {
    if (shuttingDown) return;
    shuttingDown = true;
    try { window.close(); } catch (_) {}
    for (const id of timers) clearTimeout(id);
    if (gifRaf) cancelAnimationFrame(gifRaf);
    gifRaf = 0;
    if (crt && typeof crt.powerOff === 'function') {
      crt.powerOff();
    }
  }

  const term = new TerminalCtor({
    cols: 72,
    rows: 20,
    allowTransparency: true,
    disableStdin: true,
    cursorBlink: false,
    cursorInactiveStyle: 'none',
    scrollback: 0,
    fontFamily: FONT_FAMILY,
    fontSize: 16,
    lineHeight: 1.0,
    theme: {
      background: 'rgba(0,0,0,0)',
      foreground: '#e8e2d5',
      cursor: 'rgba(0,0,0,0)',
      cursorAccent: 'rgba(0,0,0,0)'
    }
  });
  const fitAddon = new FitAddonCtor();
  term.loadAddon(fitAddon);
  term.open(terminalContainer);
  term.write('\x1b[?25l');

  function wrapLines(text, maxCols) {
    const words = String(text || '').split(/\s+/).filter(Boolean);
    const lines = [];
    let cur = '';
    for (const w of words) {
      const next = cur ? cur + ' ' + w : w;
      if (next.length > maxCols && cur) {
        lines.push(cur);
        cur = w;
      } else {
        cur = next;
      }
    }
    if (cur) lines.push(cur);
    return lines;
  }

  function moveCentered(row, textLen) {
    const col = Math.max(1, Math.floor((term.cols - textLen) / 2) + 1);
    const r = Math.max(1, Math.min(term.rows, row));
    return '\x1b[' + r + ';' + col + 'H';
  }

  function renderTextBanner() {
    const mark = IS_ERROR ? '[!]' : '[✓]';
    const msgLines = wrapLines(MESSAGE, Math.max(20, term.cols - 8));
    const mid = Math.floor(term.rows / 2);
    let out = '\x1b[2J\x1b[H\x1b[?25l';
    out += moveCentered(mid - 3, mark.length) + '\x1b[1;38;2;' + ACCENT_RGB + 'm' + mark + '\x1b[0m';
    out += moveCentered(mid - 1, HEADING.length) + '\x1b[1;38;2;' + ACCENT_RGB + 'm' + HEADING + '\x1b[0m';
    for (let i = 0; i < msgLines.length; i++) {
      out += moveCentered(mid + 1 + i, msgLines[i].length) + '\x1b[38;2;214;208;196m' + msgLines[i] + '\x1b[0m';
    }
    const hint = 'Press any key to close';
    out += moveCentered(mid + msgLines.length + 3, hint.length) + '\x1b[38;2;124;140;160m' + hint + '\x1b[0m';
    term.write(out);
    if (crt && typeof crt.refresh === 'function') crt.refresh();
  }

  function renderGifSubtitle() {
    const padded = '  ' + subtitle + '  ';
    let out = '\x1b[2J\x1b[H\x1b[?25l';
    out += moveCentered(term.rows, padded.length) + '\x1b[38;2;255;215;0;48;2;0;0;168m' + padded + '\x1b[0m';
    term.write(out);
    if (crt && typeof crt.refresh === 'function') crt.refresh();
  }

  function renderCurrentTerminal() {
    if (mode === 'gif') {
      renderGifSubtitle();
    } else {
      renderTextBanner();
    }
  }

  // Decode GIF frames explicitly with ImageDecoder so playback never freezes in Chromium.
  let decodedFrames = null;
  let gifTotalDurationMs = 4400;
  let gifStartTime = 0;
  let decodingStarted = false;

  async function ensureGifDecoded() {
    if (decodingStarted || IS_ERROR || !doneGif) return;
    decodingStarted = true;
    if (typeof globalThis.ImageDecoder !== 'function') return;
    try {
      const resp = await fetch(doneGif.getAttribute('src'));
      const buf = await resp.arrayBuffer();
      const decoder = new ImageDecoder({ data: buf, type: 'image/gif' });
      await decoder.tracks.ready;
      const track = decoder.tracks.selectedTrack;
      const count = track ? track.frameCount : 0;
      const frames = [];
      let total = 0;
      for (let i = 0; i < count; i++) {
        const res = await decoder.decode({ frameIndex: i });
        const durMs = Math.max(20, Math.round((res.image.duration || 80000) / 1000));
        const fc = document.createElement('canvas');
        fc.width = res.image.displayWidth;
        fc.height = res.image.displayHeight;
        fc.getContext('2d').drawImage(res.image, 0, 0);
        res.image.close();
        frames.push({ canvas: fc, startMs: total, durMs });
        total += durMs;
      }
      if (frames.length > 0) {
        decodedFrames = frames;
        gifTotalDurationMs = Math.max(100, total);
      }
    } catch (_) {
      decodedFrames = null;
    }
  }

  function currentGifSource() {
    if (decodedFrames && decodedFrames.length > 0) {
      const elapsed = ((performance.now() - gifStartTime) %% gifTotalDurationMs + gifTotalDurationMs) %% gifTotalDurationMs;
      for (let i = decodedFrames.length - 1; i >= 0; i--) {
        if (elapsed >= decodedFrames[i].startMs) {
          return decodedFrames[i].canvas;
        }
      }
      return decodedFrames[0].canvas;
    }
    if (doneGif && doneGif.complete && doneGif.naturalWidth > 0) {
      return doneGif;
    }
    return null;
  }

  function drawBackground(ctx, targetWidth, targetHeight) {
    if (mode === 'gif') {
      const src = currentGifSource();
      if (src) {
        const iw = src.width || src.naturalWidth;
        const ih = src.height || src.naturalHeight;
        if (iw > 0 && ih > 0) {
          const scale = Math.min(targetWidth / iw, targetHeight / ih);
          const dw = Math.round(iw * scale);
          const dh = Math.round(ih * scale);
          const dx = Math.round((targetWidth - dw) / 2);
          const dy = Math.round((targetHeight - dh) / 2);
          ctx.imageSmoothingEnabled = false;
          ctx.drawImage(src, dx, dy, dw, dh);
        }
      }
    }
    if (Date.now() < flickerUntil) {
      ctx.save();
      ctx.globalAlpha = 0.65;
      ctx.fillStyle = '#c8d6e5';
      for (let y = 0; y < targetHeight; y += 10) {
        if (Math.random() < 0.45) {
          ctx.fillRect(0, y, targetWidth, 3 + Math.random() * 5);
        }
      }
      ctx.restore();
    }
  }

  function runGifLoop() {
    if (shuttingDown || (mode !== 'gif' && Date.now() >= flickerUntil)) {
      gifRaf = 0;
      return;
    }
    if (crt && typeof crt.refresh === 'function') crt.refresh();
    gifRaf = requestAnimationFrame(runGifLoop);
  }

  function startFlicker(midpointFn) {
    flickerUntil = Date.now() + 260;
    if (!gifRaf) runGifLoop();
    later(midpointFn, 120);
  }

  function startSequence() {
    if (sequenceStarted || shuttingDown || IS_ERROR || !doneGif) return;
    sequenceStarted = true;
    const gifSrc = doneGif.getAttribute('src');

    function scheduleGif(delayMs) {
      later(function () {
        if (shuttingDown) return;
        startFlicker(function () {
          if (shuttingDown) return;
          mode = 'gif';
          subtitle = "So it's done?";
          gifStartTime = performance.now();
          if (!decodedFrames) {
            doneGif.setAttribute('src', '');
            doneGif.setAttribute('src', gifSrc);
          }
          renderGifSubtitle();
          if (!gifRaf) runGifLoop();
        });
        later(function () {
          if (shuttingDown) return;
          subtitle = "It's done.";
          renderGifSubtitle();
        }, 2100);
        later(function () {
          if (shuttingDown) return;
          startFlicker(function () {
            if (shuttingDown) return;
            mode = 'text';
            renderTextBanner();
          });
          scheduleGif(2500 + Math.random() * 2500);
        }, 4400);
      }, delayMs);
    }

    // Start the initial 2.5s countdown after CRT boot/power-on completes.
    scheduleGif(2500);
  }

  term.onResize(renderCurrentTerminal);
  renderTextBanner();

  if (globalThis.MohabbatCRT && typeof globalThis.MohabbatCRT.start === 'function' && WebglAddonCtor) {
    crt = globalThis.MohabbatCRT.start({
      terminal: term,
      fitAddon,
      root,
      terminalContainer,
      dependencies: {
        WebglAddon: WebglAddonCtor,
        document,
        drawBackground,
        onPowerOn: startSequence
      }
    });
    if (crt && typeof crt.powerOn === 'function') crt.powerOn();
  }

  // Intercept virtual keyboard input and physical keys to close + power off.
  term.input = triggerShutdown;
  window.addEventListener('keydown', triggerShutdown);

  if (IS_ERROR || !doneGif) return;

  ensureGifDecoded();
  // Safety fallback if WebGL2 falls back and onPowerOn never fires.
  later(startSequence, 4500);
})();
</script>
</body>
</html>`,
		html.EscapeString(title),
		templates.XtermCSS,
		hiddenGIF,
		safeScript(templates.XtermJS),
		safeScript(templates.AddonFitJS),
		safeScript(templates.AddonWebglJS),
		safeScript(templates.BrowserCRTJS),
		errorFlag,
		accentRGB,
		string(headingJSON),
		string(messageJSON),
	)
}
