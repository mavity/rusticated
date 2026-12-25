package filemanager

import (
	"fmt"
	"strings"
	"time"
	"unicode"

	"github.com/charmbracelet/x/input"
	"github.com/mattn/go-runewidth"
	"github.com/mavity/rusticated/kabibi/gitcore"
	"github.com/mavity/rusticated/kabibi/ui"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

type commitEditField int

const (
	fieldMessage commitEditField = iota
	fieldRefs
	fieldAuthorName
	fieldAuthorEmail
	fieldAuthorTime
	fieldSyncCommitter
	fieldCommitterName
	fieldCommitterEmail
	fieldCommitterTime
	fieldFiles
	fieldCount
)

type commitRefChip struct {
	isTag bool
	name  string
	added bool // staged addition
}

type commitEditorPrompt uint8

const (
	promptNone commitEditorPrompt = iota
	promptAddBranch
	promptAddTag
	promptConfirmRewrite
	promptConfirmClose
)

// GitCommitEditorWidget is a full-screen structured Git commit metadata editor.
type GitCommitEditorWidget struct {
	repo       *gitcore.Repository
	repoRoot   string
	commitHash string
	detail     gitcore.CommitDetail
	impact     gitcore.CommitRewriteImpact

	// Editable fields
	msgLines       []string
	msgRow, msgCol int
	authorName     string
	authorEmail    string
	authorTime     string
	syncCommitter  bool
	committerName  string
	committerEmail string
	committerTime  string

	// Refs state (staged until F2/Ctrl+S)
	origBranches map[string]bool
	origTags     map[string]bool
	chips        []commitRefChip
	refSel       int // 0..len(chips)-1 = chips, len(chips) = [+ branch], len(chips)+1 = [+ tag]

	// Read-only changed files selection
	files   []gitcore.CommitFileChange
	fileSel int

	focus      commitEditField
	dirty      bool
	status     string
	statusErr  bool
	prompt     commitEditorPrompt
	promptText string

	OnSaved    func(newHash string)
	OnClose    func()
	OnOpenFile func(repoRoot, commitHash, relPath string, status byte)
}

// NewGitCommitEditor opens a full-screen Git Metadata Editor for commitHash in repoRoot.
func NewGitCommitEditor(repo *gitcore.Repository, repoRoot, commitHash string) (*GitCommitEditorWidget, error) {
	if repo == nil {
		var err error
		repo, err = gitcore.Open(repoRoot)
		if err != nil {
			return nil, err
		}
	}
	detail, err := repo.LoadCommitDetail(commitHash)
	if err != nil {
		return nil, err
	}
	impact, _ := repo.InspectRewriteImpact(commitHash)

	msg := strings.TrimRight(detail.FullMessage, "\r\n")
	msg = strings.ReplaceAll(msg, "\r\n", "\n")
	msgLines := strings.Split(msg, "\n")
	if len(msgLines) == 0 {
		msgLines = []string{""}
	}

	aTime := formatCommitTimestamp(detail.Date)
	cTime := formatCommitTimestamp(detail.CommitterDate)
	if cTime == "" {
		cTime = aTime
	}
	cName := detail.CommitterName
	if cName == "" {
		cName = detail.AuthorName
	}
	cEmail := detail.CommitterEmail
	if cEmail == "" {
		cEmail = detail.AuthorEmail
	}
	syncC := cName == detail.AuthorName && cEmail == detail.AuthorEmail && cTime == aTime

	origBranches := make(map[string]bool, len(detail.Branches))
	origTags := make(map[string]bool, len(detail.Tags))
	var chips []commitRefChip
	for _, b := range detail.Branches {
		if strings.Contains(b, "/") && !localBranchExists(repo, b) {
			continue // skip remote-tracking refs from editable chip list
		}
		origBranches[b] = true
		chips = append(chips, commitRefChip{isTag: false, name: b})
	}
	for _, tg := range detail.Tags {
		origTags[tg] = true
		chips = append(chips, commitRefChip{isTag: true, name: tg})
	}

	return &GitCommitEditorWidget{
		repo:           repo,
		repoRoot:       repoRoot,
		commitHash:     detail.Hash,
		detail:         detail,
		impact:         impact,
		msgLines:       msgLines,
		authorName:     detail.AuthorName,
		authorEmail:    detail.AuthorEmail,
		authorTime:     aTime,
		syncCommitter:  syncC,
		committerName:  cName,
		committerEmail: cEmail,
		committerTime:  cTime,
		origBranches:   origBranches,
		origTags:       origTags,
		chips:          chips,
		files:          append([]gitcore.CommitFileChange(nil), detail.Files...),
		focus:          fieldMessage,
	}, nil
}

func localBranchExists(repo *gitcore.Repository, name string) bool {
	if repo == nil {
		return false
	}
	branches, err := repo.Branches()
	if err != nil {
		return false
	}
	for _, b := range branches {
		if b.Name == name {
			return true
		}
	}
	return false
}

func (e *GitCommitEditorWidget) Measure(c ui.Constraints) ui.Size {
	w, h := c.MaxW, c.MaxH
	if w <= 0 {
		w = 80
	}
	if h <= 0 {
		h = 24
	}
	return ui.Size{W: w, H: h}
}

func (e *GitCommitEditorWidget) metadataChanged() bool {
	origMsg := strings.ReplaceAll(strings.TrimRight(e.detail.FullMessage, "\r\n"), "\r\n", "\n")
	curMsg := strings.Join(e.msgLines, "\n")
	if curMsg != origMsg {
		return true
	}
	if e.authorName != e.detail.AuthorName || e.authorEmail != e.detail.AuthorEmail || e.authorTime != formatCommitTimestamp(e.detail.Date) {
		return true
	}
	cName, cEmail, cTime := e.effectiveCommitter()
	origCTime := formatCommitTimestamp(e.detail.CommitterDate)
	if origCTime == "" {
		origCTime = formatCommitTimestamp(e.detail.Date)
	}
	if cName != e.detail.CommitterName || cEmail != e.detail.CommitterEmail || cTime != origCTime {
		return true
	}
	return false
}

func (e *GitCommitEditorWidget) effectiveCommitter() (name, email, ts string) {
	if e.syncCommitter {
		return e.authorName, e.authorEmail, e.authorTime
	}
	return e.committerName, e.committerEmail, e.committerTime
}

func (e *GitCommitEditorWidget) refDiffs() (addBranches, delBranches, addTags, delTags []string) {
	curB := make(map[string]bool)
	curT := make(map[string]bool)
	for _, c := range e.chips {
		if c.isTag {
			curT[c.name] = true
			if !e.origTags[c.name] {
				addTags = append(addTags, c.name)
			}
		} else {
			curB[c.name] = true
			if !e.origBranches[c.name] {
				addBranches = append(addBranches, c.name)
			}
		}
	}
	for b := range e.origBranches {
		if !curB[b] {
			delBranches = append(delBranches, b)
		}
	}
	for t := range e.origTags {
		if !curT[t] {
			delTags = append(delTags, t)
		}
	}
	return
}

func parseCommitTimestamp(raw string) (time.Time, error) {
	s := strings.TrimSpace(raw)
	for _, layout := range []string{
		"2006-01-02 15:04:05 -0700",
		time.RFC3339,
		"2006-01-02 15:04:05",
		"2006-01-02 15:04",
	} {
		if t, err := time.Parse(layout, s); err == nil {
			return t, nil
		}
	}
	return time.Time{}, fmt.Errorf("invalid timestamp %q (use YYYY-MM-DD HH:MM:SS -0700)", raw)
}

func (e *GitCommitEditorWidget) requestSave() {
	metaChanged := e.metadataChanged()
	addB, delB, addT, delT := e.refDiffs()
	if !metaChanged && len(addB) == 0 && len(delB) == 0 && len(addT) == 0 && len(delT) == 0 {
		e.status = "No changes to save"
		e.statusErr = false
		return
	}
	if metaChanged && (e.impact.DescendantCommits > 0 || len(e.impact.RemoteBranches) > 0) {
		e.prompt = promptConfirmRewrite
		return
	}
	e.applySave()
}

func (e *GitCommitEditorWidget) applySave() {
	metaChanged := e.metadataChanged()
	addB, delB, addT, delT := e.refDiffs()

	targetHash := e.commitHash
	if metaChanged {
		aTime, err := parseCommitTimestamp(e.authorTime)
		if err != nil {
			e.status = err.Error()
			e.statusErr = true
			return
		}
		cName, cEmail, cTimeRaw := e.effectiveCommitter()
		cTime, err := parseCommitTimestamp(cTimeRaw)
		if err != nil {
			e.status = "committer " + err.Error()
			e.statusErr = true
			return
		}
		msg := strings.Join(e.msgLines, "\n")
		if !strings.HasSuffix(msg, "\n") {
			msg += "\n"
		}
		newHash, err := e.repo.UpdateCommitMetadata(e.commitHash, gitcore.CommitMetadataEdit{
			Message:        msg,
			AuthorName:     strings.TrimSpace(e.authorName),
			AuthorEmail:    strings.TrimSpace(e.authorEmail),
			AuthorTime:     aTime,
			CommitterName:  strings.TrimSpace(cName),
			CommitterEmail: strings.TrimSpace(cEmail),
			CommitterTime:  cTime,
		})
		if err != nil {
			e.status = "Save failed: " + err.Error()
			e.statusErr = true
			return
		}
		targetHash = newHash
	}

	for _, b := range addB {
		if err := e.repo.AddLocalBranch(b, targetHash); err != nil {
			e.status = err.Error()
			e.statusErr = true
			return
		}
	}
	for _, b := range delB {
		if err := e.repo.DeleteLocalBranch(b); err != nil {
			e.status = err.Error()
			e.statusErr = true
			return
		}
	}
	for _, t := range addT {
		if err := e.repo.AddLightweightTag(t, targetHash); err != nil {
			e.status = err.Error()
			e.statusErr = true
			return
		}
	}
	for _, t := range delT {
		if err := e.repo.DeleteTag(t); err != nil {
			e.status = err.Error()
			e.statusErr = true
			return
		}
	}

	e.commitHash = targetHash
	e.dirty = false
	e.status = "Saved commit metadata"
	e.statusErr = false
	if e.OnSaved != nil {
		e.OnSaved(targetHash)
	}
	if e.OnClose != nil {
		e.OnClose()
	}
}

func (e *GitCommitEditorWidget) nextField(step int) {
	f := int(e.focus)
	for range fieldCount {
		f = (f + step + int(fieldCount)) % int(fieldCount)
		cf := commitEditField(f)
		if e.syncCommitter && (cf == fieldCommitterName || cf == fieldCommitterEmail || cf == fieldCommitterTime) {
			continue
		}
		if cf == fieldFiles && len(e.files) == 0 {
			continue
		}
		e.focus = cf
		return
	}
}

func (e *GitCommitEditorWidget) activeSingleLineField() *string {
	switch e.focus {
	case fieldAuthorName:
		return &e.authorName
	case fieldAuthorEmail:
		return &e.authorEmail
	case fieldAuthorTime:
		return &e.authorTime
	case fieldCommitterName:
		return &e.committerName
	case fieldCommitterEmail:
		return &e.committerEmail
	case fieldCommitterTime:
		return &e.committerTime
	default:
		return nil
	}
}

func (e *GitCommitEditorWidget) HandleEvent(ev input.Event) bool {
	if e == nil {
		return false
	}
	var key input.KeyPressEvent
	switch k := ev.(type) {
	case input.KeyPressEvent:
		key = k
	case *input.KeyPressEvent:
		if k == nil {
			return false
		}
		key = *k
	default:
		return false
	}

	hasCtrl := key.Mod.Contains(input.ModCtrl)
	hasAlt := key.Mod.Contains(input.ModAlt)
	hasShift := key.Mod.Contains(input.ModShift)
	isCmd := key.Mod.Contains(input.ModSuper) || key.Mod.Contains(input.ModMeta)
	ch := unicode.ToLower(key.Code)

	// Handle active bottom-bar prompts first.
	if e.prompt != promptNone {
		switch e.prompt {
		case promptConfirmRewrite:
			if key.Code == input.KeyEscape || ch == 'n' {
				e.prompt = promptNone
				return true
			}
			if ch == 'y' || key.Code == input.KeyEnter {
				e.prompt = promptNone
				e.applySave()
				return true
			}
			return true
		case promptConfirmClose:
			if key.Code == input.KeyEscape || ch == 'c' {
				e.prompt = promptNone
				return true
			}
			if ch == 'y' || key.Code == input.KeyF2 {
				e.prompt = promptNone
				e.requestSave()
				return true
			}
			if ch == 'n' {
				e.prompt = promptNone
				if e.OnClose != nil {
					e.OnClose()
				}
				return true
			}
			return true
		case promptAddBranch, promptAddTag:
			switch key.Code {
			case input.KeyEscape:
				e.prompt = promptNone
				e.promptText = ""
				return true
			case input.KeyEnter:
				name := strings.TrimSpace(e.promptText)
				if name != "" {
					e.chips = append(e.chips, commitRefChip{
						isTag: e.prompt == promptAddTag,
						name:  name,
						added: true,
					})
					e.refSel = len(e.chips) - 1
					e.dirty = true
				}
				e.prompt = promptNone
				e.promptText = ""
				return true
			case input.KeyBackspace:
				runes := []rune(e.promptText)
				if len(runes) > 0 {
					e.promptText = string(runes[:len(runes)-1])
				}
				return true
			}
			if !hasCtrl && !hasAlt && !isCmd {
				txt := key.Text
				if txt == "" && key.Code >= 32 && key.Code < 127 {
					txt = string(key.Code)
				}
				if txt != "" {
					e.promptText += txt
				}
			}
			return true
		}
	}

	// Global save / close / tab shortcuts.
	switch {
	case (key.Code == input.KeyF2 && !hasCtrl && !hasAlt && !isCmd) || ((hasCtrl || isCmd) && !hasAlt && !hasShift && ch == 's'):
		e.requestSave()
		return true
	case key.Code == input.KeyEscape || key.Code == input.KeyF10 || ((hasCtrl || isCmd) && !hasAlt && !hasShift && (ch == 'w' || ch == 'q')):
		if e.dirty {
			e.prompt = promptConfirmClose
			return true
		}
		if e.OnClose != nil {
			e.OnClose()
		}
		return true
	case key.Code == input.KeyTab:
		if hasShift {
			e.nextField(-1)
		} else {
			e.nextField(1)
		}
		return true
	}

	// Per-field input handling.
	switch e.focus {
	case fieldMessage:
		return e.handleMessageKey(key, hasCtrl, hasAlt, isCmd)
	case fieldRefs:
		maxSel := len(e.chips) + 1 // +0=[+ branch], +1=[+ tag]
		switch key.Code {
		case input.KeyLeft:
			if e.refSel > 0 {
				e.refSel--
			}
		case input.KeyRight:
			if e.refSel < maxSel {
				e.refSel++
			}
		case input.KeyDown:
			e.nextField(1)
		case input.KeyUp:
			e.nextField(-1)
		case input.KeyDelete, input.KeyBackspace:
			if e.refSel >= 0 && e.refSel < len(e.chips) {
				e.chips = append(e.chips[:e.refSel], e.chips[e.refSel+1:]...)
				if e.refSel > len(e.chips)+1 {
					e.refSel = len(e.chips)
				}
				e.dirty = true
			}
		case input.KeyEnter:
			if e.refSel == len(e.chips) {
				e.prompt = promptAddBranch
				e.promptText = ""
			} else if e.refSel == len(e.chips)+1 {
				e.prompt = promptAddTag
				e.promptText = ""
			}
		}
		return true
	case fieldSyncCommitter:
		switch key.Code {
		case input.KeySpace, input.KeyEnter:
			e.syncCommitter = !e.syncCommitter
			e.dirty = true
		case input.KeyDown:
			e.nextField(1)
		case input.KeyUp:
			e.nextField(-1)
		}
		return true
	case fieldFiles:
		switch key.Code {
		case input.KeyUp:
			if e.fileSel > 0 {
				e.fileSel--
			} else {
				e.nextField(-1)
			}
		case input.KeyDown:
			if e.fileSel+1 < len(e.files) {
				e.fileSel++
			}
		case input.KeyEnter:
			if e.fileSel >= 0 && e.fileSel < len(e.files) && e.OnOpenFile != nil {
				f := e.files[e.fileSel]
				e.OnOpenFile(e.repoRoot, e.commitHash, f.Path, f.Status)
			}
		}
		return true
	default:
		if ptr := e.activeSingleLineField(); ptr != nil {
			switch key.Code {
			case input.KeyDown, input.KeyEnter:
				e.nextField(1)
				return true
			case input.KeyUp:
				e.nextField(-1)
				return true
			case input.KeyBackspace:
				runes := []rune(*ptr)
				if len(runes) > 0 {
					*ptr = string(runes[:len(runes)-1])
					e.dirty = true
				}
				return true
			}
			if !hasCtrl && !hasAlt && !isCmd {
				txt := key.Text
				if txt == "" && key.Code >= 32 && key.Code < 127 {
					txt = string(key.Code)
				}
				if txt != "" {
					*ptr += txt
					e.dirty = true
				}
			}
			return true
		}
	}
	return true
}

func (e *GitCommitEditorWidget) handleMessageKey(key input.KeyPressEvent, hasCtrl, hasAlt, isCmd bool) bool {
	if len(e.msgLines) == 0 {
		e.msgLines = []string{""}
	}
	if e.msgRow < 0 {
		e.msgRow = 0
	}
	if e.msgRow >= len(e.msgLines) {
		e.msgRow = len(e.msgLines) - 1
	}
	curRunes := []rune(e.msgLines[e.msgRow])
	if e.msgCol > len(curRunes) {
		e.msgCol = len(curRunes)
	}

	switch key.Code {
	case input.KeyUp:
		if e.msgRow > 0 {
			e.msgRow--
			e.msgCol = min(e.msgCol, len([]rune(e.msgLines[e.msgRow])))
		}
		return true
	case input.KeyDown:
		if e.msgRow+1 < len(e.msgLines) {
			e.msgRow++
			e.msgCol = min(e.msgCol, len([]rune(e.msgLines[e.msgRow])))
		} else {
			e.nextField(1)
		}
		return true
	case input.KeyLeft:
		if e.msgCol > 0 {
			e.msgCol--
		} else if e.msgRow > 0 {
			e.msgRow--
			e.msgCol = len([]rune(e.msgLines[e.msgRow]))
		}
		return true
	case input.KeyRight:
		if e.msgCol < len(curRunes) {
			e.msgCol++
		} else if e.msgRow+1 < len(e.msgLines) {
			e.msgRow++
			e.msgCol = 0
		}
		return true
	case input.KeyHome:
		e.msgCol = 0
		return true
	case input.KeyEnd:
		e.msgCol = len(curRunes)
		return true
	case input.KeyEnter:
		before := string(curRunes[:e.msgCol])
		after := string(curRunes[e.msgCol:])
		e.msgLines[e.msgRow] = before
		rest := append([]string{after}, e.msgLines[e.msgRow+1:]...)
		e.msgLines = append(e.msgLines[:e.msgRow+1], rest...)
		e.msgRow++
		e.msgCol = 0
		e.dirty = true
		return true
	case input.KeyBackspace:
		if e.msgCol > 0 {
			e.msgLines[e.msgRow] = string(curRunes[:e.msgCol-1]) + string(curRunes[e.msgCol:])
			e.msgCol--
			e.dirty = true
		} else if e.msgRow > 0 {
			prev := []rune(e.msgLines[e.msgRow-1])
			e.msgCol = len(prev)
			e.msgLines[e.msgRow-1] = string(prev) + string(curRunes)
			e.msgLines = append(e.msgLines[:e.msgRow], e.msgLines[e.msgRow+1:]...)
			e.msgRow--
			e.dirty = true
		}
		return true
	}

	if !hasCtrl && !hasAlt && !isCmd {
		txt := key.Text
		if txt == "" && key.Code >= 32 && key.Code < 127 {
			txt = string(key.Code)
		}
		if txt != "" {
			ins := []rune(txt)
			updated := make([]rune, 0, len(curRunes)+len(ins))
			updated = append(updated, curRunes[:e.msgCol]...)
			updated = append(updated, ins...)
			updated = append(updated, curRunes[e.msgCol:]...)
			e.msgLines[e.msgRow] = string(updated)
			e.msgCol += len(ins)
			e.dirty = true
		}
	}
	return true
}

func (e *GitCommitEditorWidget) Render(r ui.Rect, ctx ui.RenderContext) string {
	w, h := r.W, r.H
	if w <= 0 || h <= 0 {
		return ""
	}
	buf := NewCellBuf(w, h)
	const (
		bgCanvas  terminal.Color = 0x000078
		bgField   terminal.Color = 0x000050
		bgFocus   terminal.Color = 0x1E3A5F
		bgTitle   terminal.Color = 0xFFD700
		fgTitle   terminal.Color = 0x000080
		bgStatus  terminal.Color = 0x3A3A3A
		bgWarn    terminal.Color = 0x8B1A1A
		bgSafe    terminal.Color = 0x1B4332
		bgCaution terminal.Color = 0xB45309
	)

	buf.Fill(Rect{X: 0, Y: 0, W: w, H: h}, makeCell(' ', colorWhite, bgCanvas, false))

	// Row 0: Title bar with safety badge.
	buf.Fill(Rect{X: 0, Y: 0, W: w, H: 1}, makeCell(' ', fgTitle, bgTitle, true))
	shortHash := e.commitHash
	if len(shortHash) > 7 {
		shortHash = shortHash[:7]
	}
	title := " Git Commit Metadata: " + shortHash
	if e.dirty {
		title += " *"
	}
	badgeText := " HEAD "
	badgeBG := bgSafe
	if len(e.impact.RemoteBranches) > 0 {
		badgeText = " on " + e.impact.RemoteBranches[0] + " "
		badgeBG = bgWarn
	} else if e.impact.DescendantCommits > 0 {
		badgeText = fmt.Sprintf(" rewrites %d commits ", e.impact.DescendantCommits)
		badgeBG = bgCaution
	}
	badgeW := runewidth.StringWidth(badgeText)
	drawClippedText(&buf, 0, 0, max(1, w-badgeW-1), title, fgTitle, bgTitle, true)
	if badgeW < w-4 {
		bx := w - badgeW
		buf.Fill(Rect{X: bx, Y: 0, W: badgeW, H: 1}, makeCell(' ', colorWhite, badgeBG, true))
		drawClippedText(&buf, bx, 0, badgeW, badgeText, colorWhite, badgeBG, true)
	}

	rowY := 1
	endY := h - 1
	var cursor ui.CursorPos

	// Hash & Parents summary line.
	if rowY < endY {
		meta := "Hash: " + e.commitHash
		if len(e.detail.Parents) > 0 {
			ps := make([]string, len(e.detail.Parents))
			for i, p := range e.detail.Parents {
				if len(p) > 7 {
					p = p[:7]
				}
				ps[i] = p
			}
			meta += "   Parents: " + strings.Join(ps, " ")
		}
		drawClippedText(&buf, 2, rowY, w-4, meta, colorCyan, bgCanvas, false)
		rowY += 2
	}

	// Message section.
	if rowY < endY {
		lblFG := colorYellow
		if e.focus == fieldMessage {
			lblFG = colorBrightCyan
		}
		drawClippedText(&buf, 2, rowY, w-4, "Message:", lblFG, bgCanvas, true)
		rowY++
		msgBoxH := min(max(3, len(e.msgLines)), max(3, (endY-rowY)/3))
		boxBG := bgField
		if e.focus == fieldMessage {
			boxBG = bgFocus
		}
		for i := 0; i < msgBoxH && rowY < endY; i++ {
			buf.Fill(Rect{X: 2, Y: rowY, W: max(1, w-4), H: 1}, makeCell(' ', colorWhite, boxBG, false))
			if i < len(e.msgLines) {
				drawClippedText(&buf, 3, rowY, max(1, w-6), e.msgLines[i], colorWhite, boxBG, i == 0)
				if e.focus == fieldMessage && i == e.msgRow && ctx.Focused && e.prompt == promptNone {
					cx := 3 + runewidth.StringWidth(string([]rune(e.msgLines[i])[:min(e.msgCol, len([]rune(e.msgLines[i])))]))
					cursor = ui.CursorPos{X: min(cx, w-3), Y: rowY, Visible: true}
				}
			}
			rowY++
		}
		rowY++
	}

	// Branches & Tags chips section.
	if rowY < endY {
		lblFG := colorYellow
		if e.focus == fieldRefs {
			lblFG = colorBrightCyan
		}
		drawClippedText(&buf, 2, rowY, w-4, "Branches & Tags (Left/Right select, Del remove, Enter add):", lblFG, bgCanvas, true)
		rowY++
		if rowY < endY {
			x := 2
			for i, ch := range e.chips {
				label := " " + ch.name + " "
				if ch.isTag {
					label = " tag:" + ch.name + " "
				}
				lw := runewidth.StringWidth(label)
				if x+lw >= w-2 {
					break
				}
				fg, bg := terminal.Color(0x000000), colorGreen
				if ch.isTag {
					bg = colorCyan
				}
				if e.focus == fieldRefs && e.refSel == i {
					fg, bg = colorNavy, colorYellow
				}
				buf.Fill(Rect{X: x, Y: rowY, W: lw, H: 1}, makeCell(' ', fg, bg, false))
				drawClippedText(&buf, x, rowY, lw, label, fg, bg, false)
				x += lw + 1
			}
			for btnIdx, btnLabel := range []string{" [+ branch] ", " [+ tag] "} {
				lw := runewidth.StringWidth(btnLabel)
				if x+lw >= w-2 {
					break
				}
				fg, bg := colorGray, bgField
				if e.focus == fieldRefs && e.refSel == len(e.chips)+btnIdx {
					fg, bg = colorNavy, colorYellow
				}
				buf.Fill(Rect{X: x, Y: rowY, W: lw, H: 1}, makeCell(' ', fg, bg, false))
				drawClippedText(&buf, x, rowY, lw, btnLabel, fg, bg, false)
				x += lw + 1
			}
			rowY += 2
		}
	}

	// Single-line field helper.
	drawInputRow := func(label, val string, field commitEditField) {
		if rowY >= endY {
			return
		}
		const lblW = 18
		focused := e.focus == field
		lblFG := colorGray
		fBG := bgField
		if focused {
			lblFG = colorBrightCyan
			fBG = bgFocus
		}
		drawClippedText(&buf, 2, rowY, lblW, label, lblFG, bgCanvas, focused)
		fx := 2 + lblW
		fw := max(4, w-fx-2)
		buf.Fill(Rect{X: fx, Y: rowY, W: fw, H: 1}, makeCell(' ', colorWhite, fBG, false))
		drawClippedText(&buf, fx+1, rowY, fw-2, val, colorWhite, fBG, false)
		if focused && ctx.Focused && e.prompt == promptNone {
			cx := fx + 1 + runewidth.StringWidth(val)
			cursor = ui.CursorPos{X: min(cx, fx+fw-1), Y: rowY, Visible: true}
		}
		rowY++
	}

	drawInputRow("Author Name:", e.authorName, fieldAuthorName)
	drawInputRow("Author Email:", e.authorEmail, fieldAuthorEmail)
	drawInputRow("Author Time:", e.authorTime, fieldAuthorTime)

	// Sync committer checkbox.
	if rowY < endY {
		mark := "[ ]"
		if e.syncCommitter {
			mark = "[x]"
		}
		fg, bg := colorGray, bgCanvas
		if e.focus == fieldSyncCommitter {
			fg, bg = colorNavy, colorYellow
		}
		line := mark + " Keep Committer synced with Author"
		buf.Fill(Rect{X: 2, Y: rowY, W: min(w-4, runewidth.StringWidth(line)+2), H: 1}, makeCell(' ', fg, bg, false))
		drawClippedText(&buf, 3, rowY, w-5, line, fg, bg, e.focus == fieldSyncCommitter)
		rowY++
	}

	if !e.syncCommitter {
		drawInputRow("Committer Name:", e.committerName, fieldCommitterName)
		drawInputRow("Committer Email:", e.committerEmail, fieldCommitterEmail)
		drawInputRow("Committer Time:", e.committerTime, fieldCommitterTime)
	}

	// Changed files (read-only list; Enter opens diff in editor).
	rowY++
	if rowY < endY {
		lblFG := colorYellow
		if e.focus == fieldFiles {
			lblFG = colorBrightCyan
		}
		drawClippedText(&buf, 2, rowY, w-4, fmt.Sprintf("Changed Files (%d, read-only — Enter opens diff):", len(e.files)), lblFG, bgCanvas, true)
		rowY++
		for i, f := range e.files {
			if rowY >= endY {
				break
			}
			glyph := glyphModified
			fg := colorYellow
			switch f.Status {
			case 'A':
				glyph, fg = glyphAdded, colorGreen
			case 'D':
				glyph, fg = glyphDeleted, colorRed
			}
			bg := bgCanvas
			if e.focus == fieldFiles && e.fileSel == i {
				fg, bg = colorNavy, colorYellow
				buf.Fill(Rect{X: 2, Y: rowY, W: max(1, w-4), H: 1}, makeCell(' ', fg, bg, false))
			}
			drawClippedText(&buf, 3, rowY, max(1, w-6), fmt.Sprintf("%c %s", glyph, f.Path), fg, bg, e.focus == fieldFiles && e.fileSel == i)
			rowY++
		}
	}

	// Bottom status / prompt bar.
	sbY := h - 1
	sbBG := bgStatus
	sbText := " F2/Ctrl+S:Save  Tab:Next field  Esc:Close "
	switch e.prompt {
	case promptAddBranch:
		sbBG = bgFocus
		sbText = " New branch name: " + e.promptText
		cursor = ui.CursorPos{X: min(w-1, runewidth.StringWidth(sbText)), Y: sbY, Visible: true}
	case promptAddTag:
		sbBG = bgFocus
		sbText = " New tag name: " + e.promptText
		cursor = ui.CursorPos{X: min(w-1, runewidth.StringWidth(sbText)), Y: sbY, Visible: true}
	case promptConfirmRewrite:
		sbBG = bgWarn
		sbText = fmt.Sprintf(" Rewrite %d descendant commit(s)? [y] Confirm  [n/Esc] Cancel ", e.impact.DescendantCommits)
	case promptConfirmClose:
		sbBG = bgWarn
		sbText = " Unsaved changes — [y] Save  [n] Discard  [Esc] Cancel "
	default:
		if e.status != "" {
			if e.statusErr {
				sbBG = bgWarn
			}
			sbText = " " + e.status + "  | " + sbText
		}
	}
	buf.Fill(Rect{X: 0, Y: sbY, W: w, H: 1}, makeCell(' ', colorWhite, sbBG, e.prompt != promptNone || e.statusErr))
	drawClippedText(&buf, 0, sbY, w, sbText, colorWhite, sbBG, e.prompt != promptNone || e.statusErr)

	return ui.ANSIFrame(buf, cursor)
}
