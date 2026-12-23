package gitcore

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/filemode"
	"github.com/go-git/go-git/v5/plumbing/object"
	"github.com/go-git/go-git/v5/storage/memory"
)

func TestParseGitHubHTTPSURL(t *testing.T) {
	tests := []struct {
		raw   string
		owner string
		repo  string
		ok    bool
	}{
		{"https://github.com/mavity/rusticated.git", "mavity", "rusticated", true},
		{"https://github.com/mavity/rusticated/", "mavity", "rusticated", true},
		{"https://GITHUB.COM/octocat/hello-world", "octocat", "hello-world", true},
		{"https://gitlab.com/mavity/rusticated.git", "", "", false},
		{"ssh://git@github.com/mavity/rusticated.git", "", "", false},
		{"https://github.com/only-owner", "", "", false},
	}
	for _, tc := range tests {
		owner, repo, ok := ParseGitHubHTTPSURL(tc.raw)
		if ok != tc.ok || owner != tc.owner || repo != tc.repo {
			t.Fatalf("ParseGitHubHTTPSURL(%q) = (%q, %q, %v), want (%q, %q, %v)", tc.raw, owner, repo, ok, tc.owner, tc.repo, tc.ok)
		}
	}
}

func TestGitHubRESTClientListFetchAndPush(t *testing.T) {
	// Prepare a local in-memory repo with one commit + blob.
	src := memory.NewStorage()
	blobObj := src.NewEncodedObject()
	blobObj.SetType(plumbing.BlobObject)
	bw, err := blobObj.Writer()
	if err != nil {
		t.Fatal(err)
	}
	_, _ = bw.Write([]byte("hello world\n"))
	_ = bw.Close()
	blobHash, err := src.SetEncodedObject(blobObj)
	if err != nil {
		t.Fatal(err)
	}
	tree := &object.Tree{
		Entries: []object.TreeEntry{
			{Name: "README.md", Mode: filemode.Regular, Hash: blobHash},
		},
	}
	treeHash, err := storeEncodedObject(src, plumbing.TreeObject, tree)
	if err != nil {
		t.Fatal(err)
	}
	when := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	commit := &object.Commit{
		Author:    object.Signature{Name: "Octocat", Email: "octo@example.com", When: when},
		Committer: object.Signature{Name: "Octocat", Email: "octo@example.com", When: when},
		Message:   "initial commit\n",
		TreeHash:  treeHash,
	}
	commitHash, err := storeEncodedObject(src, plumbing.CommitObject, commit)
	if err != nil {
		t.Fatal(err)
	}

	var pushedRef string
	var pushedSHA string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer test-pat" {
			http.Error(w, `{"message":"bad credentials"}`, http.StatusUnauthorized)
			return
		}
		switch r.Method + " " + r.URL.Path {
		case "GET /repos/octo/demo":
			_ = json.NewEncoder(w).Encode(map[string]any{"default_branch": "main"})
		case "GET /repos/octo/demo/git/matching-refs/":
			_ = json.NewEncoder(w).Encode([]map[string]any{
				{"ref": "refs/heads/main", "object": map[string]string{"sha": commitHash.String(), "type": "commit"}},
			})
		case "GET /repos/octo/demo/git/commits/" + commitHash.String():
			_ = json.NewEncoder(w).Encode(map[string]any{
				"sha":       commitHash.String(),
				"tree":      map[string]string{"sha": treeHash.String()},
				"parents":   []any{},
				"author":    map[string]string{"name": "Octocat", "email": "octo@example.com", "date": when.Format(time.RFC3339)},
				"committer": map[string]string{"name": "Octocat", "email": "octo@example.com", "date": when.Format(time.RFC3339)},
				"message":   "initial commit\n",
			})
		case "GET /repos/octo/demo/git/trees/" + treeHash.String():
			_ = json.NewEncoder(w).Encode(map[string]any{
				"sha":       treeHash.String(),
				"truncated": false,
				"tree": []map[string]string{
					{"path": "README.md", "mode": "100644", "type": "blob", "sha": blobHash.String()},
				},
			})
		case "GET /repos/octo/demo/git/blobs/" + blobHash.String():
			_ = json.NewEncoder(w).Encode(map[string]any{
				"sha":      blobHash.String(),
				"encoding": "base64",
				"content":  base64.StdEncoding.EncodeToString([]byte("hello world\n")),
			})
		case "POST /repos/octo/demo/git/blobs":
			_ = json.NewEncoder(w).Encode(map[string]string{"sha": blobHash.String()})
		case "POST /repos/octo/demo/git/trees":
			_ = json.NewEncoder(w).Encode(map[string]string{"sha": treeHash.String()})
		case "POST /repos/octo/demo/git/commits":
			_ = json.NewEncoder(w).Encode(map[string]string{"sha": commitHash.String()})
		case "POST /repos/octo/demo/git/refs":
			var body struct {
				Ref string `json:"ref"`
				SHA string `json:"sha"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			pushedRef = body.Ref
			pushedSHA = body.SHA
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]string{"ref": body.Ref})
		default:
			http.Error(w, "unexpected request: "+r.Method+" "+r.URL.Path, http.StatusNotFound)
		}
	}))
	t.Cleanup(server.Close)

	client := &GitHubRESTClient{
		BaseURL:    server.URL,
		HTTPClient: server.Client(),
		Token:      "test-pat",
	}
	refs, defaultBranch, err := client.ListRefs(t.Context(), "octo", "demo")
	if err != nil {
		t.Fatalf("ListRefs: %v", err)
	}
	if defaultBranch != "main" || len(refs) != 1 || refs[0].Hash != commitHash {
		t.Fatalf("ListRefs = (%+v, %q)", refs, defaultBranch)
	}

	dst := memory.NewStorage()
	if err := client.FetchCommitsIntoStorer(t.Context(), dst, "octo", "demo", []plumbing.Hash{commitHash}, 1); err != nil {
		t.Fatalf("FetchCommitsIntoStorer: %v", err)
	}
	if err := dst.HasEncodedObject(blobHash); err != nil {
		t.Fatalf("expected blob %s fetched into storer: %v", blobHash, err)
	}

	finalHash, drifted, err := client.PushRef(t.Context(), src, "octo", "demo", "refs/heads/feature", commitHash, plumbing.ZeroHash, false)
	if err != nil {
		t.Fatalf("PushRef: %v", err)
	}
	if drifted || finalHash != commitHash || pushedRef != "refs/heads/feature" || pushedSHA != commitHash.String() {
		t.Fatalf("PushRef = (%s, drifted=%v) ref=%q sha=%q", finalHash, drifted, pushedRef, pushedSHA)
	}
}

func TestGitHubRESTClientEmptyRepoConflict(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/repos/octo/empty" {
			_ = json.NewEncoder(w).Encode(map[string]any{"default_branch": "main"})
			return
		}
		http.Error(w, `{"message":"Git Repository is empty."}`, http.StatusConflict)
	}))
	t.Cleanup(server.Close)

	client := &GitHubRESTClient{BaseURL: server.URL, HTTPClient: server.Client()}
	refs, defaultBranch, err := client.ListRefs(t.Context(), "octo", "empty")
	if err != nil || len(refs) != 0 || defaultBranch != "main" {
		t.Fatalf("ListRefs(empty) = (%+v, %q, %v)", refs, defaultBranch, err)
	}
	_, err = client.doJSON(t.Context(), http.MethodPost, "/repos/octo/empty/git/blobs", map[string]string{}, nil)
	if !errors.Is(err, ErrGitHubRepoEmpty) {
		t.Fatalf("expected ErrGitHubRepoEmpty, got %v", err)
	}
}
