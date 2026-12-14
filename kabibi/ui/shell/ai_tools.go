package shell

import (
	"ai"
)

const maxKabibiToolOutput = 32768

func truncateToolOutput(s string) string {
	if len(s) > maxKabibiToolOutput {
		return s[:maxKabibiToolOutput] + "\n...[truncated]"
	}
	return s
}

// BuildKabibiTools assembles Kabibi's 5-tool main-agent registry:
// run, run_read, run_send, file_read, and file_write.
func BuildKabibiTools(execSess *ExecutionSession) map[string]ai.Tool {
	tools := make(map[string]ai.Tool, 5)
	registerExecTools(tools, execSess)
	registerFileTools(tools, execSess)
	return tools
}
