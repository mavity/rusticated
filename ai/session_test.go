package ai

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestCanonicalHistorySurvivesCompaction(t *testing.T) {
	s := &Session{
		compactionLimit: 4096,
		compressor: func(context.Context, string, string) (string, error) {
			return "summary of old exchange", nil
		},
	}
	raw := []PromptPart{
		{Role: RoleUser, Text: "old question"},
		{Role: RoleModel, Text: "old answer"},
		{Role: RoleUser, Text: "recent question 1"},
		{Role: RoleModel, Text: "recent answer 1"},
		{Role: RoleUser, Text: "recent question 2"},
		{Role: RoleModel, Text: "recent answer 2"},
	}
	s.appendHistory(raw...)

	if err := s.compactContext(context.Background(), nil); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(s.CanonicalHistory, raw) {
		t.Fatalf("canonical history changed during compaction:\n got %#v\nwant %#v", s.CanonicalHistory, raw)
	}
	if len(s.CompactedHistory) >= len(raw) {
		t.Fatalf("compacted history was not reduced: %#v", s.CompactedHistory)
	}
	if !strings.Contains(s.CompactedHistory[0].Text, "summary of old exchange") {
		t.Fatalf("compacted history does not include summary: %#v", s.CompactedHistory)
	}

	next := PromptPart{Role: RoleUser, Text: "next question"}
	s.appendHistory(next)
	if got := s.CanonicalHistory[len(s.CanonicalHistory)-1]; !reflect.DeepEqual(got, next) {
		t.Fatalf("canonical history did not append raw next turn: %#v", got)
	}
	if got := s.CompactedHistory[len(s.CompactedHistory)-1]; !reflect.DeepEqual(got, next) {
		t.Fatalf("compacted history did not append next turn: %#v", got)
	}
}

func TestIsContextOverflowError(t *testing.T) {
	cases := []string{
		"LiteRT stream error: INVALID_ARGUMENT: Input token ids are too long. Exceeding the maximum number of tokens allowed: 26439 >= 16001",
		"Prefill input length exceeds available state entries",
		"Max number of tokens reached, context window out of bounds",
	}
	for _, msg := range cases {
		if !isContextOverflowError(fmtError(msg)) {
			t.Fatalf("expected %q to be recognized as context overflow", msg)
		}
	}
}

type fmtError string

func (e fmtError) Error() string { return string(e) }

type captureHistoryBackend struct {
	history []PromptPart
}

func (b *captureHistoryBackend) NewConversation(cfg ConversationConfig) (conversationBackend, error) {
	b.history = append([]PromptPart(nil), cfg.History...)
	return &captureHistoryConversation{}, nil
}

func (*captureHistoryBackend) Close() error { return nil }

type captureHistoryConversation struct{}

func (*captureHistoryConversation) SendStream(context.Context, []PromptPart, func(ModelEvent)) error {
	return nil
}

func (*captureHistoryConversation) Close() error { return nil }

type scriptedSessionBackend struct {
	history      [][]PromptPart
	configs      []ConversationConfig
	createCount  int
	conversation *scriptedSessionConversation
}

func (b *scriptedSessionBackend) NewConversation(cfg ConversationConfig) (conversationBackend, error) {
	b.createCount++
	b.history = append(b.history, append([]PromptPart(nil), cfg.History...))
	b.configs = append(b.configs, cfg)
	if b.conversation == nil {
		b.conversation = &scriptedSessionConversation{}
	}
	return b.conversation, nil
}

func (*scriptedSessionBackend) Close() error { return nil }

type scriptedSessionConversation struct {
	responses [][]ModelEvent
	errors    []error
	sends     [][]PromptPart
	closed    bool
}

func (c *scriptedSessionConversation) SendStream(_ context.Context, parts []PromptPart, onEvent func(ModelEvent)) error {
	index := len(c.sends)
	c.sends = append(c.sends, append([]PromptPart(nil), parts...))
	if index >= len(c.responses) {
		return fmt.Errorf("unexpected model request %d", index+1)
	}
	for _, event := range c.responses[index] {
		onEvent(event)
	}
	if index < len(c.errors) {
		return c.errors[index]
	}
	return nil
}

func (c *scriptedSessionConversation) Close() error {
	c.closed = true
	return nil
}

type retiringSessionBackend struct {
	mu                 sync.Mutex
	histories          [][]PromptPart
	firstEvent         chan struct{}
	retirementStarted  chan struct{}
	retirementFinished chan struct{}
	releaseRetirement  chan struct{}
}

func (b *retiringSessionBackend) NewConversation(cfg ConversationConfig) (conversationBackend, error) {
	b.mu.Lock()
	index := len(b.histories)
	b.histories = append(b.histories, append([]PromptPart(nil), cfg.History...))
	b.mu.Unlock()
	return &retiringSessionConversation{backend: b, first: index == 0}, nil
}

func (*retiringSessionBackend) Close() error { return nil }

type retiringSessionConversation struct {
	backend *retiringSessionBackend
	first   bool
}

func (c *retiringSessionConversation) SendStream(ctx context.Context, _ []PromptPart, onEvent func(ModelEvent)) error {
	if !c.first {
		onEvent(TextEvent{Text: "answer"})
		return nil
	}
	onEvent(TextEvent{Text: "partial"})
	close(c.backend.firstEvent)
	<-ctx.Done()
	close(c.backend.retirementStarted)
	<-c.backend.releaseRetirement
	onEvent(TextEvent{Text: "stale"})
	close(c.backend.retirementFinished)
	return ctx.Err()
}

func (*retiringSessionConversation) Close() error { return nil }

func TestCanceledTurnReturnsBeforeRetirementAndNextTurnUsesCommittedHistory(t *testing.T) {
	backend := &retiringSessionBackend{
		firstEvent:         make(chan struct{}),
		retirementStarted:  make(chan struct{}),
		retirementFinished: make(chan struct{}),
		releaseRetirement:  make(chan struct{}),
	}
	var releaseOnce sync.Once
	releaseRetirement := func() { releaseOnce.Do(func() { close(backend.releaseRetirement) }) }
	defer releaseRetirement()

	var contentMu sync.Mutex
	var content strings.Builder
	session, err := NewSession(SessionConfig{
		Engine: &Engine{impl: &engineImpl{backend: backend}},
		OnContent: func(text string) {
			contentMu.Lock()
			content.WriteString(text)
			contentMu.Unlock()
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		session.Shutdown()
		_ = session.WaitShutdown(context.Background())
	}()
	if err := session.Init(); err != nil {
		t.Fatalf("Init(): %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	firstTurn := make(chan error, 1)
	go func() { firstTurn <- session.RunTurn(ctx, "interrupted prompt") }()
	<-backend.firstEvent
	cancel()

	select {
	case err := <-firstTurn:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("canceled RunTurn() error = %v, want context.Canceled", err)
		}
	case <-time.After(time.Second):
		t.Fatal("canceled RunTurn() waited for retired backend cleanup")
	}
	select {
	case <-backend.retirementStarted:
	case <-time.After(time.Second):
		t.Fatal("retired backend cleanup did not start")
	}

	if err := session.RunTurn(context.Background(), "next prompt"); err != nil {
		t.Fatalf("next RunTurn(): %v", err)
	}
	backend.mu.Lock()
	histories := append([][]PromptPart(nil), backend.histories...)
	backend.mu.Unlock()
	if len(histories) != 2 || len(histories[1]) != 0 {
		t.Fatalf("new conversation history = %#v, want an empty committed-history snapshot", histories)
	}
	if got := session.CanonicalHistory; len(got) != 2 || got[0].Text != "next prompt" || got[1].Text != "answer" {
		t.Fatalf("canonical history after next turn = %#v, want only the completed next turn", got)
	}
	contentMu.Lock()
	gotContent := content.String()
	contentMu.Unlock()
	if gotContent != "answer" {
		t.Fatalf("content callbacks = %q, want only the completed answer", gotContent)
	}

	releaseRetirement()
	select {
	case <-backend.retirementFinished:
	case <-time.After(time.Second):
		t.Fatal("retired backend did not finish cleanup")
	}
}

func TestReplaceEngineRestoresCompactedHistory(t *testing.T) {
	history := []PromptPart{
		{Role: RoleUser, Text: "retained question"},
		{Role: RoleModel, Text: "retained answer"},
	}
	backend := &captureHistoryBackend{}
	engine := &Engine{impl: &engineImpl{backend: backend}}
	session := &Session{
		systemMessage:    "test system",
		CompactedHistory: history,
	}
	if err := session.ReplaceEngine(engine); err != nil {
		t.Fatalf("ReplaceEngine() error = %v", err)
	}
	if !reflect.DeepEqual(backend.history, history) {
		t.Fatalf("restored history = %#v, want %#v", backend.history, history)
	}
	session.Close()
}

func TestNewSessionCompilesDeterministicToolSchemas(t *testing.T) {
	originalProperties := map[string]any{
		"item": map[string]any{"type": "string", "description": "The item"},
	}
	session, err := NewSession(SessionConfig{
		Tools: map[string]Tool{
			"z_tool": {
				Description: "Second tool",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"count": map[string]any{"type": "integer"},
					},
					"required": []string{"count"},
				},
			},
			"a_tool": {
				Description: "First tool",
				Parameters:  originalProperties,
				Required:    []string{"item"},
			},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(session.tools) != 2 {
		t.Fatalf("compiled tools = %d, want 2", len(session.tools))
	}
	first, _ := session.tools[0]["function"].(map[string]any)
	if first["name"] != "a_tool" {
		t.Fatalf("first compiled tool = %v, want a_tool", first["name"])
	}
	for i, want := range []string{"a_tool", "z_tool"} {
		fn, _ := session.tools[i]["function"].(map[string]any)
		params, _ := fn["parameters"].(map[string]any)
		props, _ := params["properties"].(map[string]any)
		if fn["name"] != want {
			t.Fatalf("compiled tool name = %v, want %s", fn["name"], want)
		}
		if _, present := props["explanation"]; present {
			t.Fatalf("compiled %s schema unexpectedly contains explanation: %#v", want, session.tools[i])
		}
	}
	if _, mutated := originalProperties["explanation"]; mutated {
		t.Fatal("schema compilation mutated the caller's property map")
	}
}

func TestSessionToolDispatchReturnsErrorResults(t *testing.T) {
	session, err := NewSession(SessionConfig{Tools: map[string]Tool{
		"fail": {
			Execute: func(context.Context, ToolCall, LogFeedback) (any, error) {
				return nil, fmtError("failed execution")
			},
		},
	}})
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct {
		name string
		want string
	}{
		{name: "missing", want: "unknown tool: missing"},
		{name: "fail", want: "failed execution"},
	} {
		result, _ := session.executeTool(context.Background(), nil, ToolCall{Name: test.name}).(map[string]any)
		if result["error"] != test.want {
			t.Fatalf("dispatch %q error = %v, want %q", test.name, result["error"], test.want)
		}
	}
}

func TestToolFeedbackIsForwardedWithoutSyntheticSeparators(t *testing.T) {
	var feedbackLog []string
	session, err := NewSession(SessionConfig{
		OnFeedback: func(text string) {
			feedbackLog = append(feedbackLog, text)
		},
		Tools: map[string]Tool{
			"progress": {
				Execute: func(_ context.Context, _ ToolCall, feedback LogFeedback) (any, error) {
					feedback("reading file")
					feedback("22 bytes read")
					return "done", nil
				},
			},
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	session.executeToolCalls(context.Background(), nil, []ToolCall{{Name: "progress"}})

	if !reflect.DeepEqual(feedbackLog, []string{"reading file", "22 bytes read"}) {
		t.Fatalf("tool feedback = %#v, want the two producer values unchanged", feedbackLog)
	}
}

type fakeEmbedder struct {
	calls int
	block chan struct{}
}

func (f *fakeEmbedder) Embed(parts []PromptPart) ([]float32, error) {
	if f.block != nil {
		<-f.block
	}
	f.calls++
	return []float32{float32(f.calls), float32(len(parts[0].Text))}, nil
}

func sessionTestTools() map[string]Tool {
	return map[string]Tool{
		"read_file": {
			Description: "Read a test file.",
			Parameters: map[string]any{
				"path": map[string]any{"type": "string", "description": "The file path to read"},
			},
			Required: []string{"path"},
			Execute: func(ctx context.Context, call ToolCall, feedback LogFeedback) (any, error) {
				var args struct {
					Path string `json:"path"`
				}
				if err := json.Unmarshal(call.RawArguments, &args); err != nil {
					return nil, err
				}
				if feedback != nil {
					feedback("📖 reading test file")
				}
				data, err := os.ReadFile(args.Path)
				if err != nil {
					return nil, err
				}
				return map[string]any{"content": string(data)}, nil
			},
		},
	}
}

func TestBackgroundEmbedWorkerPopulatesHistoryAndYieldsToTurn(t *testing.T) {
	emb := &fakeEmbedder{}
	s := &Session{embedder: emb}
	defer s.Shutdown()

	s.appendHistory(
		PromptPart{Role: RoleUser, Text: "hello"},
		PromptPart{Role: RoleModel, Text: "world"},
	)

	if err := s.FlushEmbeddings(); err != nil {
		t.Fatal(err)
	}

	if emb.calls != 2 {
		t.Fatalf("embed calls = %d, want 2", emb.calls)
	}
	for i, p := range s.CanonicalHistory {
		if len(p.Embedding) != 2 {
			t.Fatalf("CanonicalHistory[%d].Embedding = %v, want 2 elements", i, p.Embedding)
		}
	}
	for i, p := range s.CompactedHistory {
		if len(p.Embedding) != 2 {
			t.Fatalf("CompactedHistory[%d].Embedding = %v, want 2 elements", i, p.Embedding)
		}
	}

	// Simulate turnWaiting pre-empting background embedding between items.
	emb2 := &fakeEmbedder{}
	s2 := &Session{embedder: emb2}
	defer s2.Shutdown()

	s2.appendHistory(
		PromptPart{Role: RoleUser, Text: "turn 1"},
		PromptPart{Role: RoleModel, Text: "reply 1"},
	)
	s2.turnWaiting.Store(true)
	if err := s2.processPendingEmbeddings(context.Background(), false); err != nil {
		t.Fatal(err)
	}
	if emb2.calls != 0 {
		t.Fatalf("expected worker to yield when turnWaiting is true, got %d calls", emb2.calls)
	}

	s2.turnWaiting.Store(false)
	if err := s2.processPendingEmbeddings(context.Background(), false); err != nil {
		t.Fatal(err)
	}
	if emb2.calls != 2 {
		t.Fatalf("expected worker to embed 2 items once turnWaiting cleared, got %d", emb2.calls)
	}
}

func TestFormatEmbeddingSummary(t *testing.T) {
	vec := make([]float32, 768)
	vec[0] = 0.0412
	vec[1] = -0.0189
	vec[2] = 0.0731
	vec[767] = -0.0054

	got := formatEmbeddingSummary(vec)
	want := "dim=768 [+0.0412, -0.0189, +0.0731, ..., -0.0054] l2=0.0862 simhash=bfffffffffffffff"
	if got != want {
		t.Fatalf("formatEmbeddingSummary =\n got %q\nwant %q", got, want)
	}
}

func TestGroupIntoAtomicUnitsPreservesToolExchanges(t *testing.T) {
	history := []PromptPart{
		{Role: RoleUser, Text: "read two files", Embedding: []float32{1, 0}},
		{
			Role:      RoleModel,
			Text:      "reading",
			ToolCalls: []ToolCall{{Name: "read_file"}, {Name: "read_file"}},
			Embedding: []float32{0, 1},
		},
		{Role: RoleTool, ToolName: "read_file", ToolResponse: map[string]any{"content": "A"}, Embedding: []float32{0, 1}},
		{Role: RoleTool, ToolName: "read_file", ToolResponse: map[string]any{"content": "B"}, Embedding: []float32{0, 1}},
		{Role: RoleModel, Text: "done", Embedding: []float32{1, 0}},
	}
	units := groupIntoAtomicUnits(history)
	if len(units) != 3 {
		t.Fatalf("got %d units, want 3 (user, model+2 tools, model)", len(units))
	}
	if len(units[1].parts) != 3 {
		t.Fatalf("tool exchange unit has %d parts, want 3", len(units[1].parts))
	}
	if units[1].embedding[1] < 0.99 {
		t.Fatalf("tool exchange normalized embedding = %v, want ~[0, 1]", units[1].embedding)
	}
}

func TestRAGProjectionPinsRelevantAnchorsAndResurrectsFromCanonical(t *testing.T) {
	// Topic A vector: [1, 0], Topic B vector: [0, 1]
	vecA := []float32{1, 0}
	vecB := []float32{0, 1}

	s := &Session{
		compactionLimit: 4096,
		compressor: func(ctx context.Context, sys, user string) (string, error) {
			return "compressed-gap", nil
		},
	}

	// Build 12 units:
	// U0..U1: Topic A (early requirement & schema)
	// U2..U7: Topic B (6 units of tangent exploration)
	// U8..U11: Topic A returns in the last X/2 = 4 units!
	history := []PromptPart{
		{Role: RoleUser, Text: "Topic A schema definition", Embedding: vecA},
		{Role: RoleModel, Text: "Topic A schema ack", Embedding: vecA},
		{Role: RoleUser, Text: "Topic B tangent 1", Embedding: vecB},
		{Role: RoleModel, Text: "Topic B reply 1", Embedding: vecB},
		{Role: RoleUser, Text: "Topic B tangent 2", Embedding: vecB},
		{Role: RoleModel, Text: "Topic B reply 2", Embedding: vecB},
		{Role: RoleUser, Text: "Topic B tangent 3", Embedding: vecB},
		{Role: RoleModel, Text: "Topic B reply 3", Embedding: vecB},
		{Role: RoleUser, Text: "Back to Topic A step 1", Embedding: vecA},
		{Role: RoleModel, Text: "Working on Topic A step 1", Embedding: vecA},
		{Role: RoleUser, Text: "Back to Topic A step 2", Embedding: vecA},
		{Role: RoleModel, Text: "Working on Topic A step 2", Embedding: vecA},
	}

	projected := s.projectHistory(context.Background(), history)

	// U0..U1 (Topic A in discard zone) must be pinned verbatim, while U2..U3 (Topic B in discard zone) get summarized!
	foundPinnedTopicA := false
	foundSummary := false
	for _, p := range projected {
		if p.Text == "Topic A schema definition" || p.Text == "Topic A schema ack" {
			foundPinnedTopicA = true
		}
		if strings.HasPrefix(p.Text, "[Context summary]: ") {
			foundSummary = true
		}
	}
	if !foundPinnedTopicA {
		t.Fatalf("expected early Topic A anchor to be pinned verbatim in projected history: %#v", projected)
	}
	if !foundSummary {
		t.Fatalf("expected unpinned Topic B gap to be summarized into [Context summary]: %#v", projected)
	}
}

func TestCompressTextBlockStepDownAndEscapeHatch(t *testing.T) {
	var attempts int
	var budgets []string
	s := &Session{
		compressor: func(ctx context.Context, sys, user string) (string, error) {
			attempts++
			budgets = append(budgets, sys)
			// Always return a verbose 30-word output to trigger step-down retries and escape hatch
			return strings.Repeat("verboseword ", 30), nil
		},
	}

	input := strings.Repeat("inputword ", 40) // 40 words -> initial target = 16 words
	out := s.compressTextBlock(context.Background(), input)
	if attempts != 3 {
		t.Fatalf("attempts = %d, want 3 (initial + 2 retries)", attempts)
	}
	// After 3 attempts (16 -> 12 -> 10), escape hatch truncates to final wTarget (10 words)
	if gotWords := wordCount(out); gotWords > 12 {
		t.Fatalf("output word count = %d, want <= 12 (truncated by escape hatch)", gotWords)
	}
}

func TestSummarizeGapRecursiveHalving(t *testing.T) {
	var calls int
	s := &Session{
		compactionLimit: 100, // gapTokenBudget = 50 tokens (~200 bytes)
		compressor: func(ctx context.Context, sys, user string) (string, error) {
			calls++
			return fmt.Sprintf("part%d", calls), nil
		},
	}

	units := []atomicTurnUnit{
		{parts: []PromptPart{{Role: RoleUser, Text: strings.Repeat("a ", 80)}}},
		{parts: []PromptPart{{Role: RoleModel, Text: strings.Repeat("b ", 80)}}},
	}
	got := s.summarizeGap(context.Background(), units)
	if calls < 2 {
		t.Fatalf("expected recursive halving across units, got %d compressor calls", calls)
	}
	if got != "part1 part2" {
		t.Fatalf("summarizeGap = %q, want %q", got, "part1 part2")
	}
}

func TestCollapseUnpinnedLargeBlocksCachesAndPrefixesCompacted(t *testing.T) {
	var prompts []string
	var inputs []string
	s := &Session{
		compactionLimit: 1000, // gapTokenBudget = 500, largeBlockByteThreshold = 512 bytes
		compressor: func(ctx context.Context, sys, user string) (string, error) {
			prompts = append(prompts, sys)
			inputs = append(inputs, user)
			return "found port 8080 in config", nil
		},
	}

	largeOutput := strings.Repeat("config_line=1\n", 80) // > 512 bytes
	pinnedOutput := strings.Repeat("pinned_line=1\n", 80)

	units := []atomicTurnUnit{
		{
			parts: []PromptPart{
				{
					Role: RoleModel,
					ToolCalls: []ToolCall{
						{Name: "read_file", RawArguments: []byte(`{"path":"app.conf"}`)},
					},
				},
				{
					Role:         RoleTool,
					ToolName:     "read_file",
					ToolResponse: map[string]any{"content": largeOutput},
				},
			},
		},
		{
			parts: []PromptPart{
				{
					Role:         RoleTool,
					ToolName:     "read_file",
					ToolResponse: map[string]any{"content": pinnedOutput},
				},
			},
		},
	}

	pinned := map[int]bool{1: true}
	s.collapseUnpinnedLargeBlocks(context.Background(), units, 2, pinned)

	// 1. Unpinned unit[0] must be collapsed with "COMPACTED: " prefix.
	if len(prompts) != 1 {
		t.Fatalf("expected 1 compressor call, got %v", prompts)
	}
	resp0, _ := units[0].parts[1].ToolResponse.(map[string]any)
	gotOut, _ := resp0["output"].(string)
	if gotOut != "COMPACTED: found port 8080 in config" {
		t.Fatalf("unpinned large tool output = %q, want %q", gotOut, "COMPACTED: found port 8080 in config")
	}

	// 2. Pinned unit[1] must remain untouched.
	resp1, _ := units[1].parts[0].ToolResponse.(map[string]any)
	if resp1["content"] != pinnedOutput {
		t.Fatalf("pinned unit tool output was modified")
	}

	// 3. Re-running on identical unpinned artifact must hit artifactCache with zero extra LLM calls.
	unitsAgain := []atomicTurnUnit{
		{
			parts: []PromptPart{
				{
					Role:         RoleTool,
					ToolName:     "read_file",
					ToolResponse: map[string]any{"content": largeOutput},
				},
			},
		},
	}
	s.collapseUnpinnedLargeBlocks(context.Background(), unitsAgain, 1, nil)
	if len(prompts) != 1 {
		t.Fatalf("expected artifactCache hit (1 total call), got %d calls", len(prompts))
	}
}

func TestRunTurnDirectAnswerUsesSingleCall(t *testing.T) {
	var out bytes.Buffer
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{{TextEvent{Text: "Pont Neuf is the oldest standing bridge in Paris."}}},
		},
	}
	s, err := NewSession(SessionConfig{
		Engine:        &Engine{impl: &engineImpl{backend: backend}},
		SystemMessage: "You are Pope.",
		OnContent:     func(text string) { _, _ = out.WriteString(text) },
		OnFeedback:    func(text string) {},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	if err := s.RunTurn(context.Background(), "Name a bridge in Paris"); err != nil {
		t.Fatal(err)
	}
	if len(backend.conversation.sends) != 1 {
		t.Fatalf("model calls = %d, want one", len(backend.conversation.sends))
	}
	if got := out.String(); got != "Pont Neuf is the oldest standing bridge in Paris." {
		t.Fatalf("terminal output = %q", got)
	}
	if len(s.CanonicalHistory) != 2 {
		t.Fatalf("CanonicalHistory len = %d, want 2", len(s.CanonicalHistory))
	}
}

func TestSessionRejectsReentrantTurn(t *testing.T) {
	var session *Session
	var reentrantErr error
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{{TextEvent{Text: "answer"}}},
		},
	}
	var err error
	session, err = NewSession(SessionConfig{
		Engine: &Engine{impl: &engineImpl{backend: backend}},
		OnContent: func(string) {
			reentrantErr = session.RunTurn(context.Background(), "nested")
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer session.Shutdown()

	if err := session.RunTurn(context.Background(), "outer"); err != nil {
		t.Fatal(err)
	}
	if !errors.Is(reentrantErr, ErrSessionBusy) {
		t.Fatalf("reentrant RunTurn() error = %v, want %v", reentrantErr, ErrSessionBusy)
	}
	if len(backend.conversation.sends) != 1 {
		t.Fatalf("model calls = %d, want only the outer turn", len(backend.conversation.sends))
	}
}

func TestSessionRejectsConcurrentExclusiveOperation(t *testing.T) {
	session := &Session{embedder: &fakeEmbedder{}}
	_, op, err := session.beginOperation(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer session.endOperation(op)

	if err := session.CompactContext(context.Background()); !errors.Is(err, ErrSessionBusy) {
		t.Fatalf("CompactContext() error = %v, want %v", err, ErrSessionBusy)
	}
	if err := session.FlushEmbeddings(); !errors.Is(err, ErrSessionBusy) {
		t.Fatalf("FlushEmbeddings() error = %v, want %v", err, ErrSessionBusy)
	}
}

func TestSessionShutdownFromCallbackDoesNotWaitOnActiveOperation(t *testing.T) {
	var session *Session
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{{TextEvent{Text: "answer"}}},
		},
	}
	var err error
	session, err = NewSession(SessionConfig{
		Engine: &Engine{impl: &engineImpl{backend: backend}},
		OnContent: func(string) {
			session.Shutdown()
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	if err := session.RunTurn(context.Background(), "outer"); err != nil {
		t.Fatal(err)
	}
	if err := session.WaitShutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := session.RunTurn(context.Background(), "after shutdown"); !errors.Is(err, ErrSessionClosed) {
		t.Fatalf("RunTurn() after shutdown error = %v, want %v", err, ErrSessionClosed)
	}
}

type countingSessionConversation struct {
	closeCalls atomic.Int32
}

func (*countingSessionConversation) SendStream(context.Context, []PromptPart, func(ModelEvent)) error {
	return nil
}

func (c *countingSessionConversation) Close() error {
	c.closeCalls.Add(1)
	return nil
}

type countingSessionBackend struct {
	conversation *countingSessionConversation
}

func (b *countingSessionBackend) NewConversation(ConversationConfig) (conversationBackend, error) {
	return b.conversation, nil
}

func (*countingSessionBackend) Close() error { return nil }

type blockingSessionBackend struct {
	started      chan struct{}
	release      chan struct{}
	conversation *countingSessionConversation
}

func (b *blockingSessionBackend) NewConversation(ConversationConfig) (conversationBackend, error) {
	close(b.started)
	<-b.release
	return b.conversation, nil
}

func (*blockingSessionBackend) Close() error { return nil }

func TestConcurrentSessionShutdownClosesConversationOnce(t *testing.T) {
	convBackend := &countingSessionConversation{}
	engine := &Engine{impl: &engineImpl{backend: &countingSessionBackend{conversation: convBackend}}}
	conv, err := engine.NewConversation()
	if err != nil {
		t.Fatal(err)
	}
	session := &Session{conv: conv}

	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			session.Shutdown()
		}()
	}
	wg.Wait()

	if got := convBackend.closeCalls.Load(); got != 1 {
		t.Fatalf("conversation Close() calls = %d, want 1", got)
	}
}

func TestShutdownDuringInitDoesNotStartEmbeddingWorker(t *testing.T) {
	backend := &blockingSessionBackend{
		started:      make(chan struct{}),
		release:      make(chan struct{}),
		conversation: &countingSessionConversation{},
	}
	engine := &Engine{impl: &engineImpl{backend: backend}}
	session, err := NewSession(SessionConfig{
		Engine:   engine,
		Embedder: &fakeEmbedder{},
	})
	if err != nil {
		t.Fatal(err)
	}

	initDone := make(chan error, 1)
	go func() { initDone <- session.Init() }()
	<-backend.started
	session.Shutdown()
	close(backend.release)

	select {
	case err := <-initDone:
		if err != nil {
			t.Fatalf("Init() error = %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("Init() did not finish")
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if err := session.WaitShutdown(ctx); err != nil {
		t.Fatalf("WaitShutdown() error = %v", err)
	}
	if session.embedDone != nil {
		t.Fatal("embedding worker started after shutdown")
	}
	if got := backend.conversation.closeCalls.Load(); got != 1 {
		t.Fatalf("conversation Close() calls = %d, want 1", got)
	}
}

func TestRunTurnUnprefixedAnswerUsesSingleCall(t *testing.T) {
	var out bytes.Buffer
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{{TextEvent{Text: "Pont"}, TextEvent{Text: " Neuf."}}},
		},
	}
	s, err := NewSession(SessionConfig{
		Engine:        &Engine{impl: &engineImpl{backend: backend}},
		SystemMessage: "You are Pope.",
		OnContent:     func(text string) { _, _ = out.WriteString(text) },
		OnFeedback:    func(text string) {},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()

	if err := s.RunTurn(context.Background(), "Name a bridge in Paris"); err != nil {
		t.Fatal(err)
	}
	if len(backend.conversation.sends) != 1 {
		t.Fatalf("model calls = %d, want one", len(backend.conversation.sends))
	}
	if got := out.String(); got != "Pont Neuf." {
		t.Fatalf("terminal output = %q, want %q", got, "Pont Neuf.")
	}
	if len(s.CanonicalHistory) != 2 || s.CanonicalHistory[1].Text != "Pont Neuf." {
		t.Fatalf("unexpected canonical history: %#v", s.CanonicalHistory)
	}
}

func TestRunTurnToolExecutionAndHistory(t *testing.T) {
	tmpFile := filepath.Join(t.TempDir(), "bridge.txt")
	if err := os.WriteFile(tmpFile, []byte("Pont Alexandre III"), 0o600); err != nil {
		t.Fatal(err)
	}
	pathJSON, _ := json.Marshal(tmpFile)

	var out bytes.Buffer
	var feedback strings.Builder
	emb := &fakeEmbedder{}
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{
				{ToolCallEvent{ToolCalls: []ToolCall{{
					ID:           "call-read-file",
					Name:         "read_file",
					RawArguments: json.RawMessage(`{"path":` + string(pathJSON) + `}`),
				}}}},
				{TextEvent{Text: "The bridge in the file is Pont Alexandre III."}},
			},
		},
	}

	s, err := NewSession(SessionConfig{
		Engine:        &Engine{impl: &engineImpl{backend: backend}},
		Embedder:      emb,
		SystemMessage: "You are Pope.",
		Tools:         sessionTestTools(),
		OnContent:     func(text string) { _, _ = out.WriteString(text) },
		OnFeedback:    func(text string) { _, _ = feedback.WriteString(text) },
	})
	if err != nil {
		t.Fatal(err)
	}
	defer s.Shutdown()

	if err := s.RunTurn(context.Background(), "Which bridge is in bridge.txt?"); err != nil {
		t.Fatal(err)
	}

	if len(backend.conversation.sends) != 2 {
		t.Fatalf("model calls = %d, want 2", len(backend.conversation.sends))
	}
	if len(backend.configs[0].Tools) == 0 {
		t.Fatal("initial conversation has no registered tools")
	}
	if len(backend.conversation.sends[0]) != 1 || backend.conversation.sends[0][0].Text != "Which bridge is in bridge.txt?" {
		t.Fatalf("initial request = %#v, want user input", backend.conversation.sends[0])
	}
	if len(backend.conversation.sends[1]) != 1 || backend.conversation.sends[1][0].Role != RoleTool {
		t.Fatalf("follow-up request = %#v, want tool response", backend.conversation.sends[1])
	}
	if got := out.String(); got != "The bridge in the file is Pont Alexandre III." {
		t.Fatalf("spoken content = %q", got)
	}
	if status := feedback.String(); !strings.Contains(status, "📖 reading test file") {
		t.Fatalf("feedback lacks tool status: %q", status)
	}
	if strings.Contains(feedback.String(), "The bridge in the file is Pont Alexandre III.") {
		t.Fatal("spoken response leaked into impermanent feedback")
	}
	// The ordinary turn history retains the tool-call/response exchange.
	if len(s.CanonicalHistory) != 4 {
		t.Fatalf("CanonicalHistory len = %d, want 4: %#v", len(s.CanonicalHistory), s.CanonicalHistory)
	}
	finalPart := s.CanonicalHistory[3]
	if finalPart.Text != "The bridge in the file is Pont Alexandre III." {
		t.Fatalf("finalPart.Text = %q", finalPart.Text)
	}
	// Flush embeddings and verify ordinary history remains indexed.
	flushDeadline := time.Now().Add(5 * time.Second)
	for {
		err := s.FlushEmbeddings()
		if err == nil {
			break
		}
		if !errors.Is(err, ErrSessionBusy) {
			t.Fatal(err)
		}
		if time.Now().After(flushDeadline) {
			t.Fatal("background embedding did not release the session operation")
		}
		time.Sleep(time.Millisecond)
	}
	if len(s.CanonicalHistory[3].Embedding) == 0 {
		t.Fatalf("expected final answer embedding, got %#v", s.CanonicalHistory[3].Embedding)
	}
}

func TestSessionToolCanReplaceSessionHistory(t *testing.T) {
	// Verify that a tool created with NewSessionTool can modify or replace tc.Session
	// (e.g., an advanced memory tool re-compacting or resurfacing salient memories)
	// and the active turn immediately adopts the replaced Session's history!
	type MemoryRecallInput struct {
		_           struct{} `doc:"Resurface salient memories into session history." emoji:"🧲"`
		Query       string   `json:"query" doc:"Memory search query"`
	}

	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{
				{ToolCallEvent{ToolCalls: []ToolCall{{
					ID:           "recall-1",
					Name:         "recall_memory",
					RawArguments: json.RawMessage(`{"query":"secret bridge"}`),
				}}}},
				{TextEvent{Text: "Pont Mirabeau"}},
			},
		},
	}
	memSession, err := NewSession(SessionConfig{
		Engine:        &Engine{impl: &engineImpl{backend: backend}},
		SystemMessage: "You are an assistant.",
		Tools: map[string]Tool{
			"recall_memory": NewSessionTool(func(ctx context.Context, tc *ToolContext, in MemoryRecallInput) (any, error) {
				// Construct a replacement Session with resurfaced memory in CompactedHistory
				replacement := &Session{
					CanonicalHistory: append([]PromptPart{
						{Role: RoleUser, Text: "Salient memory: secret bridge is Pont Mirabeau"},
						{Role: RoleModel, Text: "Noted."},
					}, tc.Session.CanonicalHistory...),
					CompactedHistory: []PromptPart{
						{Role: RoleUser, Text: "Salient memory: secret bridge is Pont Mirabeau"},
						{Role: RoleModel, Text: "Noted."},
					},
				}
				tc.ReplaceSession(replacement)
				return map[string]any{"resurfaced": 1}, nil
			}),
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer memSession.Close()

	if err := memSession.RunTurn(context.Background(), "What is the secret bridge?"); err != nil {
		t.Fatal(err)
	}
	if len(backend.history) < 2 {
		t.Fatalf("conversation was not rebuilt after session replacement: %#v", backend.history)
	}
	observedHistoryInTurn2 := backend.history[1]
	if len(observedHistoryInTurn2) == 0 || !strings.Contains(observedHistoryInTurn2[0].Text, "Pont Mirabeau") {
		t.Fatalf("expected replaced session history to be immediately visible on next tool turn, got: %#v", observedHistoryInTurn2)
	}
	if !strings.Contains(memSession.CompactedHistory[0].Text, "Pont Mirabeau") {
		t.Fatalf("expected memSession.CompactedHistory to retain replaced session state, got: %#v", memSession.CompactedHistory)
	}
}

func TestImmediateToolOverflowCompressesWithHeadTailOverlappedMiddleAndPurpose(t *testing.T) {
	type ReadFileInput struct {
		_           struct{} `doc:"Read a file."`
		Path        string   `json:"path" doc:"File path"`
	}

	// Build a large 12,000-char payload with distinct HEAD, MIDDLE, and TAIL markers
	bigContent := "HEAD_MARKER_START " + strings.Repeat("alpha beta gamma delta ", 400) + " TAIL_MARKER_END"

	var compressorSysPrompts []string
	var compressorChunks []string
	var retriedToolResponse map[string]any
	var readFileCallCount int
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{
				{ToolCallEvent{ToolCalls: []ToolCall{{
					ID:           "call_readme",
					Name:         "read_file",
					RawArguments: json.RawMessage(`{"path":"README.md"}`),
				}}}},
				nil,
				{TextEvent{Text: "Код звучить як пісня."}},
			},
			errors: []error{
				nil,
				fmtError("LiteRT stream error: INVALID_ARGUMENT: Input token ids are too long. Exceeding the maximum number of tokens allowed: 28085 >= 8192"),
			},
		},
	}

	sess, err := NewSession(SessionConfig{
		Engine:          &Engine{impl: &engineImpl{backend: backend}},
		SystemMessage:   "You are an assistant.",
		CompactionLimit: 1000, // gapTokenBudget = 500 -> chunkSize = 1000 runes
		Tools: map[string]Tool{
			"read_file": NewTool(func(ctx context.Context, in ReadFileInput, _ LogFeedback) (any, error) {
				readFileCallCount++
				return map[string]any{"content": bigContent}, nil
			}),
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer sess.Close()
	sess.compressor = func(ctx context.Context, sysPrompt, userPrompt string) (string, error) {
		compressorSysPrompts = append(compressorSysPrompts, sysPrompt)
		compressorChunks = append(compressorChunks, userPrompt)
		return fmt.Sprintf("condensed_part_%d", len(compressorChunks)), nil
	}

	if err := sess.RunTurn(context.Background(), "Write a poem in Ukrainian"); err != nil {
		t.Fatalf("RunTurn() error = %v", err)
	}
	if len(backend.conversation.sends) < 3 || len(backend.conversation.sends[2]) != 1 || backend.conversation.sends[2][0].Role != RoleTool {
		t.Fatalf("retried tool request = %#v, want compressed tool response", backend.conversation.sends)
	}
	retriedToolResponse, _ = backend.conversation.sends[2][0].ToolResponse.(map[string]any)
	if readFileCallCount != 1 {
		t.Fatalf("read_file was called %d times, want 1 (must not restart the agentic turn from scratch)", readFileCallCount)
	}
	if len(compressorSysPrompts) < 2 {
		t.Fatalf("expected multiple overlapped middle chunks to be summarized, got %d chunks", len(compressorSysPrompts))
	}
	toolPromptSeen := false
	for _, sp := range compressorSysPrompts {
		if strings.Contains(sp, "tool \"read_file\"") {
			toolPromptSeen = true
			break
		}
	}
	if !toolPromptSeen {
		t.Fatalf("tool-response compaction prompt omitted tool name: %#v", compressorSysPrompts)
	}
	// Verify adjacent chunks overlap
	if len(compressorChunks) >= 2 {
		first := compressorChunks[0]
		second := compressorChunks[1]
		tailOfFirst := first[len(first)-80:]
		if !strings.Contains(second, tailOfFirst) {
			t.Fatalf("expected chunk 1 and chunk 2 to overlap; tail of chunk 1 %q not found in chunk 2", tailOfFirst)
		}
	}
	if retriedToolResponse == nil {
		t.Fatal("expected retried tool response map to be passed to model")
	}
	if compressed, _ := retriedToolResponse["compressed_due_to_size"].(bool); !compressed {
		t.Fatalf("compressed_due_to_size = %v, want true", retriedToolResponse["compressed_due_to_size"])
	}
	headExcerpt, _ := retriedToolResponse["head_excerpt"].(string)
	tailExcerpt, _ := retriedToolResponse["tail_excerpt"].(string)
	midSummary, _ := retriedToolResponse["overlapped_middle_summary"].(string)
	notice, _ := retriedToolResponse["notice"].(string)
	if !strings.Contains(headExcerpt, "HEAD_MARKER_START") {
		t.Fatalf("head_excerpt missing HEAD_MARKER_START: %q", headExcerpt)
	}
	if !strings.Contains(tailExcerpt, "TAIL_MARKER_END") {
		t.Fatalf("tail_excerpt missing TAIL_MARKER_END: %q", tailExcerpt)
	}
	if !strings.Contains(midSummary, "condensed_part_1") || !strings.Contains(midSummary, "condensed_part_2") {
		t.Fatalf("overlapped_middle_summary missing condensed parts: %q", midSummary)
	}
	if !strings.Contains(notice, "Compression was necessary") || !strings.Contains(notice, "read_file") {
		t.Fatalf("notice missing compression notice or tool name: %q", notice)
	}
}

func TestSessionReusesConversationForStructuredToolCallsAndTurns(t *testing.T) {
	projection := []PromptPart{{Role: RoleUser, Text: "projected context"}}
	canonical := []PromptPart{{Role: RoleUser, Text: "full canonical history not sent to runtime"}}
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{
				{ToolCallEvent{ToolCalls: []ToolCall{{
					ID:           "call-1",
					Name:         "lookup",
					RawArguments: json.RawMessage(`{"query":"bridge"}`),
				}}}},
				{TextEvent{Text: "Found a bridge."}},
				{TextEvent{Text: "Next answer."}},
			},
		},
	}
	engine := &Engine{impl: &engineImpl{backend: backend}}
	session, err := NewSession(SessionConfig{
		Engine: engine,
		Tools: map[string]Tool{
			"lookup": {
				Execute: func(context.Context, ToolCall, LogFeedback) (any, error) {
					return map[string]any{"result": "bridge"}, nil
				},
			},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	session.CanonicalHistory = canonical
	session.CompactedHistory = projection
	if err := session.Init(); err != nil {
		t.Fatal(err)
	}

	if err := session.RunTurn(context.Background(), "Find a bridge."); err != nil {
		t.Fatal(err)
	}
	if err := session.RunTurn(context.Background(), "Continue."); err != nil {
		t.Fatal(err)
	}

	if backend.createCount != 1 {
		t.Fatalf("conversation creations = %d, want one across both turns", backend.createCount)
	}
	if !reflect.DeepEqual(backend.history[0], projection) {
		t.Fatalf("LiteRT seed history = %#v, want compacted projection %#v", backend.history[0], projection)
	}
	if len(backend.conversation.sends) != 3 {
		t.Fatalf("conversation sends = %d, want tool call, tool response, and next user turn", len(backend.conversation.sends))
	}
	if got := backend.conversation.sends[0]; len(got) != 1 || got[0].Role != RoleUser {
		t.Fatalf("first send = %#v, want user input", got)
	}
	if got := backend.conversation.sends[1]; len(got) != 1 || got[0].Role != RoleTool || got[0].ToolCallID != "call-1" {
		t.Fatalf("tool reply send = %#v, want matching tool response", got)
	}
	if got := backend.conversation.sends[2]; len(got) != 1 || got[0].Role != RoleUser {
		t.Fatalf("second turn send = %#v, want user input", got)
	}
	if len(session.CanonicalHistory) != 7 {
		t.Fatalf("canonical history length = %d, want original full history plus two turns", len(session.CanonicalHistory))
	}
}

func TestSessionParseFailureIsReturnedWithoutRetry(t *testing.T) {
	parseErr := fmtError("LiteRT stream error: INVALID_ARGUMENT: Failed to parse tool calls from code block")
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{nil},
			errors:    []error{parseErr},
		},
	}
	session, err := NewSession(SessionConfig{
		Engine: &Engine{impl: &engineImpl{backend: backend}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	if err := session.Init(); err != nil {
		t.Fatal(err)
	}

	err = session.RunTurn(context.Background(), "Use a tool.")
	if err == nil || !strings.Contains(err.Error(), parseErr.Error()) {
		t.Fatalf("RunTurn() error = %v, want original parse error", err)
	}
	if len(backend.conversation.sends) != 1 {
		t.Fatalf("model requests = %d, want no retry", len(backend.conversation.sends))
	}
	if len(session.CanonicalHistory) != 0 {
		t.Fatalf("failed turn changed canonical history: %#v", session.CanonicalHistory)
	}
	if backend.createCount != 2 {
		t.Fatalf("conversation creations = %d, want initial and clean restore", backend.createCount)
	}
}

func TestSessionCanceledTurnDefersConversationRebuild(t *testing.T) {
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{
				nil,
				{TextEvent{Text: "Ready for the next turn."}},
			},
			errors: []error{context.Canceled},
		},
	}
	session, err := NewSession(SessionConfig{
		Engine: &Engine{impl: &engineImpl{backend: backend}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	if err := session.Init(); err != nil {
		t.Fatal(err)
	}

	if err := session.RunTurn(context.Background(), "Cancel this turn."); err != context.Canceled {
		t.Fatalf("canceled RunTurn() error = %v, want %v", err, context.Canceled)
	}
	if backend.createCount != 1 {
		t.Fatalf("conversation creations after cancellation = %d, want no synchronous rebuild", backend.createCount)
	}
	if session.conv != nil {
		t.Fatal("canceled conversation remains active")
	}

	if err := session.RunTurn(context.Background(), "Start another turn."); err != nil {
		t.Fatalf("next RunTurn() error = %v", err)
	}
	if backend.createCount != 2 {
		t.Fatalf("conversation creations after next turn = %d, want lazy rebuild", backend.createCount)
	}
}

func TestContextOverflowReplaysPendingUserOnceWithoutProjectingIt(t *testing.T) {
	projection := []PromptPart{
		{Role: RoleUser, Text: "earlier question"},
		{Role: RoleModel, Text: "earlier answer"},
	}
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{
				nil,
				{TextEvent{Text: "Recovered answer."}},
			},
			errors: []error{fmtError("Max number of tokens reached, context window out of bounds")},
		},
	}
	session, err := NewSession(SessionConfig{
		Engine: &Engine{impl: &engineImpl{backend: backend}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	session.CanonicalHistory = append([]PromptPart(nil), projection...)
	session.CompactedHistory = append([]PromptPart(nil), projection...)
	if err := session.Init(); err != nil {
		t.Fatal(err)
	}

	baseHistory := session.snapshotCompactedHistory()
	pending := PromptPart{Role: RoleUser, Text: "pending user request"}
	_, answer, compacted, err := session.runAgenticTurn(
		context.Background(),
		&baseHistory,
		pending,
	)
	if err != nil {
		t.Fatal(err)
	}
	if answer != "Recovered answer." || !compacted {
		t.Fatalf("runAgenticTurn() = (%q, compacted=%t), want recovered answer after compaction", answer, compacted)
	}
	if backend.createCount != 2 || len(backend.history) != 2 {
		t.Fatalf("conversation creations = %d, histories = %d, want initial and projected conversations", backend.createCount, len(backend.history))
	}
	if !reflect.DeepEqual(backend.history[1], projection) {
		t.Fatalf("overflow projection = %#v, want committed history without pending user", backend.history[1])
	}
	if len(backend.conversation.sends) != 2 {
		t.Fatalf("model requests = %d, want failed request and one replay", len(backend.conversation.sends))
	}
	for i, sent := range backend.conversation.sends {
		if len(sent) != 1 || sent[0].Role != RoleUser || sent[0].Text != pending.Text {
			t.Fatalf("request %d = %#v, want pending user sent exactly once", i+1, sent)
		}
	}
}

func TestSessionReturnsToolErrorsToModel(t *testing.T) {
	tests := []struct {
		name           string
		call           ToolCall
		tools          map[string]Tool
		wantError      string
		wantExecutions int
	}{
		{
			name: "malformed arguments",
			call: ToolCall{
				ID:           "bad-args",
				Name:         "lookup",
				RawArguments: json.RawMessage(`"{not-json}"`),
			},
			tools: map[string]Tool{
				"lookup": {
					Execute: func(context.Context, ToolCall, LogFeedback) (any, error) {
						return "unexpected", nil
					},
				},
			},
			wantError: "invalid arguments for tool",
		},
		{
			name: "unknown tool",
			call: ToolCall{
				ID:           "unknown",
				Name:         "missing",
				RawArguments: json.RawMessage(`{}`),
			},
			wantError: "unknown tool: missing",
		},
		{
			name: "tool execution",
			call: ToolCall{
				ID:           "execution-error",
				Name:         "fail",
				RawArguments: json.RawMessage(`{}`),
			},
			tools: map[string]Tool{
				"fail": {
					Execute: func(context.Context, ToolCall, LogFeedback) (any, error) {
						return nil, fmtError("failed execution")
					},
				},
			},
			wantError:      "failed execution",
			wantExecutions: 1,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			backend := &scriptedSessionBackend{
				conversation: &scriptedSessionConversation{
					responses: [][]ModelEvent{
						{ToolCallEvent{ToolCalls: []ToolCall{test.call}}},
						{TextEvent{Text: "I could not complete that tool request."}},
					},
				},
			}
			var executions int
			for name, tool := range test.tools {
				execute := tool.Execute
				tool.Execute = func(ctx context.Context, call ToolCall, feedback LogFeedback) (any, error) {
					executions++
					return execute(ctx, call, feedback)
				}
				test.tools[name] = tool
			}

			session, err := NewSession(SessionConfig{
				Engine: &Engine{impl: &engineImpl{backend: backend}},
				Tools:  test.tools,
			})
			if err != nil {
				t.Fatal(err)
			}
			defer session.Close()
			if err := session.Init(); err != nil {
				t.Fatal(err)
			}

			if err := session.RunTurn(context.Background(), "Use a tool."); err != nil {
				t.Fatalf("RunTurn() error = %v, want model to receive the tool error and continue", err)
			}
			if executions != test.wantExecutions {
				t.Fatalf("tool executions = %d, want %d", executions, test.wantExecutions)
			}
			if len(backend.conversation.sends) != 2 {
				t.Fatalf("model requests = %d, want tool call and follow-up", len(backend.conversation.sends))
			}
			reply := backend.conversation.sends[1]
			if len(reply) != 1 || reply[0].Role != RoleTool {
				t.Fatalf("follow-up = %#v, want tool response", reply)
			}
			if reply[0].ToolName != test.call.Name || reply[0].ToolCallID != test.call.ID {
				t.Fatalf("tool response identity = (%q, %q), want (%q, %q)",
					reply[0].ToolName, reply[0].ToolCallID, test.call.Name, test.call.ID)
			}
			result, ok := reply[0].ToolResponse.(map[string]any)
			if !ok || !strings.Contains(fmt.Sprint(result["error"]), test.wantError) {
				t.Fatalf("tool response = %#v, want error containing %q", reply[0].ToolResponse, test.wantError)
			}
		})
	}
}

type blockingSequenceEmbedder struct {
	mu      sync.Mutex
	started chan string
	release chan struct{}
	calls   []string
}

func (b *blockingSequenceEmbedder) Embed(parts []PromptPart) ([]float32, error) {
	text := ""
	if len(parts) > 0 {
		text = parts[0].Text
	}
	if b.started != nil {
		b.started <- text
	}
	if b.release != nil {
		<-b.release
	}
	b.mu.Lock()
	b.calls = append(b.calls, text)
	b.mu.Unlock()
	return []float32{1, float32(len(text))}, nil
}

func (b *blockingSequenceEmbedder) callCount() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return len(b.calls)
}

type sequentialBatchMock struct {
	mu           sync.Mutex
	session      *Session
	beginCalls   int
	closeCalls   int
	embedCalls   []string
	firstStarted chan string
	releaseFirst chan struct{}
	blockFirst   bool
}

func (m *sequentialBatchMock) Embed(parts []PromptPart) ([]float32, error) {
	text := ""
	if len(parts) > 0 {
		text = parts[0].Text
	}
	m.mu.Lock()
	m.embedCalls = append(m.embedCalls, text)
	m.mu.Unlock()
	return []float32{1, float32(len(text))}, nil
}

func (m *sequentialBatchMock) BeginBackgroundBatch(ctx context.Context) (EmbedBatchSession, error) {
	m.mu.Lock()
	m.beginCalls++
	m.mu.Unlock()
	if m.session != nil {
		if err := m.session.SuspendEngineForEmbedding(ctx); err != nil {
			return nil, err
		}
	}
	return &sequentialBatchMockSession{parent: m}, nil
}

type sequentialBatchMockSession struct {
	parent *sequentialBatchMock
}

func (s *sequentialBatchMockSession) EmbedContext(ctx context.Context, parts []PromptPart) ([]float32, error) {
	text := ""
	if len(parts) > 0 {
		text = parts[0].Text
	}
	s.parent.mu.Lock()
	shouldBlock := s.parent.blockFirst
	s.parent.blockFirst = false
	s.parent.mu.Unlock()
	if shouldBlock {
		if s.parent.firstStarted != nil {
			s.parent.firstStarted <- text
		}
		if s.parent.releaseFirst != nil {
			<-s.parent.releaseFirst
		}
	}
	s.parent.mu.Lock()
	s.parent.embedCalls = append(s.parent.embedCalls, text)
	s.parent.mu.Unlock()
	return []float32{1, float32(len(text))}, nil
}

func (s *sequentialBatchMockSession) Close() {
	s.parent.mu.Lock()
	s.parent.closeCalls++
	s.parent.mu.Unlock()
}

func TestRunTurnIntrudesOnActiveBackgroundEmbeddingWithoutBusyError(t *testing.T) {
	emb := &blockingSequenceEmbedder{
		started: make(chan string, 8),
		release: make(chan struct{}),
	}
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{{TextEvent{Text: "intruded answer"}}},
		},
	}
	var out strings.Builder
	s, err := NewSession(SessionConfig{
		Engine:   &Engine{impl: &engineImpl{backend: backend}},
		Embedder: emb,
		OnContent: func(text string) {
			out.WriteString(text)
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer s.Shutdown()

	s.appendHistory(
		PromptPart{Role: RoleUser, Text: "p0"},
		PromptPart{Role: RoleModel, Text: "p1"},
		PromptPart{Role: RoleUser, Text: "p2"},
	)
	s.triggerBackgroundEmbedding()

	select {
	case got := <-emb.started:
		if got != "p0" {
			t.Fatalf("first embedded part = %q, want p0", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("background embedder did not start")
	}

	turnDone := make(chan error, 1)
	go func() {
		turnDone <- s.RunTurn(context.Background(), "intruding prompt")
	}()

	// Wait until RunTurn has acquired the foreground slot and set turnWaiting.
	deadline := time.Now().Add(2 * time.Second)
	for !s.turnWaiting.Load() {
		if time.Now().After(deadline) {
			t.Fatal("RunTurn did not enter wait state")
		}
		time.Sleep(time.Millisecond)
	}

	// A second concurrent foreground turn must still fail fast with ErrSessionBusy.
	if err := s.RunTurn(context.Background(), "second concurrent"); !errors.Is(err, ErrSessionBusy) {
		t.Fatalf("second concurrent RunTurn() error = %v, want %v", err, ErrSessionBusy)
	}

	// RunTurn must not have returned yet while p0 is still computing.
	select {
	case err := <-turnDone:
		t.Fatalf("RunTurn returned early while single embedding was active: %v", err)
	case <-time.After(25 * time.Millisecond):
	}

	// Release p0; worker must yield before p1 so RunTurn executes immediately.
	close(emb.release)
	select {
	case err := <-turnDone:
		if err != nil {
			t.Fatalf("intruding RunTurn() error = %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("RunTurn did not proceed after active embedding finished")
	}

	if out.String() != "intruded answer" {
		t.Fatalf("spoken output = %q, want intruded answer", out.String())
	}

	// FlushEmbeddings waits for background worker to finish remaining items cleanly.
	if err := s.FlushEmbeddings(); err != nil {
		t.Fatalf("FlushEmbeddings() error = %v", err)
	}
	for i, part := range s.CanonicalHistory {
		if len(part.Embedding) == 0 {
			t.Fatalf("CanonicalHistory[%d] (%q) missing embedding", i, part.Text)
		}
	}
}

func TestBackgroundSequentialBatchClosesEngineOnceAndReopensOnTurn(t *testing.T) {
	initialBackend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{},
	}
	reopenedBackend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{{TextEvent{Text: "reopened answer"}}},
		},
	}
	var reopenCalls atomic.Int32
	mock := &sequentialBatchMock{
		firstStarted: make(chan string, 4),
		releaseFirst: make(chan struct{}),
		blockFirst:   true,
	}

	var out strings.Builder
	s, err := NewSession(SessionConfig{
		Engine:   &Engine{impl: &engineImpl{backend: initialBackend}},
		Embedder: mock,
		ReopenEngine: func(context.Context) (*Engine, error) {
			reopenCalls.Add(1)
			return &Engine{impl: &engineImpl{backend: reopenedBackend}}, nil
		},
		OnContent: func(text string) {
			out.WriteString(text)
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	mock.session = s
	defer s.Shutdown()

	s.appendHistory(
		PromptPart{Role: RoleUser, Text: "item0"},
		PromptPart{Role: RoleModel, Text: "item1"},
		PromptPart{Role: RoleUser, Text: "item2"},
	)
	s.triggerBackgroundEmbedding()

	select {
	case got := <-mock.firstStarted:
		if got != "item0" {
			t.Fatalf("first sequential item = %q, want item0", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("sequential background batch did not start")
	}

	if s.Engine() != nil {
		t.Fatal("expected s.Engine() to be nil while sequential background batch is active")
	}

	turnDone := make(chan error, 1)
	go func() {
		turnDone <- s.RunTurn(context.Background(), "after close")
	}()

	deadline := time.Now().Add(2 * time.Second)
	for !s.turnWaiting.Load() {
		if time.Now().After(deadline) {
			t.Fatal("RunTurn did not signal turnWaiting")
		}
		time.Sleep(time.Millisecond)
	}

	close(mock.releaseFirst)
	select {
	case err := <-turnDone:
		if err != nil {
			t.Fatalf("RunTurn() error = %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("RunTurn did not complete after sequential batch yielded")
	}

	if reopenCalls.Load() != 1 {
		t.Fatalf("reopenCalls = %d, want 1", reopenCalls.Load())
	}
	if out.String() != "reopened answer" {
		t.Fatalf("spoken output = %q, want reopened answer", out.String())
	}

	if err := s.FlushEmbeddings(); err != nil {
		t.Fatalf("FlushEmbeddings() error = %v", err)
	}
	for i, part := range s.CanonicalHistory {
		if len(part.Embedding) == 0 {
			t.Fatalf("CanonicalHistory[%d] missing embedding", i)
		}
	}
}

func TestRunTurnContextCanceledWhileWaitingForBackgroundEmbedding(t *testing.T) {
	emb := &blockingSequenceEmbedder{
		started: make(chan string, 4),
		release: make(chan struct{}),
	}
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{
			responses: [][]ModelEvent{{TextEvent{Text: "later answer"}}},
		},
	}
	s, err := NewSession(SessionConfig{
		Engine:   &Engine{impl: &engineImpl{backend: backend}},
		Embedder: emb,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer s.Shutdown()

	s.appendHistory(PromptPart{Role: RoleUser, Text: "p0"})
	s.triggerBackgroundEmbedding()

	select {
	case <-emb.started:
	case <-time.After(2 * time.Second):
		t.Fatal("background embedding did not start")
	}

	ctx, cancel := context.WithCancel(context.Background())
	turnDone := make(chan error, 1)
	go func() {
		turnDone <- s.RunTurn(ctx, "canceled while waiting")
	}()

	deadline := time.Now().Add(2 * time.Second)
	for !s.turnWaiting.Load() {
		if time.Now().After(deadline) {
			t.Fatal("RunTurn did not enter wait state")
		}
		time.Sleep(time.Millisecond)
	}

	cancel()
	select {
	case err := <-turnDone:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("RunTurn() error = %v, want context.Canceled", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("RunTurn did not abort on context cancellation")
	}

	// Unblock p0 and ensure a subsequent RunTurn is not stuck with ErrSessionBusy.
	close(emb.release)
	if err := s.RunTurn(context.Background(), "subsequent turn"); err != nil {
		t.Fatalf("subsequent RunTurn() error = %v", err)
	}
}

func TestShutdownWhileTurnWaitsForBackgroundEmbedding(t *testing.T) {
	emb := &blockingSequenceEmbedder{
		started: make(chan string, 4),
		release: make(chan struct{}),
	}
	backend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{},
	}
	s, err := NewSession(SessionConfig{
		Engine:   &Engine{impl: &engineImpl{backend: backend}},
		Embedder: emb,
	})
	if err != nil {
		t.Fatal(err)
	}

	s.appendHistory(PromptPart{Role: RoleUser, Text: "p0"})
	s.triggerBackgroundEmbedding()

	select {
	case <-emb.started:
	case <-time.After(2 * time.Second):
		t.Fatal("background embedding did not start")
	}

	turnDone := make(chan error, 1)
	go func() {
		turnDone <- s.RunTurn(context.Background(), "waiting during shutdown")
	}()

	deadline := time.Now().Add(2 * time.Second)
	for !s.turnWaiting.Load() {
		if time.Now().After(deadline) {
			t.Fatal("RunTurn did not enter wait state")
		}
		time.Sleep(time.Millisecond)
	}

	s.Shutdown()
	select {
	case err := <-turnDone:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("RunTurn() error = %v, want context.Canceled", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("RunTurn did not unblock on Shutdown")
	}

	close(emb.release)
	waitCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := s.WaitShutdown(waitCtx); err != nil {
		t.Fatalf("WaitShutdown() error = %v", err)
	}
}

func TestCompactContextWaitsForBackgroundEmbeddingAndReopensClosedEngine(t *testing.T) {
	emb := &blockingSequenceEmbedder{
		started: make(chan string, 8),
		release: make(chan struct{}),
	}
	reopenedBackend := &scriptedSessionBackend{
		conversation: &scriptedSessionConversation{},
	}
	var reopenCalls atomic.Int32
	s, err := NewSession(SessionConfig{
		Embedder:        emb,
		CompactionLimit: 4096,
		ReopenEngine: func(context.Context) (*Engine, error) {
			reopenCalls.Add(1)
			return &Engine{impl: &engineImpl{backend: reopenedBackend}}, nil
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	s.compressor = func(context.Context, string, string) (string, error) {
		return "summary", nil
	}
	defer s.Shutdown()

	s.appendHistory(
		PromptPart{Role: RoleUser, Text: "old 1"},
		PromptPart{Role: RoleModel, Text: "ans 1"},
		PromptPart{Role: RoleUser, Text: "recent 1"},
		PromptPart{Role: RoleModel, Text: "recent ans 1"},
		PromptPart{Role: RoleUser, Text: "recent 2"},
		PromptPart{Role: RoleModel, Text: "recent ans 2"},
	)
	s.triggerBackgroundEmbedding()

	select {
	case <-emb.started:
	case <-time.After(2 * time.Second):
		t.Fatal("background embedding did not start")
	}

	compactDone := make(chan error, 1)
	go func() {
		compactDone <- s.CompactContext(context.Background())
	}()

	deadline := time.Now().Add(2 * time.Second)
	for !s.turnWaiting.Load() {
		if time.Now().After(deadline) {
			t.Fatal("CompactContext did not enter wait state")
		}
		time.Sleep(time.Millisecond)
	}

	close(emb.release)
	select {
	case err := <-compactDone:
		if err != nil {
			t.Fatalf("CompactContext() error = %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("CompactContext did not finish")
	}

	if reopenCalls.Load() != 1 {
		t.Fatalf("reopenCalls = %d, want 1", reopenCalls.Load())
	}
	if s.Engine() == nil {
		t.Fatal("expected s.Engine() to be reopened after CompactContext")
	}
}

func TestSessionStreamsThoughtsWithoutAddingToHistory(t *testing.T) {
	conv := &scriptedSessionConversation{
		responses: [][]ModelEvent{
			{
				ThoughtEvent{Text: "secret reasoning"},
				TextEvent{Text: "visible answer"},
			},
		},
	}
	backend := &scriptedSessionBackend{conversation: conv}
	var thoughts strings.Builder
	var contents strings.Builder
	s, err := NewSession(SessionConfig{
		Engine:    &Engine{impl: &engineImpl{backend: backend}},
		OnThought: func(text string) { thoughts.WriteString(text) },
		OnContent: func(text string) { contents.WriteString(text) },
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Init(); err != nil {
		t.Fatal(err)
	}
	if err := s.RunTurn(context.Background(), "hello"); err != nil {
		t.Fatal(err)
	}
	if thoughts.String() != "secret reasoning" {
		t.Fatalf("thoughts = %q, want %q", thoughts.String(), "secret reasoning")
	}
	if contents.String() != "visible answer" {
		t.Fatalf("contents = %q, want %q", contents.String(), "visible answer")
	}
	if len(s.CanonicalHistory) != 2 {
		t.Fatalf("len(CanonicalHistory) = %d, want 2: %#v", len(s.CanonicalHistory), s.CanonicalHistory)
	}
	if s.CanonicalHistory[1].Text != "visible answer" {
		t.Fatalf("CanonicalHistory[1].Text = %q, want %q", s.CanonicalHistory[1].Text, "visible answer")
	}
	for _, p := range s.CompactedHistory {
		if strings.Contains(p.Text, "secret reasoning") {
			t.Fatalf("CompactedHistory leaked thinking text: %#v", p)
		}
	}
}
