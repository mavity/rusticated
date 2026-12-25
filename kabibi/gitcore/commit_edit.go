package gitcore

import (
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/object"
)

// CommitMetadataEdit describes editable metadata fields for a Git commit.
type CommitMetadataEdit struct {
	Message        string
	AuthorName     string
	AuthorEmail    string
	AuthorTime     time.Time
	CommitterName  string
	CommitterEmail string
	CommitterTime  time.Time
}

// CommitRewriteImpact summarizes what rewriting a commit's metadata affects.
type CommitRewriteImpact struct {
	IsHead            bool
	DescendantCommits int
	AffectedBranches  []string
	RemoteBranches    []string
}

func validateRefShortName(name string) error {
	name = strings.TrimSpace(name)
	if name == "" {
		return errors.New("ref name cannot be empty")
	}
	if strings.ContainsAny(name, " \t\r\n~^:?*[\\") || strings.HasPrefix(name, "/") || strings.HasSuffix(name, "/") || strings.Contains(name, "..") {
		return fmt.Errorf("invalid ref name %q", name)
	}
	return nil
}

// AddLocalBranch creates a new local branch at commitHash.
func (r *Repository) AddLocalBranch(name, commitHash string) error {
	if r == nil || r.repo == nil {
		return ErrRepositoryNotFound
	}
	name = strings.TrimSpace(name)
	if err := validateRefShortName(name); err != nil {
		return err
	}
	refName := plumbing.NewBranchReferenceName(name)
	if _, err := r.repo.Storer.Reference(refName); err == nil {
		return fmt.Errorf("branch %q already exists", name)
	}
	h := plumbing.NewHash(commitHash)
	if _, err := r.repo.CommitObject(h); err != nil {
		return fmt.Errorf("commit %q not found: %w", commitHash, err)
	}
	return r.repo.Storer.SetReference(plumbing.NewHashReference(refName, h))
}

// DeleteLocalBranch removes a local branch, refusing to delete the checked-out HEAD branch.
func (r *Repository) DeleteLocalBranch(name string) error {
	if r == nil || r.repo == nil {
		return ErrRepositoryNotFound
	}
	name = strings.TrimSpace(name)
	refName := plumbing.NewBranchReferenceName(name)
	if headRef, err := r.repo.Storer.Reference(plumbing.HEAD); err == nil && headRef != nil {
		if headRef.Type() == plumbing.SymbolicReference && headRef.Target() == refName {
			return fmt.Errorf("cannot delete currently checked-out branch %q", name)
		}
	}
	if _, err := r.repo.Storer.Reference(refName); err != nil {
		return fmt.Errorf("branch %q not found", name)
	}
	return r.repo.Storer.RemoveReference(refName)
}

// AddLightweightTag creates a lightweight tag at commitHash.
func (r *Repository) AddLightweightTag(name, commitHash string) error {
	if r == nil || r.repo == nil {
		return ErrRepositoryNotFound
	}
	name = strings.TrimSpace(name)
	if err := validateRefShortName(name); err != nil {
		return err
	}
	refName := plumbing.NewTagReferenceName(name)
	if _, err := r.repo.Storer.Reference(refName); err == nil {
		return fmt.Errorf("tag %q already exists", name)
	}
	h := plumbing.NewHash(commitHash)
	if _, err := r.repo.CommitObject(h); err != nil {
		return fmt.Errorf("commit %q not found: %w", commitHash, err)
	}
	return r.repo.Storer.SetReference(plumbing.NewHashReference(refName, h))
}

// DeleteTag removes a tag reference by short name.
func (r *Repository) DeleteTag(name string) error {
	if r == nil || r.repo == nil {
		return ErrRepositoryNotFound
	}
	name = strings.TrimSpace(name)
	refName := plumbing.NewTagReferenceName(name)
	if _, err := r.repo.Storer.Reference(refName); err != nil {
		return fmt.Errorf("tag %q not found", name)
	}
	return r.repo.Storer.RemoveReference(refName)
}

// collectDescendantsToTarget walks backwards from tipHash and returns all commits
// strictly descending from targetHash (plus whether targetHash is reachable from tipHash).
func (r *Repository) collectDescendantsToTarget(tipHash, targetHash plumbing.Hash, limit int) (map[plumbing.Hash]*object.Commit, bool) {
	if tipHash == targetHash {
		return map[plumbing.Hash]*object.Commit{}, true
	}
	// BFS backwards from tipHash, keeping parent edges.
	visited := make(map[plumbing.Hash]*object.Commit)
	queue := []plumbing.Hash{tipHash}
	found := false
	for len(queue) > 0 && len(visited) < limit {
		h := queue[0]
		queue = queue[1:]
		if _, seen := visited[h]; seen {
			continue
		}
		c, err := r.repo.CommitObject(h)
		if err != nil {
			continue
		}
		visited[h] = c
		for _, p := range c.ParentHashes {
			if p == targetHash {
				found = true
				continue
			}
			if _, seen := visited[p]; !seen {
				queue = append(queue, p)
			}
		}
	}
	if !found {
		return nil, false
	}
	// Build reverse adjacency (parent -> children) to find exact commits that reach targetHash.
	children := make(map[plumbing.Hash][]plumbing.Hash)
	for h, c := range visited {
		for _, p := range c.ParentHashes {
			children[p] = append(children[p], h)
		}
	}
	desc := make(map[plumbing.Hash]*object.Commit)
	fwd := append([]plumbing.Hash(nil), children[targetHash]...)
	for len(fwd) > 0 {
		h := fwd[0]
		fwd = fwd[1:]
		if _, seen := desc[h]; seen {
			continue
		}
		if c, ok := visited[h]; ok {
			desc[h] = c
			fwd = append(fwd, children[h]...)
		}
	}
	return desc, true
}

// InspectRewriteImpact calculates whether commitHash is HEAD, how many descendant
// commits across local branches would be rewritten, and whether remote-tracking
// branches already contain commitHash.
func (r *Repository) InspectRewriteImpact(commitHash string) (CommitRewriteImpact, error) {
	var impact CommitRewriteImpact
	if r == nil || r.repo == nil {
		return impact, ErrRepositoryNotFound
	}
	target := plumbing.NewHash(commitHash)
	if headRef, err := r.repo.Head(); err == nil && headRef != nil {
		impact.IsHead = headRef.Hash() == target
	}

	allDesc := make(map[plumbing.Hash]struct{})
	refs, err := r.repo.References()
	if err != nil {
		return impact, err
	}
	const walkLimit = 4096
	_ = refs.ForEach(func(ref *plumbing.Reference) error {
		if ref.Type() != plumbing.HashReference {
			return nil
		}
		name := ref.Name()
		switch {
		case name.IsBranch():
			desc, reachable := r.collectDescendantsToTarget(ref.Hash(), target, walkLimit)
			if reachable {
				impact.AffectedBranches = append(impact.AffectedBranches, name.Short())
				for h := range desc {
					allDesc[h] = struct{}{}
				}
			}
		case name.IsRemote():
			if _, reachable := r.collectDescendantsToTarget(ref.Hash(), target, walkLimit); reachable {
				impact.RemoteBranches = append(impact.RemoteBranches, name.Short())
			}
		}
		return nil
	})

	sort.Strings(impact.AffectedBranches)
	sort.Strings(impact.RemoteBranches)
	impact.DescendantCommits = len(allDesc)
	return impact, nil
}

func (r *Repository) storeCommit(c *object.Commit) (plumbing.Hash, error) {
	enc := r.repo.Storer.NewEncodedObject()
	if err := c.Encode(enc); err != nil {
		return plumbing.ZeroHash, err
	}
	return r.repo.Storer.SetEncodedObject(enc)
}

// UpdateCommitMetadata creates a rewritten commit with updated metadata (preserving
// its tree and parents), rewrites any descendant commits on local branches (and
// detached HEAD), and updates those refs to point to the rewritten tips.
func (r *Repository) UpdateCommitMetadata(commitHash string, edit CommitMetadataEdit) (string, error) {
	if r == nil || r.repo == nil {
		return "", ErrRepositoryNotFound
	}
	target := plumbing.NewHash(commitHash)
	orig, err := r.repo.CommitObject(target)
	if err != nil {
		return "", fmt.Errorf("commit %q not found: %w", commitHash, err)
	}

	updated := &object.Commit{
		Author: object.Signature{
			Name:  edit.AuthorName,
			Email: edit.AuthorEmail,
			When:  edit.AuthorTime,
		},
		Committer: object.Signature{
			Name:  edit.CommitterName,
			Email: edit.CommitterEmail,
			When:  edit.CommitterTime,
		},
		Message:      edit.Message,
		TreeHash:     orig.TreeHash,
		ParentHashes: append([]plumbing.Hash(nil), orig.ParentHashes...),
	}
	if updated.Author.Name == "" {
		updated.Author.Name = orig.Author.Name
	}
	if updated.Author.Email == "" {
		updated.Author.Email = orig.Author.Email
	}
	if updated.Author.When.IsZero() {
		updated.Author.When = orig.Author.When
	}
	if updated.Committer.Name == "" {
		updated.Committer.Name = orig.Committer.Name
	}
	if updated.Committer.Email == "" {
		updated.Committer.Email = orig.Committer.Email
	}
	if updated.Committer.When.IsZero() {
		updated.Committer.When = orig.Committer.When
	}

	newTarget, err := r.storeCommit(updated)
	if err != nil {
		return "", err
	}
	if newTarget == target {
		return target.String(), nil
	}

	// Collect all local branch refs (and detached HEAD) affected by rewriting target.
	affectedRefs := make([]*plumbing.Reference, 0)
	allDesc := make(map[plumbing.Hash]*object.Commit)
	const walkLimit = 8192

	if refs, err := r.repo.References(); err == nil {
		_ = refs.ForEach(func(ref *plumbing.Reference) error {
			if ref.Type() != plumbing.HashReference || !ref.Name().IsBranch() {
				return nil
			}
			desc, reachable := r.collectDescendantsToTarget(ref.Hash(), target, walkLimit)
			if reachable {
				affectedRefs = append(affectedRefs, ref)
				for h, c := range desc {
					allDesc[h] = c
				}
			}
			return nil
		})
	}

	detachedHead := false
	var headHash plumbing.Hash
	if rawHead, err := r.repo.Storer.Reference(plumbing.HEAD); err == nil && rawHead != nil && rawHead.Type() == plumbing.HashReference {
		desc, reachable := r.collectDescendantsToTarget(rawHead.Hash(), target, walkLimit)
		if reachable {
			detachedHead = true
			headHash = rawHead.Hash()
			for h, c := range desc {
				allDesc[h] = c
			}
		}
	}

	// Topologically order descendants (parents before children) and rewrite each.
	remap := map[plumbing.Hash]plumbing.Hash{target: newTarget}
	inDeg := make(map[plumbing.Hash]int, len(allDesc))
	children := make(map[plumbing.Hash][]plumbing.Hash, len(allDesc))
	for h, c := range allDesc {
		deg := 0
		for _, p := range c.ParentHashes {
			if _, inSet := allDesc[p]; inSet {
				deg++
				children[p] = append(children[p], h)
			}
		}
		inDeg[h] = deg
	}
	var order []plumbing.Hash
	var ready []plumbing.Hash
	for h, deg := range inDeg {
		if deg == 0 {
			ready = append(ready, h)
		}
	}
	for len(ready) > 0 {
		h := ready[0]
		ready = ready[1:]
		order = append(order, h)
		for _, ch := range children[h] {
			inDeg[ch]--
			if inDeg[ch] == 0 {
				ready = append(ready, ch)
			}
		}
	}

	for _, h := range order {
		c := allDesc[h]
		newParents := make([]plumbing.Hash, len(c.ParentHashes))
		for i, p := range c.ParentHashes {
			if mapped, ok := remap[p]; ok {
				newParents[i] = mapped
			} else {
				newParents[i] = p
			}
		}
		rewritten := &object.Commit{
			Author:       c.Author,
			Committer:    c.Committer,
			Message:      c.Message,
			TreeHash:     c.TreeHash,
			ParentHashes: newParents,
		}
		nh, err := r.storeCommit(rewritten)
		if err != nil {
			return "", err
		}
		remap[h] = nh
	}

	for _, ref := range affectedRefs {
		if nh, ok := remap[ref.Hash()]; ok {
			if err := r.repo.Storer.SetReference(plumbing.NewHashReference(ref.Name(), nh)); err != nil {
				return "", err
			}
		}
	}
	if detachedHead {
		if nh, ok := remap[headHash]; ok {
			if err := r.repo.Storer.SetReference(plumbing.NewHashReference(plumbing.HEAD, nh)); err != nil {
				return "", err
			}
		}
	}

	return newTarget.String(), nil
}

// LoadCommitDetail loads full commit metadata, local/remote refs pointing at
// commitHash, and changed files relative to its first parent.
func (r *Repository) LoadCommitDetail(commitHash string) (CommitDetail, error) {
	if r == nil || r.repo == nil {
		return CommitDetail{}, ErrRepositoryNotFound
	}
	h := plumbing.NewHash(commitHash)
	c, err := r.repo.CommitObject(h)
	if err != nil {
		return CommitDetail{}, err
	}
	parents := make([]string, len(c.ParentHashes))
	for i, p := range c.ParentHashes {
		parents[i] = p.String()
	}
	var branches, tags []string
	if refs, err := r.repo.References(); err == nil {
		_ = refs.ForEach(func(ref *plumbing.Reference) error {
			if ref.Type() != plumbing.HashReference {
				return nil
			}
			name := ref.Name()
			if name.IsBranch() && ref.Hash() == h {
				branches = append(branches, name.Short())
			} else if name.IsTag() {
				if ref.Hash() == h {
					tags = append(tags, name.Short())
				} else if to, err := r.repo.TagObject(ref.Hash()); err == nil && to.Target == h {
					tags = append(tags, name.Short())
				}
			}
			return nil
		})
	}
	sort.Strings(branches)
	sort.Strings(tags)

	var files []CommitFileChange
	if curTree, err := c.Tree(); err == nil {
		var parentTree *object.Tree
		if len(c.ParentHashes) > 0 {
			if pc, err := r.repo.CommitObject(c.ParentHashes[0]); err == nil {
				parentTree, _ = pc.Tree()
			}
		}
		if changes, err := object.DiffTree(parentTree, curTree); err == nil {
			for _, ch := range changes {
				switch {
				case ch.From.Name == "" && ch.To.Name != "":
					files = append(files, CommitFileChange{Path: ch.To.Name, Status: 'A'})
				case ch.From.Name != "" && ch.To.Name == "":
					files = append(files, CommitFileChange{Path: ch.From.Name, Status: 'D'})
				default:
					files = append(files, CommitFileChange{Path: ch.To.Name, Status: 'M'})
				}
			}
		}
	}

	short := c.Hash.String()
	if len(short) > 7 {
		short = short[:7]
	}
	return CommitDetail{
		Hash:           c.Hash.String(),
		ShortHash:      short,
		Parents:        parents,
		AuthorName:     c.Author.Name,
		AuthorEmail:    c.Author.Email,
		Date:           c.Author.When,
		CommitterName:  c.Committer.Name,
		CommitterEmail: c.Committer.Email,
		CommitterDate:  c.Committer.When,
		FullMessage:    c.Message,
		Branches:       branches,
		Tags:           tags,
		Files:          files,
	}, nil
}
