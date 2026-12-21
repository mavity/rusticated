//go:build wasip1

package browser

import (
	"fmt"
	"strconv"

	"ai"
	"ai/assets"
	"github.com/mavity/rusticated/kabibi/usermount"
)

const kabibiIconDataURL = "data:image/svg+xml,%3Csvg%20width%3D%27100%27%20height%3D%27100%27%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20viewBox%3D%276%2017%20100%20100%27%3E%20%3Cg%3E%20%3Cpath%20id%3D%27shell%27%20d%3D%27%20M%208.3%2C105%20L%2041.5%2C104.8%20L%2041.5%2C100%20C%2039.5%2C98.5%2038.3%2C98%2038.3%2C97.3%20C%2038.3%2C90%2038.5%2C83%2038.5%2C79.8%20C%2038.5%2C63%2049%2C49%2061.2%2C49%20C%2074.5%2C49%2086.2%2C61.5%2086.2%2C76.3%20C%2086.2%2C87%2076.5%2C93.3%2066%2C93.3%20C%2059%2C93.3%2055%2C87.5%2055%2C80.8%20C%2055%2C74.5%2059%2C69.8%2063%2C69.8%20C%2065.8%2C69.8%2067.4%2C72.5%2067.4%2C75.8%20C%2067.4%2C77.5%2065%2C78.3%2062.4%2C78.3%20C%2063.5%2C81%2065.5%2C84%2067.3%2C84%20C%2073%2C84%2078.3%2C81%2078.3%2C77%20C%2078.3%2C68%2070.5%2C59.3%2062.3%2C59.3%20C%2053.5%2C59.3%2045%2C69.5%2045%2C79.8%20C%2045%2C92.5%2053.5%2C104.3%2063.8%2C104.3%20C%2083%2C104.3%20102.5%2C90%20102.5%2C75.7%20C%20102.5%2C52%2082.5%2C29.2%2062%2C29.2%20C%2037.5%2C29.2%2013.3%2C52%2013.3%2C74.7%20C%2013.3%2C84%2013.3%2C92%2013.3%2C96.5%20C%2012%2C97.5%209.5%2C98.3%208.5%2C99%20L%208.3%2C105%20Z%27%20stroke%3D%27%23000%27%20fill%3D%27%23000%27%20stroke-linejoin%3D%27round%27%20%2F%3E%20%3Cpath%20id%3D%27red%27%20d%3D%27%20M%2063%2C69.8%20C%2065.8%2C69.8%2067.4%2C72.5%2067.4%2C75.8%20C%2067.4%2C77.5%2065%2C78.3%2062.4%2C78.3%20C%2063.5%2C81%2065.5%2C84%2067.3%2C84%20L%2066%2C93.3%20C%2059%2C93.3%2055%2C87.5%2055%2C80.8%20C%2055%2C74.5%2059%2C69.8%2063%2C69.8%20Z%27%20fill%3D%27%23FF3366%27%20stroke%3D%27%23000%27%20stroke-linejoin%3D%27round%27%20%2F%3E%20%3Cpath%20id%3D%27orange%27%20d%3D%27%20M%2066%2C93.3%20L%2067.3%2C84%20C%2073%2C84%2078.3%2C81%2078.3%2C77%20L%2086.2%2C76.3%20C%2086.2%2C87%2076.5%2C93.3%2066%2C93.3%20Z%27%20fill%3D%27%23FF7700%27%20stroke%3D%27%23000%27%20stroke-linejoin%3D%27round%27%20%2F%3E%20%3Cpath%20id%3D%27yellow%27%20d%3D%27%20M%2086.2%2C76.3%20L%2078.3%2C77%20C%2078.3%2C68%2070.5%2C59.3%2062.3%2C59.3%20L%2061.2%2C49%20C%2074.5%2C49%2086.2%2C61.5%2086.2%2C76.3%20Z%27%20fill%3D%27%23FFCC00%27%20stroke%3D%27%23000%27%20stroke-linejoin%3D%27round%27%20%2F%3E%20%3Cpath%20id%3D%27green%27%20d%3D%27%20M%2061.2%2C49%20L%2062.3%2C59.3%20C%2053.5%2C59.3%2045%2C69.5%2045%2C79.8%20L%2038.5%2C79.8%20C%2038.5%2C63%2049%2C49%2061.2%2C49%20Z%27%20fill%3D%27%2310B981%27%20stroke%3D%27%23000%27%20stroke-linejoin%3D%27round%27%20%2F%3E%20%3Cpath%20id%3D%27blue%27%20d%3D%27%20M%2038.5%2C79.8%20L%2045%2C79.8%20C%2045%2C92.5%2053.5%2C104.3%2063.8%2C104.3%20C%2050%2C104.3%2038.3%2C94%2038.3%2C88%20C%2038.3%2C84%2038.5%2C81.5%2038.5%2C79.8%20Z%27%20fill%3D%27%233B82F6%27%20stroke%3D%27%23000%27%20stroke-linejoin%3D%27round%27%20%2F%3E%20%3Cpath%20id%3D%27outline%27%20d%3D%27%20M%208.3%2C105%20L%2041.5%2C104.8%20L%2041.5%2C100%20C%2039.5%2C98.5%2038.3%2C98%2038.3%2C97.3%20C%2038.3%2C90%2038.5%2C83%2038.5%2C79.8%20C%2038.5%2C63%2049%2C49%2061.2%2C49%20C%2074.5%2C49%2086.2%2C61.5%2086.2%2C76.3%20C%2086.2%2C87%2076.5%2C93.3%2066%2C93.3%20C%2059%2C93.3%2055%2C87.5%2055%2C80.8%20C%2055%2C74.5%2059%2C69.8%2063%2C69.8%20C%2065.8%2C69.8%2067.4%2C72.5%2067.4%2C75.8%20C%2067.4%2C77.5%2065%2C78.3%2062.4%2C78.3%20C%2063.5%2C81%2065.5%2C84%2067.3%2C84%20C%2073%2C84%2078.3%2C81%2078.3%2C77%20C%2078.3%2C68%2070.5%2C59.3%2062.3%2C59.3%20C%2053.5%2C59.3%2045%2C69.5%2045%2C79.8%20C%2045%2C92.5%2053.5%2C104.3%2063.8%2C104.3%20C%2083%2C104.3%20102.5%2C90%20102.5%2C75.7%20C%20102.5%2C52%2082.5%2C29.2%2062%2C29.2%20C%2037.5%2C29.2%2013.3%2C52%2013.3%2C74.7%20C%2013.3%2C84%2013.3%2C92%2013.3%2C96.5%20C%2012%2C97.5%209.5%2C98.3%208.5%2C99%20L%208.3%2C105%20Z%27%20stroke%3D%27%23000%27%20fill%3D%27none%27%20stroke-linejoin%3D%27round%27%20%2F%3E%20%3C%2Fg%3E%20%3C%2Fsvg%3E"

func Install() error {
	if assets.HostOS() != "browser" {
		return nil
	}
	if _, err := ai.EvalJS(`globalThis.MohabbatBrowser && globalThis.MohabbatBrowser.configureUI && globalThis.MohabbatBrowser.configureUI({ iconUrl: ` + strconv.Quote(kabibiIconDataURL) + `, keyCaptions: { Esc: { text: "Panel", color: "cyan" }, F2: { text: "Rename", color: "cyan" }, F4: { text: "Edit", color: "muted" }, F5: { text: "Copy", color: "green" }, F6: { text: "Move", color: "amber" }, F7: { text: "Mkdir", color: "muted" }, F8: { text: "Delete", color: "red" } } })`); err != nil {
		return fmt.Errorf("configure Kabibi browser UI: %w", err)
	}
	return nil
}

func Available() bool {
	return assets.HostOS() == "browser"
}

func Download() error {
	if !Available() {
		return fmt.Errorf("download is only available in the browser")
	}
	if _, err := ai.EvalJS(`(globalThis.MohabbatBrowser || globalThis.KabibiBrowser).downloadLoadedArtifact()`); err != nil {
		return fmt.Errorf("download Kabibi browser artifact: %w", err)
	}
	return nil
}

// MountRequestKey is sent by the browser shortcut to open the guest TUI mount dialog.
const MountRequestKey = "\uE000"

func SelectMountDirectory() (string, error) {
	if !Available() {
		return "", fmt.Errorf("directory mounting is only available in the browser")
	}
	name, err := ai.EvalJS(`(globalThis.MohabbatBrowser || globalThis.KabibiBrowser).selectMountDirectory()`)
	if err != nil {
		return "", fmt.Errorf("select browser directory: %w", err)
	}
	return name, nil
}

func SelectedMountDirectoryName() (string, error) {
	if !Available() {
		return "", fmt.Errorf("directory mounting is only available in the browser")
	}
	name, err := ai.EvalJS(`(globalThis.MohabbatBrowser || globalThis.KabibiBrowser).selectedMountDirectoryName()`)
	if err != nil {
		return "", fmt.Errorf("read selected browser directory: %w", err)
	}
	return name, nil
}

type evalJSDirRPC struct{}

func (evalJSDirRPC) Call(dirID, op string, args map[string]any) ([]byte, error) {
	expr, err := buildMountRPCExpr(dirID, op, args)
	if err != nil {
		return nil, err
	}
	res, err := ai.EvalJS(expr)
	if err != nil {
		return nil, err
	}
	return []byte(res), nil
}

func MountDirectory(path string) error {
	if !Available() {
		return fmt.Errorf("directory mounting is only available in the browser")
	}
	dirID, err := ai.EvalJS(`(globalThis.MohabbatBrowser || globalThis.KabibiBrowser).takePendingMountDirectoryId()`)
	if err != nil {
		return fmt.Errorf("claim browser directory handle: %w", err)
	}
	if dirID == "" {
		return fmt.Errorf("choose a browser directory before mounting it")
	}
	fs := NewBrowserDirFS(dirID, evalJSDirRPC{})
	m, err := usermount.Start(path, fs, false)
	if err != nil {
		return fmt.Errorf("mount browser directory at %q: %w", path, err)
	}
	registerActiveMount(m)
	return nil
}

func CancelMountSelection() error {
	if !Available() {
		return fmt.Errorf("directory mounting is only available in the browser")
	}
	if _, err := ai.EvalJS(`(globalThis.MohabbatBrowser || globalThis.KabibiBrowser).cancelMountSelection()`); err != nil {
		return fmt.Errorf("cancel browser directory selection: %w", err)
	}
	return nil
}
