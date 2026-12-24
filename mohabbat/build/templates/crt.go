package templates

import _ "embed"

// BrowserCRTJS is the canonical Kabibi WebGL2 CRT emulator script.
//
//go:embed browser-crt.js
var BrowserCRTJS string
