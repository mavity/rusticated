# Providers, Runtimes & Asset Catalog

## 1. LiteRT-LM Runtime Contract (`0.20.1`)

Verified against `ai/assets/assets.go`:

- **Pinned release & ABI check:** `PinnedLiteRTLMVersion = "0.20.1"` (PyPI endpoint `https://pypi.org/pypi/litert-lm-api/json`; filter `data.Releases[PinnedLiteRTLMVersion]` and cached wheel versions to exact equality). C API compatibility is enforced via `litert_lm_get_api_version`.
- **Process-specific wheel matrix:**
  - Native desktop supports published wheels for Windows x64, Linux x64/arm64 (`manylinux_2_27`, glibc ≥ 2.27), and macOS arm64. Native Windows ARM64, Intel macOS, and Android have no supported wheel path and return an explicit unsupported-platform error.
  - Rusticated Windows ARM64 may load the Windows x64 wheel because `dload` inspects PE machine type and selects the embedded `dload-windows-amd64.exe` worker under Windows x64 emulation. Native selection never uses that exception.
- **Keep distributions distinct:** `litert-lm-api` provides the LiteRT-LM library (`litert-lm.dll` / `liblitert-lm.so` / `liblitert-lm.dylib`), not `ai-edge-litert`'s standalone `libLiteRt`.
- **OCR `TfLite*` symbol boundary:** The Windows x64 `litert-lm.dll` exports `TfLite*` symbols used by `ai.Interpreter`. The published Linux and macOS `liblitert-lm` libraries export `litert_lm_*` only and zero `TfLite*` symbols.
- **NPU / accelerator fallback:** Prefer NPU (supplying `litert_lm_engine_settings_set_litert_dispatch_lib_dir` for Intel/OpenVINO dispatch on Windows when present), then GPU, then CPU; report the resolved backend because model metadata alone does not establish accelerator availability.
- **WebGPU backend (`ai/backend_web_rusticated.go`):** `-web.litertlm` chat bundles are compiled for WebGPU shader execution via `Backend.GPU_ARTISAN` (falling back to `Backend.GPU`, never forcing `Backend.CPU`, because web bundles lack `TF_LITE_PREFILL_DECODE` CPU submodels). Browser EmbeddingGemma requests `Backend.GPU`.

## 2. Local Model Catalog & Mirrors

| Tier ID | Display Name | Native Bytes | WebGPU Bytes | Browser | Recommended RAM / VRAM |
| --- | --- | ---: | ---: | --- | --- |
| `gemma-4-e2b` | Gemma 4 E2B | `2,588,147,712` | `2,008,432,640` | Yes | 4 GiB / 2 GiB |
| `gemma-4-e4b` | Gemma 4 E4B | `3,659,530,240` | `2,969,059,328` | Yes | 8 GiB / 4 GiB |
| `gemma-4-12b` | Gemma 4 12B | `6,883,278,368` | `5,986,074,624` | Yes | 16 GiB / 8 GiB |
| `gemma-4-26b-a4b` | Gemma 4 26B MoE | `15,786,524,672` | `15,786,524,672` | No | 24 GiB / 16 GiB |
| `gemma-4-31b` | Gemma 4 31B | `19,217,989,632` | `19,217,989,632` | No | 32 GiB / 24 GiB |

- **Default constants (`ai/assets/assets.go`):** `DefaultLLMModelSize = 2588147712`, `DefaultWebLLMModelSize = 2008432640`, `DefaultEmbeddingModelSize = 164626432` (`embeddinggemma-2-text-270m.litertlm`).
- **Mirror fallback:** Models prefer Hugging Face; native LiteRT-LM wheels prefer PyPI. On failure, `ai/assets` falls back to `https://assets.kabi.bi/` and `https://assets.kabi.bi/gemma4/` (using a mirror `HEAD` request to size the pinned wheel if PyPI metadata is unavailable). Model fallback also applies to browser streams (requiring CORS on the asset domain). Browser JS runtime comes from jsDelivr.
- **Hardware calibration:** Native and Rusticated `AbiPlatformInfo.memory_slots` inform advisory tier recommendations without blocking user overrides.

## 3. Runtime Guarantees & Embedding Policy

1. **Explicit local-download consent:** An unconfigured runner prompts before fetching the runtime wheel, model, or embedding model, showing only remaining uncached transfer bytes and the cache directory. Browser cache checks pass only cache status and byte count to Go (model bytes remain binary).
2. **Cloud setup downloads no local weights:** Credentials are validated against the provider's model-list endpoint before saving.
3. **Explicit failures:** Download, config, auth, browser network, and CORS errors propagate to the caller with no silent native-transport fallback.
4. **Policy-directed embeddings:**
   - Local sessions (including browser-local) always initialize the bundled local embedder. Older local configs lacking the embedding-consent version re-run setup before assets are downloaded.
   - Remote sessions (OpenAI, OpenRouter, Gemini) use provider-matched remote embedding APIs only, preferring the provider's designated model (or cheapest model when availability and price are known). Unsupported providers, missing credentials, or indeterminate catalogs leave remote sessions without an embedder—never falling back to a local or third-party provider.
   - Embedding failures return explicitly to semantic-search callers rather than silently becoming lexical results.
