package update

import (
	"encoding/json"
	"fmt"
)

const ParkedStateSchemaVersion = 1

// ParkedState captures observable Kabibi session state across an in-process reload.
// It is kept strictly in memory via PAL and never written to disk or environment variables.
type ParkedState struct {
	SchemaVersion int               `json:"schema_version"`
	UpdatedFrom   string            `json:"updated_from,omitempty"`
	UpdatedTo     string            `json:"updated_to,omitempty"`
	Cwd           string            `json:"cwd,omitempty"`
	Env           map[string]string `json:"env,omitempty"`
	Mounts        []string          `json:"mounts,omitempty"`
	CLIFlags      ParkedCLIFlags    `json:"cli_flags,omitempty"`
	FileManager   ParkedFileManager `json:"file_manager,omitempty"`
	PromptInput   string            `json:"prompt_input,omitempty"`
	History       []string          `json:"history,omitempty"`
}

// ParkedCLIFlags stores active CLI options preserved across reload.
type ParkedCLIFlags struct {
	DisableAI bool `json:"disable_ai,omitempty"`
	Verbose   bool `json:"verbose,omitempty"`
}

// ParkedFileManager stores dual-pane file manager state across reload.
type ParkedFileManager struct {
	Visible       bool   `json:"visible,omitempty"`
	ActivePane    string `json:"active_pane,omitempty"`
	LeftPath      string `json:"left_path,omitempty"`
	RightPath     string `json:"right_path,omitempty"`
	LeftSelected  string `json:"left_selected,omitempty"`
	RightSelected string `json:"right_selected,omitempty"`
}

// MarshalParkedState encodes state as UTF-8 JSON with the current schema version.
func MarshalParkedState(st ParkedState) ([]byte, error) {
	if st.SchemaVersion == 0 {
		st.SchemaVersion = ParkedStateSchemaVersion
	}
	return json.Marshal(st)
}

// UnmarshalParkedState decodes JSON state, ignoring unknown fields for cross-version compatibility.
func UnmarshalParkedState(data []byte) (ParkedState, error) {
	var st ParkedState
	if err := json.Unmarshal(data, &st); err != nil {
		return ParkedState{}, fmt.Errorf("decode parked reload state: %w", err)
	}
	return st, nil
}
