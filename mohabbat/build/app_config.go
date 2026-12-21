package build

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

type AppConfig struct {
	DefaultMounts    []string           `json:"defaultMounts,omitempty"`
	ShallowMounts    []ShallowMountSpec `json:"shallowMounts,omitempty"`
	WebDefaultMounts []string           `json:"webDefaultMounts,omitempty"`
	WebShallowMounts []ShallowMountSpec `json:"webShallowMounts,omitempty"`
	UserlandMounts   bool               `json:"userlandMounts,omitempty"`
}

func readAppBoolDirective(targetDir, goPrefix string) bool {
	if targetDir == "" {
		return false
	}
	data, err := os.ReadFile(filepath.Join(targetDir, "go.mod"))
	if err != nil {
		return false
	}
	for _, line := range strings.Split(string(data), "\n") {
		trimmed := strings.TrimSpace(line)
		if !strings.HasPrefix(trimmed, "//") {
			continue
		}
		comment := strings.TrimSpace(strings.TrimPrefix(trimmed, "//"))
		if strings.HasPrefix(comment, goPrefix) {
			val := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(comment, goPrefix)))
			return val == "true" || val == "1" || val == "yes"
		}
	}
	return false
}

// readAppDefaultMounts reads optional default_mounts from the target project's
// existing descriptor (go.mod comment or Cargo.toml [package.metadata.mohabbat]).
// default_mounts applies to all hosts (native desktop, Node, and browser).
func readAppDefaultMounts(targetDir string) ([]string, error) {
	return readAppMountDirective(targetDir, "mohabbat:default_mounts=", "default_mounts")
}

// readAppWebDefaultMounts reads optional web_default_mounts from the target
// project's descriptor. web_default_mounts applies only to the browser loader
// and is ignored by native desktop and Node hosts.
func readAppWebDefaultMounts(targetDir string) ([]string, error) {
	return readAppMountDirective(targetDir, "mohabbat:web_default_mounts=", "web_default_mounts")
}

func readAppMountDirective(targetDir, goPrefix, cargoKey string) ([]string, error) {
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
			if strings.HasPrefix(comment, goPrefix) {
				raw := strings.TrimPrefix(comment, goPrefix)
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
			if inSection && strings.HasPrefix(trimmed, cargoKey) {
				rest := strings.TrimSpace(strings.TrimPrefix(trimmed, cargoKey))
				if strings.HasPrefix(rest, "=") {
					val := strings.TrimSpace(rest[1:])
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

func expandShallowMounts(mounts []string) ([]string, []ShallowMountSpec, error) {
	if len(mounts) == 0 {
		return nil, nil, nil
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
			return nil, nil, err
		}
		shallowSpecs = append(shallowSpecs, spec)
	}
	if needsC && !hasC && !seen["c"] {
		spec, err := buildShallowMountSpec("c")
		if err != nil {
			return nil, nil, err
		}
		shallowSpecs = append([]ShallowMountSpec{spec}, shallowSpecs...)
		mounts = append([]string{"c"}, mounts...)
	}
	return mounts, shallowSpecs, nil
}

func writeAppConfigIfNeeded(targetDir, outPath string) (string, error) {
	mounts, err := readAppDefaultMounts(targetDir)
	if err != nil {
		return "", err
	}
	webMounts, err := readAppWebDefaultMounts(targetDir)
	if err != nil {
		return "", err
	}
	userlandMounts := readAppBoolDirective(targetDir, "mohabbat:userland_mounts=")
	if len(mounts) == 0 && len(webMounts) == 0 && !userlandMounts {
		return "", nil
	}
	mounts, shallowSpecs, err := expandShallowMounts(mounts)
	if err != nil {
		return "", err
	}
	webMounts, webShallowSpecs, err := expandShallowMounts(webMounts)
	if err != nil {
		return "", err
	}
	payload, err := json.Marshal(AppConfig{
		DefaultMounts:    mounts,
		ShallowMounts:    shallowSpecs,
		WebDefaultMounts: webMounts,
		WebShallowMounts: webShallowSpecs,
		UserlandMounts:   userlandMounts,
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
