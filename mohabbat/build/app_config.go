package build

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

type AppConfig struct {
	DefaultMounts []string           `json:"defaultMounts,omitempty"`
	ShallowMounts []ShallowMountSpec `json:"shallowMounts,omitempty"`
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
	seen := map[string]bool{}
	var shallowSpecs []ShallowMountSpec
	needsC := false
	hasC := false
	for _, m := range mounts {
		def, ok := getShallowToolchainDef(m)
		if !ok || seen[def.canonical] {
			continue
		}
		seen[def.canonical] = true
		if def.canonical == "c" {
			hasC = true
		}
		if def.canonical == "rust" || def.canonical == "python" || def.canonical == "node" {
			needsC = true
		}
		spec, err := buildShallowMountSpec(def.canonical)
		if err != nil {
			return "", err
		}
		shallowSpecs = append(shallowSpecs, spec)
	}
	if needsC && !hasC && !seen["c"] {
		spec, err := buildShallowMountSpec("c")
		if err != nil {
			return "", err
		}
		shallowSpecs = append([]ShallowMountSpec{spec}, shallowSpecs...)
		mounts = append([]string{"c"}, mounts...)
	}
	payload, err := json.Marshal(AppConfig{
		DefaultMounts: mounts,
		ShallowMounts: shallowSpecs,
	})
	if err != nil {
		return "", err
	}
	if err := writeFileIfChanged(outPath, payload, 0o644); err != nil {
		return "", err
	}
	return outPath, nil
}

func appendUleb128(dst []byte, v uint32) []byte {
	for {
		b := byte(v & 0x7f)
		v >>= 7
		if v != 0 {
			b |= 0x80
		}
		dst = append(dst, b)
		if v == 0 {
			return dst
		}
	}
}

// appendWasmCustomSection appends a valid WASM custom section (id=0) to wasmBytes.
func appendWasmCustomSection(wasmBytes []byte, name string, payload []byte) []byte {
	if len(wasmBytes) < 8 || string(wasmBytes[:4]) != "\x00asm" {
		return wasmBytes
	}
	var secBody []byte
	secBody = appendUleb128(secBody, uint32(len(name)))
	secBody = append(secBody, name...)
	secBody = append(secBody, payload...)

	out := make([]byte, 0, len(wasmBytes)+1+5+len(secBody))
	out = append(out, wasmBytes...)
	out = append(out, 0x00) // custom section id
	out = appendUleb128(out, uint32(len(secBody)))
	out = append(out, secBody...)
	return out
}
