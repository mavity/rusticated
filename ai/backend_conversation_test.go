package ai

import (
	"encoding/json"
	"errors"
	"testing"
)

type conversationConfigTestDriver struct {
	LMDriver
	ptrs                map[uint64]string
	nextPtr             uint64
	systemJSON          string
	toolsJSON           string
	messagesJSON        string
	streamChannels      []string
	constrainedDecoding []bool
	setterErr           error
	conversationCreates int
}

func (d *conversationConfigTestDriver) stringToCPtr(s string) (uint64, func(), error) {
	if d.ptrs == nil {
		d.ptrs = make(map[uint64]string)
	}
	d.nextPtr++
	ptr := d.nextPtr
	d.ptrs[ptr] = s
	return ptr, func() {}, nil
}

func (*conversationConfigTestDriver) cfgCreate() (uint64, error) { return 1, nil }
func (*conversationConfigTestDriver) cfgDelete(uint64)         {}
func (d *conversationConfigTestDriver) cfgSetTools(_ uint64, ptr uint64) error {
	d.toolsJSON = d.ptrs[ptr]
	return nil
}
func (d *conversationConfigTestDriver) cfgSetSystemMessage(_ uint64, ptr uint64) error {
	d.systemJSON = d.ptrs[ptr]
	return nil
}
func (d *conversationConfigTestDriver) cfgSetEnableConstrainedDecoding(_ uint64, enable bool) error {
	d.constrainedDecoding = append(d.constrainedDecoding, enable)
	return d.setterErr
}
func (d *conversationConfigTestDriver) cfgSetStreamToolCalls(_ uint64, enable bool, ptr uint64) error {
	if enable {
		d.streamChannels = append(d.streamChannels, d.ptrs[ptr])
	}
	return nil
}
func (d *conversationConfigTestDriver) cfgSetMessages(_ uint64, ptr uint64) error {
	d.messagesJSON = d.ptrs[ptr]
	return nil
}
func (d *conversationConfigTestDriver) convCreate(uint64, uint64) (uint64, error) {
	d.conversationCreates++
	return 2, nil
}
func (*conversationConfigTestDriver) convDelete(uint64) {}

func TestNewConversationEnablesConstrainedDecodingWhenToolsArePresent(t *testing.T) {
	tests := []struct {
		name       string
		config     ConversationConfig
		wantEnable bool
	}{
		{
			name: "with tools",
			config: ConversationConfig{
				Tools: []map[string]any{{"type": "function"}},
			},
			wantEnable: true,
		},
		{
			name:       "without tools",
			config:     ConversationConfig{},
			wantEnable: false,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			driver := &conversationConfigTestDriver{}
			backend := &drvEngineBackend{drv: driver, engine: 1}

			conv, err := backend.NewConversation(test.config)
			if err != nil {
				t.Fatalf("NewConversation() error = %v", err)
			}
			defer conv.Close()

			if len(driver.constrainedDecoding) != 1 || driver.constrainedDecoding[0] != test.wantEnable {
				t.Fatalf("constrained-decoding settings = %v, want [%t]", driver.constrainedDecoding, test.wantEnable)
			}
			if driver.conversationCreates != 1 {
				t.Fatalf("conversation creates = %d, want 1", driver.conversationCreates)
			}
		})
	}
}

func TestNewConversationReturnsConstrainedDecodingConfigurationError(t *testing.T) {
	setterErr := errors.New("setter failed")
	driver := &conversationConfigTestDriver{setterErr: setterErr}
	backend := &drvEngineBackend{drv: driver, engine: 1}

	conv, err := backend.NewConversation(ConversationConfig{
		Tools: []map[string]any{{"type": "function"}},
	})
	if err == nil || !errors.Is(err, setterErr) {
		t.Fatalf("NewConversation() error = %v, want wrapped setter error", err)
	}
	if conv != nil {
		t.Fatal("NewConversation() returned a conversation after configuration failed")
	}
	if driver.conversationCreates != 0 {
		t.Fatalf("conversation creates = %d, want 0 after configuration failure", driver.conversationCreates)
	}
}

func TestNewConversationSerializesConfigPayloadsToLiteRT(t *testing.T) {
	driver := &conversationConfigTestDriver{}
	backend := &drvEngineBackend{drv: driver, engine: 1}

	conv, err := backend.NewConversation(ConversationConfig{
		SystemMessage: "You are concise.",
		Tools: []map[string]any{{
			"type": "function",
			"function": map[string]any{
				"name":        "run",
				"description": "run shell command",
				"parameters":  map[string]any{"type": "object"},
			},
		}},
		History: []PromptPart{
			{Role: RoleUser, Text: "What is the oldest bridge in Paris?"},
			{Role: RoleModel, Text: "Pont Neuf."},
		},
	})
	if err != nil {
		t.Fatalf("NewConversation() error = %v", err)
	}
	defer conv.Close()

	var sysPayload map[string]any
	if err := json.Unmarshal([]byte(driver.systemJSON), &sysPayload); err != nil {
		t.Fatalf("invalid systemJSON %q: %v", driver.systemJSON, err)
	}
	var toolsPayload []map[string]any
	if err := json.Unmarshal([]byte(driver.toolsJSON), &toolsPayload); err != nil || len(toolsPayload) != 1 {
		t.Fatalf("invalid toolsJSON %q: err=%v", driver.toolsJSON, err)
	}
	if len(driver.streamChannels) != 1 || driver.streamChannels[0] == "" {
		t.Fatalf("streamChannels = %v, want non-empty channel prefix", driver.streamChannels)
	}
	var msgsPayload []map[string]any
	if err := json.Unmarshal([]byte(driver.messagesJSON), &msgsPayload); err != nil || len(msgsPayload) != 2 {
		t.Fatalf("invalid messagesJSON %q: err=%v", driver.messagesJSON, err)
	}
}
