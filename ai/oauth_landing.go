package ai

import (
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html"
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
	accent := "#4ce896"
	if isError {
		accent = "#f09082"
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

	return fmt.Sprintf(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="dark">
<title>%s</title>
<style>
  html, body {
    margin: 0;
    padding: 0;
    width: 100%%;
    height: 100%%;
    overflow: hidden;
    background: #07090e;
    font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
  }
  #crt-root {
    position: relative;
    width: 100%%;
    height: 100%%;
  }
  #terminal-fallback {
    display: flex;
    align-items: center;
    justify-content: center;
    background: #07090e;
  }
  #screen-canvas {
    width: 100%%;
    height: 100%%;
    object-fit: contain;
    display: block;
  }
</style>
</head>
<body>
<div id="crt-root">
  <div id="terminal-fallback">
    <canvas id="screen-canvas" width="1152" height="720"></canvas>
  </div>
</div>
%s
<script>%s</script>
<script>
(function () {
  'use strict';
  const IS_ERROR = %s;
  const ACCENT = %q;
  const HEADING = %s;
  const MESSAGE = %s;

  const root = document.getElementById('crt-root');
  const terminalContainer = document.getElementById('terminal-fallback');
  const screenCanvas = document.getElementById('screen-canvas');
  const sctx = screenCanvas.getContext('2d', { alpha: false });
  const doneGif = document.getElementById('done-gif');

  const renderListeners = [];
  function notifyRender() {
    for (const fn of renderListeners) {
      try { fn(); } catch (_) {}
    }
  }

  let shuttingDown = false;
  let mode = 'text'; // 'text' | 'gif'
  let subtitle = "So it's done?";
  let flickerAlpha = 0;
  let flickerUntil = 0;
  let gifRaf = 0;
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

  const fakeTerminal = {
    cols: 72,
    rows: 20,
    element: terminalContainer,
    options: { theme: { background: '#07090e', foreground: '#e8e2d5' } },
    resize(c, r) { this.cols = c; this.rows = r; },
    input() { triggerShutdown(); },
    focus() {},
    loadAddon() {},
    hasSelection() { return false; },
    buffer: { active: null },
    _core: {
      _renderService: {
        dimensions: { device: { canvas: screenCanvas } },
        onRender(fn) {
          renderListeners.push(fn);
          return {
            dispose() {
              const idx = renderListeners.indexOf(fn);
              if (idx >= 0) renderListeners.splice(idx, 1);
            }
          };
        }
      }
    }
  };

  class FakeWebglAddon {
    constructor() { this._renderer = { _canvas: screenCanvas }; }
    onContextLoss() { return { dispose() {} }; }
    dispose() {}
  }

  const FONT_FAMILY = 'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", monospace';

  // Exact terminal cell grid matching MohabbatCRT (72x20 reference grid).
  function gridMetrics() {
    const cols = Math.max(20, fakeTerminal.cols || 72);
    const rows = Math.max(10, fakeTerminal.rows || 20);
    const W = screenCanvas.width;
    const H = screenCanvas.height;
    return {
      cols,
      rows,
      W,
      H,
      cellW: W / cols,
      cellH: H / rows,
      fontSize: Math.max(12, Math.floor((H / rows) * 0.68))
    };
  }

  function drawGridText(m, row, startCol, text, fg, bg, bold) {
    if (row < 0 || row >= m.rows) return;
    sctx.font = (bold ? 'bold ' : '') + m.fontSize + 'px ' + FONT_FAMILY;
    sctx.textAlign = 'center';
    sctx.textBaseline = 'middle';
    const y = row * m.cellH;
    const chars = Array.from(text);
    if (bg) {
      sctx.fillStyle = bg;
      sctx.fillRect(Math.floor(startCol * m.cellW), Math.floor(y), Math.ceil(chars.length * m.cellW), Math.ceil(m.cellH));
    }
    sctx.fillStyle = fg;
    for (let i = 0; i < chars.length; i++) {
      const c = startCol + i;
      if (c < 0 || c >= m.cols) continue;
      sctx.fillText(chars[i], (c + 0.5) * m.cellW, y + m.cellH * 0.5 + 1);
    }
  }

  function drawCenteredGridText(m, row, text, fg, bg, bold) {
    const chars = Array.from(text);
    const startCol = Math.floor((m.cols - chars.length) / 2);
    drawGridText(m, row, startCol, text, fg, bg, bold);
  }

  function wrapGridLines(text, maxCols) {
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

  function drawTextScreen() {
    const m = gridMetrics();
    sctx.fillStyle = '#07090e';
    sctx.fillRect(0, 0, m.W, m.H);

    const mark = IS_ERROR ? '[!]' : '[✓]';
    const mid = Math.floor(m.rows / 2);
    drawCenteredGridText(m, mid - 4, mark, ACCENT, null, true);
    drawCenteredGridText(m, mid - 2, HEADING, ACCENT, null, true);

    const msgLines = wrapGridLines(MESSAGE, Math.max(20, m.cols - 8));
    for (let i = 0; i < msgLines.length; i++) {
      drawCenteredGridText(m, mid + i, msgLines[i], '#d6d0c4', null, false);
    }
    drawCenteredGridText(m, mid + msgLines.length + 2, 'Press any key to close', '#7c8ca0', null, false);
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

  function drawGifScreen() {
    const m = gridMetrics();
    sctx.fillStyle = '#07090e';
    sctx.fillRect(0, 0, m.W, m.H);

    const src = currentGifSource();
    if (src) {
      const iw = src.width || src.naturalWidth;
      const ih = src.height || src.naturalHeight;
      if (iw > 0 && ih > 0) {
        const scale = Math.min(m.W / iw, m.H / ih);
        const dw = Math.round(iw * scale);
        const dh = Math.round(ih * scale);
        const dx = Math.round((m.W - dw) / 2);
        const dy = Math.round((m.H - dh) / 2);
        sctx.imageSmoothingEnabled = false;
        sctx.drawImage(src, dx, dy, dw, dh);
      }
    }

    // Exact terminal subtitle row on the bottom row inside the WebGL texture plane:
    // gold yellow (#ffd700) on classic blue (#0000a8), one cell high, 2 spaces each side.
    drawCenteredGridText(m, m.rows - 1, '  ' + subtitle + '  ', '#ffd700', '#0000a8', false);
  }

  function drawFlickerOverlay() {
    if (flickerAlpha <= 0) return;
    const W = screenCanvas.width;
    const H = screenCanvas.height;
    sctx.save();
    sctx.globalAlpha = flickerAlpha;
    sctx.fillStyle = '#c8d6e5';
    for (let y = 0; y < H; y += 10) {
      if (Math.random() < 0.45) {
        sctx.fillRect(0, y, W, 3 + Math.random() * 5);
      }
    }
    sctx.restore();
  }

  function drawCurrent() {
    if (mode === 'gif') {
      drawGifScreen();
    } else {
      drawTextScreen();
    }
    if (Date.now() < flickerUntil) {
      flickerAlpha = 0.65;
      drawFlickerOverlay();
    } else {
      flickerAlpha = 0;
    }
    notifyRender();
  }

  function runGifLoop() {
    if (shuttingDown || mode !== 'gif') {
      gifRaf = 0;
      return;
    }
    drawCurrent();
    gifRaf = requestAnimationFrame(runGifLoop);
  }

  function startFlicker(midpointFn) {
    flickerUntil = Date.now() + 260;
    const step = () => {
      if (shuttingDown) return;
      drawCurrent();
      if (Date.now() < flickerUntil) {
        requestAnimationFrame(step);
      } else {
        drawCurrent();
      }
    };
    requestAnimationFrame(step);
    later(midpointFn, 120);
  }

  drawTextScreen();
  if (globalThis.MohabbatCRT && typeof globalThis.MohabbatCRT.start === 'function') {
    crt = globalThis.MohabbatCRT.start({
      terminal: fakeTerminal,
      fitAddon: { fit() {} },
      root,
      terminalContainer,
      dependencies: { WebglAddon: FakeWebglAddon, document }
    });
    if (crt && typeof crt.powerOn === 'function') crt.powerOn();
  }
  window.addEventListener('keydown', triggerShutdown);

  if (IS_ERROR || !doneGif) return;

  ensureGifDecoded();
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
        if (!gifRaf) runGifLoop();
      });
      later(function () {
        if (shuttingDown) return;
        subtitle = "It's done.";
      }, 2100);
      later(function () {
        if (shuttingDown) return;
        startFlicker(function () {
          if (shuttingDown) return;
          mode = 'text';
          if (gifRaf) { cancelAnimationFrame(gifRaf); gifRaf = 0; }
          drawCurrent();
        });
        scheduleGif(2500 + Math.random() * 2500);
      }, 4400);
    }, delayMs);
  }

  // First transition after 2.5s; subsequent text intervals are random 2.5s-5s.
  scheduleGif(2500);
})();
</script>
</body>
</html>`,
		html.EscapeString(title),
		hiddenGIF,
		templates.BrowserCRTJS,
		errorFlag,
		accent,
		string(headingJSON),
		string(messageJSON),
	)
}
