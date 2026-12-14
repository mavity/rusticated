package slashcmd

import (
	"reflect"
	"testing"
)

func TestMatchesFiltersBrowserCommands(t *testing.T) {
	nonBrowser := Matches("/pa", false)
	if len(nonBrowser) != 1 || nonBrowser[0].Name != "/panels" {
		t.Fatalf("non-browser /pa matches = %#v", nonBrowser)
	}

	browser := Matches("/mo", true)
	names := make([]string, len(browser))
	for i, command := range browser {
		names[i] = command.Name
	}
	want := []string{"/model", "/mount"}
	if !reflect.DeepEqual(names, want) {
		t.Fatalf("browser /mo matches = %#v, want %#v", names, want)
	}
}

func TestMountCommandIsBrowserOnly(t *testing.T) {
	command, ok := Lookup("/mount")
	if !ok {
		t.Fatal("/mount is not registered")
	}
	if !command.BrowserOnly {
		t.Fatal("/mount should be browser-only")
	}

	for _, command := range Commands(false) {
		if command.Name == "/mount" {
			t.Fatal("/mount appeared in the non-browser command list")
		}
	}
}

func TestInputToken(t *testing.T) {
	for _, tt := range []struct {
		input string
		token string
		args  string
		slash bool
	}{
		{input: "/panels", token: "/panels", slash: true},
		{input: "  /panels  one two", token: "/panels", args: "one two", slash: true},
		{input: "echo /panels", slash: false},
	} {
		token, args, isSlash := InputToken(tt.input)
		if token != tt.token || args != tt.args || isSlash != tt.slash {
			t.Errorf("InputToken(%q) = (%q, %q, %t), want (%q, %q, %t)",
				tt.input, token, args, isSlash, tt.token, tt.args, tt.slash)
		}
	}
}

func TestParseSlashCommand(t *testing.T) {
	invocation, recognized, err := Parse(`/copy "file with spaces.txt" target`)
	if err != nil {
		t.Fatal(err)
	}
	if !recognized {
		t.Fatal("slash command was not recognized")
	}
	if invocation.Name != "/copy" {
		t.Fatalf("command name = %q, want /copy", invocation.Name)
	}
	if want := []string{"file with spaces.txt", "target"}; !reflect.DeepEqual(invocation.Args, want) {
		t.Fatalf("arguments = %#v, want %#v", invocation.Args, want)
	}
}

func TestParseSlashCommandRejectsShellOperatorsAndExpansions(t *testing.T) {
	for _, line := range []string{
		"/copy source target | cat",
		"/copy $SOURCE target",
		"/copy source > output",
	} {
		_, recognized, err := Parse(line)
		if !recognized || err == nil {
			t.Errorf("Parse(%q) = recognized %t, error %v; want recognized with error", line, recognized, err)
		}
	}
}
