package gitcore

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/filemode"
	"github.com/go-git/go-git/v5/plumbing/object"
	"github.com/go-git/go-git/v5/storage"
)

const defaultGitHubAPIBaseURL = "https://api.github.com"

// ErrGitHubRepoEmpty is returned when GitHub's Git Data API reports HTTP 409
// on an empty repository.
var ErrGitHubRepoEmpty = errors.New("GitHub repository is empty; create an initial commit on GitHub before pushing via REST API")

// GitHubRef represents a single reference returned by GitHub's REST API.
type GitHubRef struct {
	Name plumbing.ReferenceName
	Hash plumbing.Hash
}

// GitHubRESTClient channels Git remote operations against github.com through
// CORS-enabled api.github.com Git Data endpoints.
type GitHubRESTClient struct {
	BaseURL    string
	HTTPClient *http.Client
	Token      string
}

// ParseGitHubHTTPSURL extracts owner and repo from an https://github.com/<owner>/<repo>[.git] URL.
func ParseGitHubHTTPSURL(raw string) (owner, repo string, ok bool) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return "", "", false
	}
	if !strings.EqualFold(u.Scheme, "https") || !strings.EqualFold(u.Hostname(), "github.com") {
		return "", "", false
	}
	p := strings.Trim(u.Path, "/")
	parts := strings.Split(p, "/")
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return "", "", false
	}
	name := strings.TrimSuffix(parts[1], ".git")
	if name == "" {
		return "", "", false
	}
	return parts[0], name, true
}

func (c *GitHubRESTClient) baseURL() string {
	if c != nil && strings.TrimSpace(c.BaseURL) != "" {
		return strings.TrimRight(c.BaseURL, "/")
	}
	return defaultGitHubAPIBaseURL
}

func (c *GitHubRESTClient) httpClient() *http.Client {
	if c != nil && c.HTTPClient != nil {
		return c.HTTPClient
	}
	return http.DefaultClient
}

func (c *GitHubRESTClient) doJSON(ctx context.Context, method, path string, reqBody any, out any) (int, error) {
	var bodyReader io.Reader
	if reqBody != nil {
		encoded, err := json.Marshal(reqBody)
		if err != nil {
			return 0, fmt.Errorf("encode GitHub API request: %w", err)
		}
		bodyReader = bytes.NewReader(encoded)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL()+path, bodyReader)
	if err != nil {
		return 0, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if c != nil && strings.TrimSpace(c.Token) != "" {
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(c.Token))
	}

	resp, err := c.httpClient().Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()

	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return resp.StatusCode, err
	}
	if resp.StatusCode == http.StatusConflict && strings.Contains(strings.ToLower(string(data)), "empty") {
		return resp.StatusCode, ErrGitHubRepoEmpty
	}
	if resp.StatusCode >= 400 {
		var apiErr struct {
			Message string `json:"message"`
		}
		_ = json.Unmarshal(data, &apiErr)
		if apiErr.Message != "" {
			return resp.StatusCode, fmt.Errorf("GitHub API %s %s: HTTP %d: %s", method, path, resp.StatusCode, apiErr.Message)
		}
		return resp.StatusCode, fmt.Errorf("GitHub API %s %s: HTTP %d", method, path, resp.StatusCode)
	}
	if out != nil && len(data) > 0 {
		if err := json.Unmarshal(data, out); err != nil {
			return resp.StatusCode, fmt.Errorf("decode GitHub API response for %s: %w", path, err)
		}
	}
	return resp.StatusCode, nil
}

type ghRepoInfo struct {
	DefaultBranch string `json:"default_branch"`
}

type ghRefObject struct {
	SHA  string `json:"sha"`
	Type string `json:"type"`
}

type ghRefResponse struct {
	Ref    string      `json:"ref"`
	Object ghRefObject `json:"object"`
}

type ghSignature struct {
	Name  string `json:"name"`
	Email string `json:"email"`
	Date  string `json:"date"`
}

type ghCommitParent struct {
	SHA string `json:"sha"`
}

type ghCommitResponse struct {
	SHA       string           `json:"sha"`
	Tree      ghRefObject      `json:"tree"`
	Parents   []ghCommitParent `json:"parents"`
	Author    ghSignature      `json:"author"`
	Committer ghSignature      `json:"committer"`
	Message   string           `json:"message"`
}

type ghTreeEntry struct {
	Path string `json:"path"`
	Mode string `json:"mode"`
	Type string `json:"type"`
	SHA  string `json:"sha"`
}

type ghTreeResponse struct {
	SHA       string        `json:"sha"`
	Tree      []ghTreeEntry `json:"tree"`
	Truncated bool          `json:"truncated"`
}

type ghBlobResponse struct {
	SHA      string `json:"sha"`
	Content  string `json:"content"`
	Encoding string `json:"encoding"`
}

// ListRefs returns the repository's refs and default branch name from api.github.com.
func (c *GitHubRESTClient) ListRefs(ctx context.Context, owner, repo string) ([]GitHubRef, string, error) {
	var info ghRepoInfo
	if _, err := c.doJSON(ctx, http.MethodGet, fmt.Sprintf("/repos/%s/%s", url.PathEscape(owner), url.PathEscape(repo)), nil, &info); err != nil {
		return nil, "", err
	}
	var rawRefs []ghRefResponse
	_, err := c.doJSON(ctx, http.MethodGet, fmt.Sprintf("/repos/%s/%s/git/matching-refs/", url.PathEscape(owner), url.PathEscape(repo)), nil, &rawRefs)
	if errors.Is(err, ErrGitHubRepoEmpty) {
		return nil, info.DefaultBranch, nil
	}
	if err != nil {
		return nil, "", err
	}
	refs := make([]GitHubRef, 0, len(rawRefs))
	for _, r := range rawRefs {
		if r.Ref == "" || r.Object.SHA == "" {
			continue
		}
		refs = append(refs, GitHubRef{
			Name: plumbing.ReferenceName(r.Ref),
			Hash: plumbing.NewHash(r.Object.SHA),
		})
	}
	return refs, info.DefaultBranch, nil
}

// FetchCommitsIntoStorer fetches the requested commit tips, their trees, and missing
// blobs from api.github.com directly into storer (skipping objects already stored).
// When depth > 0, parent walks stop after depth commits along each branch.
func (c *GitHubRESTClient) FetchCommitsIntoStorer(
	ctx context.Context,
	storer storage.Storer,
	owner, repo string,
	tips []plumbing.Hash,
	depth int,
) error {
	type queueItem struct {
		hash  plumbing.Hash
		level int
	}
	seenCommits := make(map[plumbing.Hash]bool)
	seenTrees := make(map[plumbing.Hash]bool)
	seenBlobs := make(map[plumbing.Hash]bool)

	queue := make([]queueItem, 0, len(tips))
	for _, tip := range tips {
		if !tip.IsZero() && !seenCommits[tip] {
			seenCommits[tip] = true
			queue = append(queue, queueItem{hash: tip, level: 1})
		}
	}

	prefix := fmt.Sprintf("/repos/%s/%s", url.PathEscape(owner), url.PathEscape(repo))
	for len(queue) > 0 {
		item := queue[0]
		queue = queue[1:]

		if storer.HasEncodedObject(item.hash) == nil {
			continue
		}
		var commitResp ghCommitResponse
		if _, err := c.doJSON(ctx, http.MethodGet, prefix+"/git/commits/"+item.hash.String(), nil, &commitResp); err != nil {
			return err
		}
		treeHash := plumbing.NewHash(commitResp.Tree.SHA)
		if err := c.fetchTreeIntoStorer(ctx, storer, prefix, treeHash, seenTrees, seenBlobs); err != nil {
			return err
		}

		parentHashes := make([]plumbing.Hash, 0, len(commitResp.Parents))
		for _, p := range commitResp.Parents {
			ph := plumbing.NewHash(p.SHA)
			parentHashes = append(parentHashes, ph)
			if (depth <= 0 || item.level < depth) && !seenCommits[ph] {
				seenCommits[ph] = true
				queue = append(queue, queueItem{hash: ph, level: item.level + 1})
			}
		}

		commitObj := &object.Commit{
			Hash:         item.hash,
			Author:       parseGHSignature(commitResp.Author),
			Committer:    parseGHSignature(commitResp.Committer),
			Message:      commitResp.Message,
			TreeHash:     treeHash,
			ParentHashes: parentHashes,
		}
		if _, err := storeEncodedObject(storer, plumbing.CommitObject, commitObj); err != nil {
			return err
		}
	}
	return nil
}

func (c *GitHubRESTClient) fetchTreeIntoStorer(
	ctx context.Context,
	storer storage.Storer,
	repoPrefix string,
	treeHash plumbing.Hash,
	seenTrees map[plumbing.Hash]bool,
	seenBlobs map[plumbing.Hash]bool,
) error {
	if treeHash.IsZero() || seenTrees[treeHash] || storer.HasEncodedObject(treeHash) == nil {
		return nil
	}
	seenTrees[treeHash] = true

	var treeResp ghTreeResponse
	if _, err := c.doJSON(ctx, http.MethodGet, repoPrefix+"/git/trees/"+treeHash.String(), nil, &treeResp); err != nil {
		return err
	}
	entries := make([]object.TreeEntry, 0, len(treeResp.Tree))
	for _, entry := range treeResp.Tree {
		entryHash := plumbing.NewHash(entry.SHA)
		mode, err := parseGitMode(entry.Mode)
		if err != nil {
			return fmt.Errorf("invalid tree mode %q for %s: %w", entry.Mode, entry.Path, err)
		}
		entries = append(entries, object.TreeEntry{
			Name: entry.Path,
			Mode: mode,
			Hash: entryHash,
		})
		switch entry.Type {
		case "tree":
			if err := c.fetchTreeIntoStorer(ctx, storer, repoPrefix, entryHash, seenTrees, seenBlobs); err != nil {
				return err
			}
		case "blob":
			if err := c.fetchBlobIntoStorer(ctx, storer, repoPrefix, entryHash, seenBlobs); err != nil {
				return err
			}
		}
	}
	_, err := storeEncodedObject(storer, plumbing.TreeObject, &object.Tree{Entries: entries})
	return err
}

func (c *GitHubRESTClient) fetchBlobIntoStorer(
	ctx context.Context,
	storer storage.Storer,
	repoPrefix string,
	blobHash plumbing.Hash,
	seenBlobs map[plumbing.Hash]bool,
) error {
	if blobHash.IsZero() || seenBlobs[blobHash] || storer.HasEncodedObject(blobHash) == nil {
		return nil
	}
	seenBlobs[blobHash] = true

	var blobResp ghBlobResponse
	if _, err := c.doJSON(ctx, http.MethodGet, repoPrefix+"/git/blobs/"+blobHash.String(), nil, &blobResp); err != nil {
		return err
	}
	var content []byte
	switch strings.ToLower(blobResp.Encoding) {
	case "base64":
		cleaned := strings.ReplaceAll(strings.ReplaceAll(blobResp.Content, "\n", ""), "\r", "")
		decoded, err := base64.StdEncoding.DecodeString(cleaned)
		if err != nil {
			return fmt.Errorf("decode GitHub blob %s: %w", blobHash, err)
		}
		content = decoded
	case "utf-8", "":
		content = []byte(blobResp.Content)
	default:
		return fmt.Errorf("unsupported GitHub blob encoding %q", blobResp.Encoding)
	}
	obj := storer.NewEncodedObject()
	obj.SetType(plumbing.BlobObject)
	obj.SetSize(int64(len(content)))
	w, err := obj.Writer()
	if err != nil {
		return err
	}
	if _, err := w.Write(content); err != nil {
		_ = w.Close()
		return err
	}
	if err := w.Close(); err != nil {
		return err
	}
	_, err = storer.SetEncodedObject(obj)
	return err
}

// PushRef uploads commits, trees, and blobs missing from remoteHash and updates
// refName via api.github.com. Returns the remote SHA after the push and whether
// GitHub returned a different commit SHA than localHash.
func (c *GitHubRESTClient) PushRef(
	ctx context.Context,
	storer storage.Storer,
	owner, repo string,
	refName plumbing.ReferenceName,
	localHash, remoteHash plumbing.Hash,
	force bool,
) (plumbing.Hash, bool, error) {
	prefix := fmt.Sprintf("/repos/%s/%s", url.PathEscape(owner), url.PathEscape(repo))
	shortRef := strings.TrimPrefix(string(refName), "refs/")

	if localHash.IsZero() {
		_, err := c.doJSON(ctx, http.MethodDelete, prefix+"/git/refs/"+shortRef, nil, nil)
		return plumbing.ZeroHash, false, err
	}

	// Collect commits to push in parent-first (oldest-first) topological order.
	order, err := collectCommitsToPush(storer, localHash, remoteHash)
	if err != nil {
		return plumbing.ZeroHash, false, err
	}
	commitMap := make(map[plumbing.Hash]plumbing.Hash, len(order)+1)
	if !remoteHash.IsZero() {
		commitMap[remoteHash] = remoteHash
	}
	uploadedTrees := make(map[plumbing.Hash]plumbing.Hash)
	uploadedBlobs := make(map[plumbing.Hash]plumbing.Hash)

	for _, commit := range order {
		remoteTree, err := c.pushTree(ctx, storer, prefix, commit.TreeHash, uploadedTrees, uploadedBlobs)
		if err != nil {
			return plumbing.ZeroHash, false, err
		}
		parents := make([]string, 0, len(commit.ParentHashes))
		for _, ph := range commit.ParentHashes {
			if mapped, ok := commitMap[ph]; ok {
				parents = append(parents, mapped.String())
			} else {
				parents = append(parents, ph.String())
			}
		}
		reqBody := map[string]any{
			"message": commit.Message,
			"tree":    remoteTree.String(),
			"parents": parents,
			"author":  formatGHSignature(commit.Author),
			"committer": formatGHSignature(commit.Committer),
		}
		var created struct {
			SHA string `json:"sha"`
		}
		if _, err := c.doJSON(ctx, http.MethodPost, prefix+"/git/commits", reqBody, &created); err != nil {
			return plumbing.ZeroHash, false, err
		}
		commitMap[commit.Hash] = plumbing.NewHash(created.SHA)
	}

	finalHash := localHash
	if mapped, ok := commitMap[localHash]; ok && !mapped.IsZero() {
		finalHash = mapped
	}
	if remoteHash.IsZero() {
		reqBody := map[string]any{
			"ref": string(refName),
			"sha": finalHash.String(),
		}
		if _, err := c.doJSON(ctx, http.MethodPost, prefix+"/git/refs", reqBody, nil); err != nil {
			return plumbing.ZeroHash, false, err
		}
	} else {
		reqBody := map[string]any{
			"sha":   finalHash.String(),
			"force": force,
		}
		if _, err := c.doJSON(ctx, http.MethodPatch, prefix+"/git/refs/"+shortRef, reqBody, nil); err != nil {
			return plumbing.ZeroHash, false, err
		}
	}
	return finalHash, finalHash != localHash, nil
}

func (c *GitHubRESTClient) pushTree(
	ctx context.Context,
	storer storage.Storer,
	prefix string,
	treeHash plumbing.Hash,
	uploadedTrees map[plumbing.Hash]plumbing.Hash,
	uploadedBlobs map[plumbing.Hash]plumbing.Hash,
) (plumbing.Hash, error) {
	if mapped, ok := uploadedTrees[treeHash]; ok {
		return mapped, nil
	}
	tree, err := object.GetTree(storer, treeHash)
	if err != nil {
		return plumbing.ZeroHash, err
	}
	entries := make([]map[string]any, 0, len(tree.Entries))
	for _, entry := range tree.Entries {
		entryType := "blob"
		entrySHA := entry.Hash
		if entry.Mode == filemode.Dir {
			entryType = "tree"
			subHash, err := c.pushTree(ctx, storer, prefix, entry.Hash, uploadedTrees, uploadedBlobs)
			if err != nil {
				return plumbing.ZeroHash, err
			}
			entrySHA = subHash
		} else if entry.Mode == filemode.Submodule {
			entryType = "commit"
		} else {
			blobHash, err := c.pushBlob(ctx, storer, prefix, entry.Hash, uploadedBlobs)
			if err != nil {
				return plumbing.ZeroHash, err
			}
			entrySHA = blobHash
		}
		entries = append(entries, map[string]any{
			"path": entry.Name,
			"mode": fmt.Sprintf("%06o", uint32(entry.Mode)),
			"type": entryType,
			"sha":  entrySHA.String(),
		})
	}
	var created struct {
		SHA string `json:"sha"`
	}
	if _, err := c.doJSON(ctx, http.MethodPost, prefix+"/git/trees", map[string]any{"tree": entries}, &created); err != nil {
		return plumbing.ZeroHash, err
	}
	remoteHash := plumbing.NewHash(created.SHA)
	uploadedTrees[treeHash] = remoteHash
	return remoteHash, nil
}

func (c *GitHubRESTClient) pushBlob(
	ctx context.Context,
	storer storage.Storer,
	prefix string,
	blobHash plumbing.Hash,
	uploadedBlobs map[plumbing.Hash]plumbing.Hash,
) (plumbing.Hash, error) {
	if mapped, ok := uploadedBlobs[blobHash]; ok {
		return mapped, nil
	}
	blob, err := object.GetBlob(storer, blobHash)
	if err != nil {
		return plumbing.ZeroHash, err
	}
	r, err := blob.Reader()
	if err != nil {
		return plumbing.ZeroHash, err
	}
	data, err := io.ReadAll(r)
	_ = r.Close()
	if err != nil {
		return plumbing.ZeroHash, err
	}
	var created struct {
		SHA string `json:"sha"`
	}
	if _, err := c.doJSON(ctx, http.MethodPost, prefix+"/git/blobs", map[string]any{
		"content":  base64.StdEncoding.EncodeToString(data),
		"encoding": "base64",
	}, &created); err != nil {
		return plumbing.ZeroHash, err
	}
	remoteHash := plumbing.NewHash(created.SHA)
	uploadedBlobs[blobHash] = remoteHash
	return remoteHash, nil
}

func collectCommitsToPush(storer storage.Storer, tip, stop plumbing.Hash) ([]*object.Commit, error) {
	visited := make(map[plumbing.Hash]bool)
	var order []*object.Commit
	var walk func(h plumbing.Hash) error
	walk = func(h plumbing.Hash) error {
		if h.IsZero() || h == stop || visited[h] {
			return nil
		}
		visited[h] = true
		c, err := object.GetCommit(storer, h)
		if err != nil {
			return err
		}
		for _, p := range c.ParentHashes {
			if err := walk(p); err != nil {
				return err
			}
		}
		order = append(order, c)
		return nil
	}
	if err := walk(tip); err != nil {
		return nil, err
	}
	return order, nil
}

type encodableObject interface {
	Encode(plumbing.EncodedObject) error
}

func storeEncodedObject(storer storage.Storer, objType plumbing.ObjectType, obj encodableObject) (plumbing.Hash, error) {
	encoded := storer.NewEncodedObject()
	encoded.SetType(objType)
	if err := obj.Encode(encoded); err != nil {
		return plumbing.ZeroHash, err
	}
	return storer.SetEncodedObject(encoded)
}

func parseGHSignature(sig ghSignature) object.Signature {
	when, err := time.Parse(time.RFC3339, sig.Date)
	if err != nil {
		when = time.Time{}
	}
	return object.Signature{
		Name:  sig.Name,
		Email: sig.Email,
		When:  when,
	}
}

func formatGHSignature(sig object.Signature) map[string]string {
	return map[string]string{
		"name":  sig.Name,
		"email": sig.Email,
		"date":  sig.When.UTC().Format(time.RFC3339),
	}
}

func parseGitMode(raw string) (filemode.FileMode, error) {
	v, err := strconv.ParseUint(raw, 8, 32)
	if err != nil {
		return 0, err
	}
	return filemode.FileMode(v), nil
}
