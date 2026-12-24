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
		hiddenGIF = fmt.Sprintf(`<img id="done-gif" src="%s" alt="" aria-hidden="true" style="position:fixed;left:-9999px;top:0;width:1px;height:1px;opacity:0.01;pointer-events:none;">`, gifDataURI)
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

  const FONT_FAMILY = 'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace';

  function drawTextScreen() {
    const W = screenCanvas.width;
    const H = screenCanvas.height;
    sctx.fillStyle = '#07090e';
    sctx.fillRect(0, 0, W, H);

    // Subtle double-line mark & centered terminal text matching Kabibi's CRT tone.
    const mark = IS_ERROR ? '!' : '✓';
    sctx.textAlign = 'center';
    sctx.textBaseline = 'middle';

    sctx.strokeStyle = ACCENT;
    sctx.lineWidth = 3;
    sctx.beginPath();
    sctx.arc(W / 2, H * 0.34, 40, 0, Math.PI * 2);
    sctx.stroke();

    sctx.fillStyle = ACCENT;
    sctx.font = 'bold 44px ' + FONT_FAMILY;
    sctx.fillText(mark, W / 2, H * 0.34 + 2);

    sctx.font = 'bold 38px ' + FONT_FAMILY;
    sctx.fillText(HEADING, W / 2, H * 0.50);

    sctx.fillStyle = '#d6d0c4';
    sctx.font = '24px ' + FONT_FAMILY;
    wrapCanvasText(MESSAGE, W / 2, H * 0.60, W * 0.78, 34);

    sctx.fillStyle = '#7c8ca0';
    sctx.font = '20px ' + FONT_FAMILY;
    sctx.fillText('PRESS ANY KEY TO CLOSE', W / 2, H * 0.78);
  }

  function wrapCanvasText(text, cx, startY, maxW, lineH) {
    const words = String(text || '').split(/\s+/);
    let line = '';
    let y = startY;
    for (const w of words) {
      const test = line ? line + ' ' + w : w;
      if (sctx.measureText(test).width > maxW && line) {
        sctx.fillText(line, cx, y);
        line = w;
        y += lineH;
      } else {
        line = test;
      }
    }
    if (line) sctx.fillText(line, cx, y);
  }

  function drawGifScreen() {
    const W = screenCanvas.width;
    const H = screenCanvas.height;
    sctx.fillStyle = '#07090e';
    sctx.fillRect(0, 0, W, H);

    if (doneGif && doneGif.complete && doneGif.naturalWidth > 0) {
      const iw = doneGif.naturalWidth;
      const ih = doneGif.naturalHeight;
      const scale = Math.min(W / iw, H / ih);
      const dw = Math.round(iw * scale);
      const dh = Math.round(ih * scale);
      const dx = Math.round((W - dw) / 2);
      const dy = Math.round((H - dh) / 2);
      sctx.imageSmoothingEnabled = false;
      sctx.drawImage(doneGif, dx, dy, dw, dh);
    }

    // Terminal subtitle row on the bottom row inside the WebGL texture plane:
    // gold yellow (#ffd700) on classic blue (#0000a8), one line high, 2 spaces padding each side.
    const rowH = Math.round(H / 20);
    const fontSize = Math.round(rowH * 0.68);
    sctx.font = fontSize + 'px ' + FONT_FAMILY;
    sctx.textAlign = 'center';
    sctx.textBaseline = 'middle';
    const text = '  ' + subtitle + '  ';
    const tw = Math.ceil(sctx.measureText(text).width);
    const bx = Math.round((W - tw) / 2);
    const by = H - rowH - Math.round(rowH * 0.4);
    sctx.fillStyle = '#0000a8';
    sctx.fillRect(bx, by, tw, rowH);
    sctx.fillStyle = '#ffd700';
    sctx.fillText(text, W / 2, by + rowH / 2 + 1);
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

  const gifSrc = doneGif.getAttribute('src');
  function scheduleGif(delayMs) {
    later(function () {
      if (shuttingDown) return;
      startFlicker(function () {
        if (shuttingDown) return;
        mode = 'gif';
        subtitle = "So it's done?";
        doneGif.setAttribute('src', '');
        doneGif.setAttribute('src', gifSrc);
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
