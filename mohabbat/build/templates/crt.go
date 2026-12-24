package templates

import _ "embed"

// BrowserCRTJS is the canonical Kabibi WebGL2 CRT emulator script.
//
//go:embed browser-crt.js
var BrowserCRTJS string

// Vendored xterm.js assets shared by Kabibi HTML and the OAuth landing page.
//
//go:embed xterm/xterm.css
var XtermCSS string

//go:embed xterm/xterm.js
var XtermJS string

//go:embed xterm/addon-fit.js
var AddonFitJS string

//go:embed xterm/addon-unicode-graphemes.js
var AddonUnicodeGraphemesJS string

//go:embed xterm/addon-webgl.js
var AddonWebglJS string
