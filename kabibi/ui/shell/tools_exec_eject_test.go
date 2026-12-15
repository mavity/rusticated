package shell

import (
	"context"
	"encoding/json"
	"io"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"ai"
)

type testManagedPTYHandle struct {
	mu     sync.Mutex
	writes []byte
	closed bool
}

func (p *testManagedPTYHandle) Read([]byte) (int, error) {
	return 0, io.EOF
}

func (p *testManagedPTYHandle) Write(data []byte) (int, error) {
	p.mu.Lock()
	p.writes = append(p.writes, data...)
	p.mu.Unlock()
	return len(data), nil
}

func (p *testManagedPTYHandle) Close() error {
	p.mu.Lock()
	p.closed = true
	p.mu.Unlock()
	return nil
}

func (*testManagedPTYHandle) Resize(int, int) error { return nil }
func (*testManagedPTYHandle) Wait() error           { return nil }
func (*testManagedPTYHandle) Fd() uintptr           { return 0 }

func TestRegisteredRunToolsUseManagedJobID(t *testing.T) {
	es, err := NewExecutionSession(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer es.Close()

	tools := BuildKabibiTools(es)
	runResult, err := tools["run"].Execute(context.Background(), ai.ToolCall{
		Name:         "run",
		RawArguments: json.RawMessage(`{"command":"while :; do :; done","timeout_sec":1}`),
	}, nil)
	if err != nil {
		t.Fatalf("registered run tool: %v", err)
	}
	runOutput, ok := runResult.(string)
	if !ok {
		t.Fatalf("registered run result has type %T, want string", runResult)
	}
	const idPrefix = "`id: "
	idStart := strings.Index(runOutput, idPrefix)
	if idStart < 0 {
		t.Fatalf("registered run result = %q, want a managed running job id", runOutput)
	}
	idStart += len(idPrefix)
	idEnd := strings.Index(runOutput[idStart:], ",")
	if idEnd < 0 {
		t.Fatalf("registered run result = %q, missing running job metadata", runOutput)
	}
	idText := strings.Trim(runOutput[idStart:idStart+idEnd], "`")
	id, err := strconv.Atoi(idText)
	if err != nil || id <= 0 {
		t.Fatalf("registered run result id = %q, want positive integer (error %v)", idText, err)
	}

	job, ok := es.LookupManagedPTY(id)
	if !ok {
		t.Fatalf("registered run job %d was not found", id)
	}
	handle := &testManagedPTYHandle{}
	job.mu.Lock()
	job.ptyHandle = handle
	job.mu.Unlock()
	job.appendOutput([]byte("captured-managed-output\n"))

	readArgs, err := json.Marshal(map[string]any{
		"id":       id,
		"wait_ms":  1,
		"only_new": false,
	})
	if err != nil {
		t.Fatal(err)
	}
	readResult, err := tools["run_read"].Execute(context.Background(), ai.ToolCall{
		Name:         "run_read",
		RawArguments: readArgs,
	}, nil)
	if err != nil {
		t.Fatalf("registered run_read: %v", err)
	}
	readOutput, ok := readResult.(string)
	if !ok {
		t.Fatalf("registered run_read result = %#v", readResult)
	}
	if !strings.Contains(readOutput, "captured-managed-output") || !strings.Contains(readOutput, "Running") {
		t.Fatalf("registered run_read result = %q", readOutput)
	}

	inputArgs, err := json.Marshal(map[string]any{
		"id":      id,
		"input":   "answer<enter>",
		"wait_ms": 1,
	})
	if err != nil {
		t.Fatal(err)
	}
	inputResult, err := tools["run_send"].Execute(context.Background(), ai.ToolCall{
		Name:         "run_send",
		RawArguments: inputArgs,
	}, nil)
	if err != nil {
		t.Fatalf("registered run_send: %v", err)
	}
	inputOutput, ok := inputResult.(string)
	if !ok || !strings.Contains(inputOutput, "Running") {
		t.Fatalf("registered run_send result = %#v", inputResult)
	}
	handle.mu.Lock()
	gotInput := string(handle.writes)
	handle.mu.Unlock()
	if gotInput != "answer\r" {
		t.Fatalf("registered run_send wrote %q, want translated input %q", gotInput, "answer\\r")
	}

	unknownArgs, err := json.Marshal(map[string]any{"id": 999999, "input": "answer"})
	if err != nil {
		t.Fatal(err)
	}
	_, err = tools["run_send"].Execute(context.Background(), ai.ToolCall{
		Name:         "run_send",
		RawArguments: unknownArgs,
	}, nil)
	if err == nil || !strings.Contains(err.Error(), "run id=999999 not found") {
		t.Fatalf("registered run_send unknown-id error = %v", err)
	}

	signalArgs, err := json.Marshal(map[string]any{"id": id, "signal": "SIGTERM"})
	if err != nil {
		t.Fatal(err)
	}
	killResult, err := tools["run_send"].Execute(context.Background(), ai.ToolCall{
		Name:         "run_send",
		RawArguments: signalArgs,
	}, nil)
	if err != nil {
		t.Fatalf("registered run_send SIGTERM: %v", err)
	}
	killOutput, ok := killResult.(string)
	if !ok || !strings.Contains(killOutput, "Exited") {
		t.Fatalf("registered run_send SIGTERM result = %#v, want exited status", killResult)
	}
	select {
	case <-job.doneCh:
	case <-time.After(5 * time.Second):
		t.Fatal("registered run_send did not wait for interpreter completion")
	}
	handle.mu.Lock()
	closed := handle.closed
	handle.mu.Unlock()
	if !closed {
		t.Fatal("registered run_send did not close the managed PTY")
	}
}
