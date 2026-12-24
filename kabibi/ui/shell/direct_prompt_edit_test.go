package shell

import (
	"reflect"
	"testing"
)

func TestParseEditArgsDiffFlag(t *testing.T) {
	boolPtr := func(b bool) *bool { return &b }

	cases := []struct {
		name         string
		args         []string
		wantFiles    []string
		wantDiff     *bool
		wantDiffPath string
		wantErr      bool
	}{
		{name: "no flag", args: []string{"a.go"}, wantFiles: []string{"a.go"}, wantDiff: nil},
		{name: "bare --diff before file", args: []string{"--diff", "a.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(true)},
		{name: "bare --diff after file", args: []string{"a.go", "--diff"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(true)},
		{name: "--diff=true", args: []string{"--diff=true", "a.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(true)},
		{name: "--diff=false", args: []string{"--diff=false", "a.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(false)},
		{name: "--diff on", args: []string{"--diff", "on", "a.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(true)},
		{name: "--diff off", args: []string{"--diff", "off", "a.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(false)},
		{name: "--diff 1", args: []string{"--diff", "1", "a.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(true)},
		{name: "--diff 0", args: []string{"--diff", "0", "a.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(false)},
		{name: "--diff=YES", args: []string{"--diff=YES", "a.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(true)},
		{name: "--diff NO", args: []string{"a.go", "--diff", "NO"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(false)},
		{name: "diff against another file", args: []string{"a.go", "--diff", "b.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(true), wantDiffPath: "b.go"},
		{name: "diff=path after file", args: []string{"a.go", "--diff=b.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(true), wantDiffPath: "b.go"},
		{name: "diff=path before file", args: []string{"--diff=b.go", "a.go"}, wantFiles: []string{"a.go"}, wantDiff: boolPtr(true), wantDiffPath: "b.go"},
		{name: "double dash treats --diff as filename", args: []string{"--", "--diff"}, wantFiles: []string{"--diff"}, wantDiff: nil},
		{name: "empty --diff= value", args: []string{"--diff=", "a.go"}, wantErr: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			files, diff, diffPath, err := parseEditArgs(tc.args)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error for args %v", tc.args)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error for args %v: %v", tc.args, err)
			}
			if !reflect.DeepEqual(files, tc.wantFiles) {
				t.Fatalf("files = %v, want %v", files, tc.wantFiles)
			}
			if (diff == nil) != (tc.wantDiff == nil) {
				t.Fatalf("diff = %v, want %v", diff, tc.wantDiff)
			}
			if diff != nil && *diff != *tc.wantDiff {
				t.Fatalf("*diff = %v, want %v", *diff, *tc.wantDiff)
			}
			if diffPath != tc.wantDiffPath {
				t.Fatalf("diffPath = %q, want %q", diffPath, tc.wantDiffPath)
			}
		})
	}
}
