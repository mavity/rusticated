package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

type AppConfig struct {
	DefaultMounts []string `json:"defaultMounts,omitempty"`
}

// readAppDefaultMounts reads optional default_mounts from the target project's
// existing descriptor (go.mod comment or Cargo.toml [package.metadata.mohabbat]).
func readAppDefaultMounts(targetDir string) ([]string, error) {
	if targetDir == "" {
		return nil, nil
	}

	if data, err := os.ReadFile(filepath.Join(targetDir, "go.mod")); err == nil {
		for _, line := range strings.Split(string(data), "\n") {
			trimmed := strings.TrimSpace(line)
			if !strings.HasPrefix(trimmed, "//") {
				continue
			}
			comment := strings.TrimSpace(strings.TrimPrefix(trimmed, "//"))
			if strings.HasPrefix(comment, "mohabbat:default_mounts=") {
				raw := strings.TrimPrefix(comment, "mohabbat:default_mounts=")
				return parseMountList(raw), nil
			}
		}
	}

	if data, err := os.ReadFile(filepath.Join(targetDir, "Cargo.toml")); err == nil {
		inSection := false
		for _, line := range strings.Split(string(data), "\n") {
			trimmed := strings.TrimSpace(line)
			if trimmed == "" || strings.HasPrefix(trimmed, "#") {
				continue
			}
			if strings.HasPrefix(trimmed, "[") {
				inSection = trimmed == "[package.metadata.mohabbat]"
				continue
			}
			if inSection && strings.HasPrefix(trimmed, "default_mounts") {
				if eq := strings.IndexByte(trimmed, '='); eq >= 0 {
					val := strings.TrimSpace(trimmed[eq+1:])
					val = strings.TrimPrefix(val, "[")
					val = strings.TrimSuffix(val, "]")
					return parseMountList(val), nil
				}
			}
		}
	}

	return nil, nil
}

func parseMountList(raw string) []string {
	var out []string
	for _, part := range strings.Split(raw, ",") {
		s := strings.TrimSpace(part)
		s = strings.Trim(s, `"'`)
		s = strings.TrimSpace(s)
		if s != "" {
			out = append(out, s)
		}
	}
	return out
}

func writeAppConfigIfNeeded(targetDir, outPath string) (string, error) {
	mounts, err := readAppDefaultMounts(targetDir)
	if err != nil || len(mounts) == 0 {
		return "", err
	}
	payload, err := json.Marshal(AppConfig{DefaultMounts: mounts})
	if err != nil {
		return "", err
	}
	if err := writeFileIfChanged(outPath, payload, 0o644); err != nil {
		return "", err
	}
	return outPath, nil
}
