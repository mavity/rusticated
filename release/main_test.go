package main

import (
	"bytes"
	"encoding/base64"
	"image/png"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestBuildIndexWithEmbeddedFavicons(t *testing.T) {
	svg, err := os.ReadFile(filepath.Join("..", "kabibi", "kabibi.svg"))
	if err != nil {
		t.Fatal(err)
	}
	template := []byte("<head>\n  " + sourceFaviconLink + "\n</head>")

	index, err := buildIndexWithEmbeddedFavicons(template, svg)
	if err != nil {
		t.Fatal(err)
	}
	html := string(index)
	if strings.Contains(html, sourceFaviconLink) || strings.Contains(html, "kabibi/kabibi.svg") {
		t.Fatal("staged HTML still references the external Kabibi SVG")
	}

	svgPrefix := `href="data:image/svg+xml,`
	svgStart := strings.Index(html, svgPrefix)
	if svgStart < 0 {
		t.Fatal("staged HTML has no embedded SVG favicon")
	}
	svgStart += len(svgPrefix)
	svgEnd := strings.IndexByte(html[svgStart:], '"')
	if svgEnd < 0 {
		t.Fatal("embedded SVG favicon href is not closed")
	}
	decodedSVG, err := url.PathUnescape(html[svgStart : svgStart+svgEnd])
	if err != nil {
		t.Fatalf("decode embedded SVG URI: %v", err)
	}
	if strings.ContainsAny(decodedSVG, "\r\n") {
		t.Fatal("embedded SVG is not a single line")
	}
	if decodedSVG != strings.Join(strings.Fields(string(svg)), " ") {
		t.Fatal("embedded SVG does not match the whitespace-normalized source")
	}

	pngPrefix := `href="data:image/png;base64,`
	pngStart := strings.Index(html, pngPrefix)
	if pngStart < 0 {
		t.Fatal("staged HTML has no embedded Apple touch icon")
	}
	pngStart += len(pngPrefix)
	pngEnd := strings.IndexByte(html[pngStart:], '"')
	if pngEnd < 0 {
		t.Fatal("embedded PNG href is not closed")
	}
	pngBytes, err := base64.StdEncoding.DecodeString(html[pngStart : pngStart+pngEnd])
	if err != nil {
		t.Fatalf("decode embedded PNG: %v", err)
	}
	icon, err := png.Decode(bytes.NewReader(pngBytes))
	if err != nil {
		t.Fatalf("decode rendered PNG: %v", err)
	}
	if icon.Bounds().Dx() != faviconPNGSize || icon.Bounds().Dy() != faviconPNGSize {
		t.Fatalf("PNG size = %v, want %dx%d", icon.Bounds(), faviconPNGSize, faviconPNGSize)
	}
	if _, _, _, alpha := icon.At(0, 0).RGBA(); alpha != 0 {
		t.Fatalf("PNG background alpha = %d, want transparent", alpha)
	}
	if _, _, _, alpha := icon.At(faviconPNGSize/2, faviconPNGSize/2).RGBA(); alpha == 0 {
		t.Fatal("rendered logo has no visible pixels at its center")
	}
}

func TestBuildIndexWithEmbeddedFaviconsRequiresOneSourceLink(t *testing.T) {
	svg := []byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1"/>`)
	for _, template := range []string{
		"<head></head>",
		"<head>" + sourceFaviconLink + sourceFaviconLink + "</head>",
	} {
		if _, err := buildIndexWithEmbeddedFavicons([]byte(template), svg); err == nil {
			t.Errorf("buildIndexWithEmbeddedFavicons(%q) succeeded, want an error", template)
		}
	}
}

func TestVersionIncrementAndPropagation(t *testing.T) {
	ws := t.TempDir()
	if err := os.MkdirAll(filepath.Join(ws, "rusticated-test"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(ws, "kabibi", "vscode"), 0o755); err != nil {
		t.Fatal(err)
	}

	rootCargo := "[workspace]\nmembers = []\n\n[workspace.package]\nversion = \"0.8.58\"\nedition = \"2024\"\n"
	testCargo := "[package]\nname = \"rusticated-test\"\nversion = \"0.8.58\"\n"
	pkgJSON := "{\n  \"name\": \"kabibi-vscode\",\n  \"version\": \"0.8.58\",\n  \"engines\": { \"vscode\": \"^1.99.0\" }\n}\n"
	pkgLock := "{\n  \"name\": \"kabibi-vscode\",\n  \"version\": \"0.8.58\",\n  \"packages\": {\n    \"\": {\n      \"name\": \"kabibi-vscode\",\n      \"version\": \"0.8.58\"\n    },\n    \"node_modules/dep\": {\n      \"version\": \"1.2.3\"\n    }\n  }\n}\n"

	for path, body := range map[string]string{
		filepath.Join(ws, "Cargo.toml"):                           rootCargo,
		filepath.Join(ws, "rusticated-test", "Cargo.toml"):        testCargo,
		filepath.Join(ws, "kabibi", "vscode", "package.json"):     pkgJSON,
		filepath.Join(ws, "kabibi", "vscode", "package-lock.json"): pkgLock,
	} {
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// Auto patch increment: 0.8.58 -> 0.8.59
	next, err := incrementPatchVersion("0.8.58")
	if err != nil || next != "0.8.59" {
		t.Fatalf("incrementPatchVersion(0.8.58) = %q, %v", next, err)
	}
	if err := propagateVersionFiles(ws, next); err != nil {
		t.Fatalf("propagateVersionFiles(0.8.59): %v", err)
	}

	for _, p := range []string{
		filepath.Join(ws, "Cargo.toml"),
		filepath.Join(ws, "rusticated-test", "Cargo.toml"),
		filepath.Join(ws, "kabibi", "vscode", "package.json"),
	} {
		data, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(data), "0.8.59") || strings.Contains(string(data), "0.8.58") {
			t.Fatalf("file %s not updated to 0.8.59:\n%s", p, string(data))
		}
	}

	lockData, err := os.ReadFile(filepath.Join(ws, "kabibi", "vscode", "package-lock.json"))
	if err != nil {
		t.Fatal(err)
	}
	lockStr := string(lockData)
	if strings.Count(lockStr, `"0.8.59"`) != 2 || !strings.Contains(lockStr, `"1.2.3"`) {
		t.Fatalf("package-lock.json unexpectedly modified:\n%s", lockStr)
	}

	// Explicit leap: -> 1.0.0
	explicit, err := validateExplicitVersion("1.0.0")
	if err != nil || explicit != "1.0.0" {
		t.Fatalf("validateExplicitVersion(1.0.0) = %q, %v", explicit, err)
	}
	if err := propagateVersionFiles(ws, explicit); err != nil {
		t.Fatalf("propagateVersionFiles(1.0.0): %v", err)
	}
	gotRoot, err := os.ReadFile(filepath.Join(ws, "Cargo.toml"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(gotRoot), `version = "1.0.0"`) {
		t.Fatalf("Cargo.toml not updated to 1.0.0:\n%s", string(gotRoot))
	}

	if _, err := validateExplicitVersion("not-a-version"); err == nil {
		t.Fatal("expected validateExplicitVersion to reject invalid version")
	}
}
