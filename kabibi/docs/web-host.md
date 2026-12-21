# HTML Hosting & Super-Demo WebGL2 Display

For mounting `KabibiBrowser.mount(options)`, directory mounting (`/mount`), and browser test commands, see [browser/README.md](../browser/README.md). For the polyglot HTML5 layout and loader boot sequence, see [mohabbat/docs/html.md](../../mohabbat/docs/html.md).

## 1. Display Modes & Mounting Contract

- **Default embedded mode:** Mounts normal `xterm.js` (`FitAddon` + `UnicodeGraphemesAddon`, `allowProposedApi: true`, `customGlyphs: true`, `rescaleOverlappingGlyphs: true`, `activeVersion = '15-graphemes'`) inside the caller's parent (`options.parent` → `options.parentId` → `#kabibi-terminal` → newly created fixed full-viewport host). Existing caller-owned parents are never resized or restyled.
- **Super-demo WebGL2 mode (`browser-crt.js`):** Opt-in when embedded (`window.__super_demo__ = true` or `mode: 'super-demo'`), and default for standalone HTML vegetables unless `?flat` / `?super_demo=0` is passed. Rejects software renderers (`swiftshader|software rasterizer|llvmpipe`) via `WEBGL_debug_renderer_info` and listens for `webglcontextlost`; on failure or context loss, falls back to direct-to-DOM `xterm.js` on the same `Terminal` instance with zero loss of guest state.

## 2. Naked WebGL2 Rendering Pipeline (Zero Three.js)

1. **Off-screen terminal capture:** Uses pinned `@xterm/xterm` `WebglAddon(true)` (`preserveDrawingBuffer: true`, reading private `WebglRenderer._canvas` and `RenderService.onRender`), crops to the actual render viewport, substitutes exact `🐚︎` (`\u{1F41A}\uFE0E`) cells with the tinted vector Kabibi logo, applies warm sepia (`sepia(40%) saturate(1.05)`), upscales 2×, darkens every 4th row for scanlines, and uploads to `screenTex` (`SRGB8_ALPHA8`).
2. **Explicit WebGL2 resource layout** (all GLSL ES 3.00 `#version 300 es`, deterministically deleted in `disposeScene()`):

   | Resource | WebGL2 Type & Format | Purpose |
   | --- | --- | --- |
   | `screenTex` | `WebGLTexture` (`SRGB8_ALPHA8`, `LINEAR`) | Uploaded from `textureCanvas` via `gl.texSubImage2D` when dirty |
   | `sceneFbo` | `WebGLFramebuffer` | Pass 1 target: curved CRT + thick glass + reflection |
   | `sceneColorTex` | `WebGLTexture` (`SRGB8_ALPHA8`, `LINEAR`, `CLAMP_TO_EDGE`) | Color attachment 0 of `sceneFbo` |
   | `sceneDepthTex` | `WebGLTexture` (`DEPTH_COMPONENT24`, `NEAREST`, `CLAMP_TO_EDGE`) | Depth attachment of `sceneFbo`, sampled by Pass 2 & Pass 3 DoF |
   | `blurFbo` / `blurColorTex` | `WebGLFramebuffer` + `SRGB8_ALPHA8` | Pass 2 target (horizontal 13-tap Gaussian blur) |
   | `crtVao` / `crtVbo` / `crtIbo` | VAO + VBO + IBO | 96×56 parametric grid in $[-1, 1]^2$ |
   | `quadVao` | VAO | Fullscreen quad for Pass 2 & Pass 3 post-processing |
   | `crtProgram`, `blurHProgram`, `blurVProgram` | `WebGLProgram` | Unified CRT/optics pass + separable DoF blur passes |

3. **Curved paraboloid & thick-glass optics (`crtProgram`):**
   - Surface equation: $z(x, y) = -k_z \left((2x/W)^2 + a_y (2y/H)^2\right)$ with $k_z = 0.24$, $a_y = 0.72$.
   - Leaded faceplate glass ($\eta_G \approx 1.52$, thickness $d \approx 0.036$): tangent-frame 3D Snell refraction ($\mathbf{T}_{\parallel} = \mathbf{T} + \cos\theta_t \mathbf{N}_{\text{out}}$), subtle Newtonian chromatic dispersion ($\eta_R < \eta_G < \eta_B$, $\delta_{\text{disp}} \approx 0.028\text{–}0.065$), and outward curvature-directed 12-tap multi-ring blurred internal phosphor glyph halation (radius ~6–18 texels).
   - **Coupled dual 3D pendulum light rig** (oscillating over `REFLECTION_PERIOD_MS`, left-close $Z \approx 2.2$ to right-far $Z \approx 5.2\text{–}6.0$):
     $$\phi(t) = \frac{(t \bmod T)}{T} \cdot 2\pi, \quad \Delta_{\text{offset}}(t) = 1.2\sin(\phi(t)), \quad s_{\text{right}}(t) = \text{clamp}\!\left(\frac{\Delta_{\text{offset}}(t)+1.2}{2.4}, 0, 1\right)$$
     $$L_x(t) = L_{x0} + \Delta_{\text{offset}}(t)\cdot W, \quad L_y(t) = L_{y0}, \quad L_z(t) = Z_{\text{base}}\cdot(0.95 + 1.55\,s_{\text{right}}(t)^2)$$
     Primary vertically elongated 3D ellipsoid sub-surface diffuser + secondary crisper outer-surface dielectric Fresnel accent sphere ($R_S \approx 0.55$).
4. **Analytical pointer mapping & focal bounds (zero per-frame allocations):** Ray-paraboloid intersection solves one scalar quadratic $At^2 + Bt + C = 0$ (<20 FLOPs, replacing triangle raycasting). `farthestDistance` is checked at corners; `nearestDistance` uses coarse-to-fine refinement around lower-right `(+W/2, -H/2)`.
5. **Separable Gaussian DoF blur (`blurHProgram`, `blurVProgram`):** Two-pass 13-tap linear-light blur stored in sRGB `RGBA8` intermediate targets (max 8 px radius, squared distance falloff from lower-right focal point), tone-mapped to sRGB.

## 3. Power Animation & On-Screen Keyboard

- **Power sequence:** Power-on starts ≥800 ms after the first completed WebGL frame (centre glow → ~1200 ms vertical flare reveal). Host exit / `dispose()` waits 500 ms before collapsing the phosphor image to a centre line and fading dot (~800 ms + 1 s fade)—**only** when an interactive session consumed stdin (one-shot CLI vegetables remain lit).
- **On-screen keyboard:** Sculpted IBM-PC-inspired SVG keycaps (`Ctrl` sticky toggle with Kabibi logo, `Esc`, `Tab`, arrows, `F1`–`F12`; 1 row wide, 2 rows compact breaking after `F6`), physical key-depression feedback, dark-plastic grille, top-edge reflection synced with the 5-minute pendulum, visual-viewport tracking, and safe-area insets.
