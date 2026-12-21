# `ocr4`

Edge-native two-phase OCR pipeline in Go using `ai.Interpreter` (TFLite) and `ai.Engine` (LiteRT-LM Gemma 4).

## Pipeline

1. **Phase 1 — Detection & Recognition (`ocr.go`, `preprocess.go`, `imaging.go`):**
   - **CRAFT text detection:** Extracts character region (`score_text`, threshold `CRAFTLowText = 0.35`, peak `CRAFTTextThreshold = 0.50`) and affinity (`score_link`, `CRAFTLinkThreshold = 0.20`) maps, filters small components (`DBMinArea = 30`), and expands bounding boxes via Minkowski unclipping (`UnclipRatio = 1.6`). Thresholds are tuned below natural-image defaults for dimly-lit monospace terminal screenshots.
   - **EasyOCR `english_g2` CRNN/SVTR recognition:** Resizes cropped lines to `RecHeight = 64` and decodes CTC logits over the 96-character `enCharset` (blank at index 0), calibrating per-line confidence with Platt scaling (`PlattA`, `PlattB`).
2. **Phase 2 — Selective LLM Refinement (`refine.go`):**
   - Lines scoring at or above `ConfidenceThreshold = 0.90` print immediately; lines below threshold are refined through Gemma 4 (`ai.Engine`) using optional surrounding document context (`-doc-context`) and printed as soon as refinement completes.
3. **Asset Setup (`assets.go`):** Downloads and validates the LiteRT-LM runtime wheel, Gemma 4 model, and TFLite detection/recognition models automatically on first run.
