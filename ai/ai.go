// Package ai is a clean, idiomatic Go API for local LiteRT-LM model
// interaction. It fully encapsulates purego, C-pointers, WASI pointer math,
// and the LiteRT JSON schema, exposing high-level LLM (Engine/Conversation)
// and generic vision (Interpreter) primitives.
package ai

import (
	"context"
	"fmt"
	"sync"
)

// ModelInfo provides introspection into a LiteRT-LM file's capabilities.
type ModelInfo struct {
	// MaxContextTokens is the runtime-reported context size. For dynamic-context
	// models, it may be the default allocation size rather than a hard maximum.
	MaxContextTokens        int
	IsDynamicContext        bool
	SupportsThinking        bool
	SupportsFunctionCalling bool
	SupportedBackends       []string
}

// LoadModelInfo inspects a .litertlm file and extracts its capabilities,
// context limits, and supported backends without initializing the full engine.
func LoadModelInfo(libPath, modelPath string) (*ModelInfo, error) {
	return loadModelInfoImpl(libPath, modelPath)
}

// Engine is a loaded LiteRT-LM model ready to spawn conversations.
type Engine struct {
	impl *engineImpl
}

// EngineOptions configures optional LiteRT-LM engine initialization settings.
type EngineOptions struct {
	MaxTokens           int
	SelectedSignatures  []string
	SpeculativeLenience *float32
}

// NewEngine loads the native runtime library and model, selecting a backend
// (e.g. "gpu", "npu", "cpu", "auto" or ""). If maxTokens > 0, it overrides the default KV cache size.
func NewEngine(libPath, modelPath, backend string, maxTokens int) (*Engine, error) {
	return NewEngineWithOptions(libPath, modelPath, backend, EngineOptions{MaxTokens: maxTokens})
}

// NewEngineWithOptions loads the native runtime library and model with explicit EngineOptions.
func NewEngineWithOptions(libPath, modelPath, backend string, opts EngineOptions) (*Engine, error) {
	impl, err := newEngineImpl(libPath, modelPath, backend, opts)
	if err != nil {
		return nil, err
	}
	return &Engine{impl: impl}, nil
}

// Close releases the engine. It is safe to call multiple times.
func (e *Engine) Close() {
	if e != nil && e.impl != nil {
		e.impl.Close()
	}
}

// Backend returns the active LiteRT-LM backend name ("gpu", "npu", "cpu") used by the engine.
func (e *Engine) Backend() string {
	if e == nil || e.impl == nil {
		return ""
	}
	return e.impl.backendName
}

// ModelPath returns the path or URL of the model loaded into the engine.
func (e *Engine) ModelPath() string {
	if e == nil || e.impl == nil {
		return ""
	}
	return e.impl.modelPath
}

// MaxTokens returns the configured KV-cache context token limit for the engine.
func (e *Engine) MaxTokens() int {
	if e == nil || e.impl == nil {
		return 0
	}
	return e.impl.maxTokens
}

// Interpreter is a loaded TFLite model for generic/vision inference.
type Interpreter struct {
	impl *interpreterImpl
}

// NewInterpreter loads the TFLite C runtime library and the given model.
func NewInterpreter(libPath, modelPath string) (*Interpreter, error) {
	impl, err := newInterpreterImpl(libPath, modelPath)
	if err != nil {
		return nil, err
	}
	return &Interpreter{impl: impl}, nil
}

// SetInput copies float32 data into input tensor at index.
func (i *Interpreter) SetInput(index int, data []float32) error {
	return i.impl.SetInput(index, data)
}

// GetOutput returns the float32 data and shape of output tensor at index.
func (i *Interpreter) GetOutput(index int) ([]float32, []int32, error) {
	return i.impl.GetOutput(index)
}

// Invoke runs inference over the currently set inputs.
func (i *Interpreter) Invoke() error {
	return i.impl.Invoke()
}

// Close releases the interpreter. It is safe to call multiple times.
func (i *Interpreter) Close() {
	if i != nil && i.impl != nil {
		i.impl.Close()
	}
}

// Embedder is a loaded LiteRT-LM EmbeddingEngine model (e.g. EmbeddingGemma 2)
// ready to compute float32 vector representations of PromptParts.
type Embedder struct {
	mu        sync.Mutex
	impl      *embedderImpl
	modelPath string
	active    int
	closing   bool
}

// NewEmbedder loads the native runtime library and embedding model, selecting a
// backend (e.g. "gpu", "npu", "cpu", "auto" or "").
func NewEmbedder(libPath, modelPath, backend string) (*Embedder, error) {
	impl, err := newEmbedderImpl(libPath, modelPath, backend)
	if err != nil {
		return nil, err
	}
	return &Embedder{impl: impl, modelPath: modelPath}, nil
}

func (e *Embedder) CacheIdentity() string {
	if e == nil {
		return ""
	}
	return "litert:" + e.modelPath
}

// Backend returns the active LiteRT-LM backend name ("gpu", "npu", or "cpu").
func (e *Embedder) Backend() string {
	if e == nil || e.impl == nil {
		return ""
	}
	return e.impl.backendName
}

// SupportsBatch reports whether the active embedder backend performs true
// batched inference instead of the compatibility fallback.
func (e *Embedder) SupportsBatch() bool {
	if e == nil {
		return false
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.impl == nil || e.closing {
		return false
	}
	_, ok := e.impl.backend.(batchEmbedderBackend)
	return ok
}

func (e *Embedder) acquire() (*embedderImpl, error) {
	if e == nil {
		return nil, ErrClosed
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.impl == nil || e.closing {
		return nil, ErrClosed
	}
	e.active++
	return e.impl, nil
}

func (e *Embedder) release() {
	e.mu.Lock()
	e.active--
	var closeImpl *embedderImpl
	if e.closing && e.active == 0 {
		closeImpl = e.impl
		e.impl = nil
	}
	e.mu.Unlock()
	if closeImpl != nil {
		closeImpl.Close()
	}
}

// Embed computes a normalized float32 embedding vector for the given PromptParts.
func (e *Embedder) Embed(parts []PromptPart) ([]float32, error) {
	impl, err := e.acquire()
	if err != nil {
		return nil, err
	}
	defer e.release()
	return impl.Embed(parts)
}

// EmbedBatchContext computes one vector per PromptPart, preserving input order.
func (e *Embedder) EmbedBatchContext(ctx context.Context, parts []PromptPart) ([][]float32, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	impl, err := e.acquire()
	if err != nil {
		return nil, err
	}
	defer e.release()

	if _, ok := impl.backend.(batchEmbedderBackend); ok {
		vectors, err := impl.EmbedBatch(parts)
		if err != nil {
			return nil, err
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		return vectors, nil
	}

	vectors := make([][]float32, len(parts))
	for i, part := range parts {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		vector, err := impl.Embed([]PromptPart{part})
		if err != nil {
			return nil, fmt.Errorf("ai: embed batch item %d: %w", i, err)
		}
		vectors[i] = vector
	}
	return vectors, nil
}

// Close prevents new embedding calls and releases the engine after any in-flight
// calls finish. It is safe to call multiple times and does not wait for embeds.
func (e *Embedder) Close() {
	if e == nil {
		return
	}
	e.mu.Lock()
	if e.closing {
		e.mu.Unlock()
		return
	}
	e.closing = true
	if e.active > 0 {
		e.mu.Unlock()
		return
	}
	impl := e.impl
	e.impl = nil
	e.mu.Unlock()
	if impl != nil {
		impl.Close()
	}
}
