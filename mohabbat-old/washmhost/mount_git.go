package main

import (
	"bytes"
	"compress/zlib"
	"crypto/sha1"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
)

type gitHeadRef struct {
	oidHex string
	oid    [20]byte
}

func parseGitAdvertisement(body []byte) (gitHeadRef, bool) {
	var headRef, firstBranch gitHeadRef
	var hasHead, hasBranch bool

	pos := 0
	for pos+4 <= len(body) {
		pktLen, err := strconv.ParseInt(string(body[pos:pos+4]), 16, 64)
		if err != nil {
			return gitHeadRef{}, false
		}
		pos += 4
		if pktLen == 0 {
			continue
		}
		if pktLen < 4 || pos+int(pktLen-4) > len(body) {
			return gitHeadRef{}, false
		}
		payload := body[pos : pos+int(pktLen-4)]
		pos += int(pktLen - 4)

		line := strings.TrimRight(string(payload), "\r\n")
		if line == "" || line[0] == '#' {
			continue
		}
		if nul := strings.IndexByte(line, 0); nul >= 0 {
			line = line[:nul]
		}
		oidStr, refName, ok := strings.Cut(line, " ")
		if !ok || len(oidStr) != 40 {
			continue
		}
		rawOID, err := hex.DecodeString(oidStr)
		if err != nil || len(rawOID) != 20 {
			continue
		}
		var oid [20]byte
		copy(oid[:], rawOID)
		if refName == "HEAD" {
			headRef = gitHeadRef{oidHex: oidStr, oid: oid}
			hasHead = true
		} else if !hasBranch && strings.HasPrefix(refName, "refs/heads/") {
			firstBranch = gitHeadRef{oidHex: oidStr, oid: oid}
			hasBranch = true
		}
	}
	if hasHead {
		return headRef, true
	}
	if hasBranch {
		return firstBranch, true
	}
	return gitHeadRef{}, false
}

func appendGitPktLine(buf *bytes.Buffer, payload string) {
	fmt.Fprintf(buf, "%04x%s", len(payload)+4, payload)
}

func buildGitUploadPackRequest(oidHex string) []byte {
	var buf bytes.Buffer
	appendGitPktLine(&buf, fmt.Sprintf("want %s side-band-64k ofs-delta shallow no-progress\n", oidHex))
	appendGitPktLine(&buf, "deepen 1\n")
	buf.WriteString("0000")
	appendGitPktLine(&buf, "done\n")
	return buf.Bytes()
}

func demuxGitSideband(body []byte) ([]byte, error) {
	if len(body) >= 4 && string(body[:4]) == "PACK" {
		return body, nil
	}
	var pack bytes.Buffer
	pos := 0
	for pos+4 <= len(body) {
		pktLen, err := strconv.ParseInt(string(body[pos:pos+4]), 16, 64)
		if err != nil {
			return nil, fmt.Errorf("invalid git pkt-line length")
		}
		pos += 4
		if pktLen == 0 {
			continue
		}
		if pktLen < 4 || pos+int(pktLen-4) > len(body) {
			return nil, fmt.Errorf("truncated git pkt-line")
		}
		payload := body[pos : pos+int(pktLen-4)]
		pos += int(pktLen - 4)
		if len(payload) == 0 {
			continue
		}
		if pack.Len() == 0 && (bytes.HasPrefix(payload, []byte("NAK")) ||
			bytes.HasPrefix(payload, []byte("shallow ")) ||
			bytes.HasPrefix(payload, []byte("unshallow "))) {
			continue
		}
		switch payload[0] {
		case 1:
			pack.Write(payload[1:])
		case 2:
			continue
		case 3:
			return nil, fmt.Errorf("git remote error: %s", strings.TrimSpace(string(payload[1:])))
		}
	}
	return pack.Bytes(), nil
}

type gitResolvedObj struct {
	kind uint8
	data []byte
}

func computeGitOID(kind uint8, data []byte) [20]byte {
	typeName := "blob"
	switch kind {
	case 1:
		typeName = "commit"
	case 2:
		typeName = "tree"
	case 3:
		typeName = "blob"
	case 4:
		typeName = "tag"
	}
	h := sha1.New()
	fmt.Fprintf(h, "%s %d\x00", typeName, len(data))
	h.Write(data)
	var out [20]byte
	h.Sum(out[:0])
	return out
}

func readGitVarintLE(buf []byte, pos *int) (int, error) {
	val := 0
	shift := uint(0)
	for *pos < len(buf) {
		b := buf[*pos]
		*pos++
		val |= int(b&0x7f) << shift
		if b&0x80 == 0 {
			return val, nil
		}
		shift += 7
	}
	return 0, fmt.Errorf("truncated git delta varint")
}

func applyGitDelta(base, delta []byte) ([]byte, error) {
	pos := 0
	baseLen, err := readGitVarintLE(delta, &pos)
	if err != nil {
		return nil, err
	}
	if baseLen != len(base) {
		return nil, fmt.Errorf("git delta base length mismatch: got %d want %d", baseLen, len(base))
	}
	outLen, err := readGitVarintLE(delta, &pos)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 0, outLen)
	for pos < len(delta) {
		cmd := delta[pos]
		pos++
		if cmd&0x80 != 0 {
			var copyOff, copySz int
			if cmd&0x01 != 0 && pos < len(delta) {
				copyOff |= int(delta[pos])
				pos++
			}
			if cmd&0x02 != 0 && pos < len(delta) {
				copyOff |= int(delta[pos]) << 8
				pos++
			}
			if cmd&0x04 != 0 && pos < len(delta) {
				copyOff |= int(delta[pos]) << 16
				pos++
			}
			if cmd&0x08 != 0 && pos < len(delta) {
				copyOff |= int(delta[pos]) << 24
				pos++
			}
			if cmd&0x10 != 0 && pos < len(delta) {
				copySz |= int(delta[pos])
				pos++
			}
			if cmd&0x20 != 0 && pos < len(delta) {
				copySz |= int(delta[pos]) << 8
				pos++
			}
			if cmd&0x40 != 0 && pos < len(delta) {
				copySz |= int(delta[pos]) << 16
				pos++
			}
			if copySz == 0 {
				copySz = 0x10000
			}
			if copyOff+copySz > len(base) {
				return nil, fmt.Errorf("git delta copy out of bounds")
			}
			out = append(out, base[copyOff:copyOff+copySz]...)
		} else if cmd != 0 {
			lit := int(cmd)
			if pos+lit > len(delta) {
				return nil, fmt.Errorf("git delta insert out of bounds")
			}
			out = append(out, delta[pos:pos+lit]...)
			pos += lit
		} else {
			return nil, fmt.Errorf("invalid git delta opcode 0")
		}
	}
	if len(out) != outLen {
		return nil, fmt.Errorf("git delta output size mismatch: got %d want %d", len(out), outLen)
	}
	return out, nil
}

type byteCounterReader struct {
	data []byte
	pos  int
}

func (r *byteCounterReader) Read(p []byte) (int, error) {
	if r.pos >= len(r.data) {
		return 0, io.EOF
	}
	n := copy(p, r.data[r.pos:])
	r.pos += n
	return n, nil
}

func (r *byteCounterReader) ReadByte() (byte, error) {
	if r.pos >= len(r.data) {
		return 0, io.EOF
	}
	b := r.data[r.pos]
	r.pos++
	return b, nil
}

func inflatePackObject(pack []byte, pos *int) ([]byte, error) {
	br := &byteCounterReader{data: pack[*pos:]}
	zr, err := zlib.NewReader(br)
	if err != nil {
		return nil, err
	}
	out, err := io.ReadAll(zr)
	_ = zr.Close()
	if err != nil {
		return nil, err
	}
	*pos += br.pos
	return out, nil
}

func unpackGitPackIntoMount(pack []byte, headOID [20]byte, m *mountEntry) error {
	if len(pack) < 12 || string(pack[:4]) != "PACK" {
		return fmt.Errorf("invalid git PACK header")
	}
	if binary.BigEndian.Uint32(pack[4:8]) != 2 {
		return fmt.Errorf("unsupported git PACK version")
	}
	numObjs := int(binary.BigEndian.Uint32(pack[8:12]))

	oidMap := make(map[[20]byte]gitResolvedObj, numObjs)
	offsetMap := make(map[int][20]byte, numObjs)

	type pendingRefDelta struct {
		baseOID   [20]byte
		delta     []byte
		objOffset int
	}
	var pending []pendingRefDelta

	pos := 12
	for i := 0; i < numObjs; i++ {
		if pos >= len(pack) {
			return fmt.Errorf("truncated git PACK")
		}
		objOffset := pos
		b := pack[pos]
		pos++
		kind := (b >> 4) & 0x07
		for b&0x80 != 0 {
			if pos >= len(pack) {
				return fmt.Errorf("truncated git PACK header")
			}
			b = pack[pos]
			pos++
		}
		switch kind {
		case 1, 2, 3, 4:
			data, err := inflatePackObject(pack, &pos)
			if err != nil {
				return err
			}
			oid := computeGitOID(kind, data)
			oidMap[oid] = gitResolvedObj{kind: kind, data: data}
			offsetMap[objOffset] = oid
		case 6: // OFS_DELTA
			if pos >= len(pack) {
				return fmt.Errorf("truncated OFS_DELTA")
			}
			ob := pack[pos]
			pos++
			backOff := int(ob & 0x7f)
			for ob&0x80 != 0 {
				if pos >= len(pack) {
					return fmt.Errorf("truncated OFS_DELTA offset")
				}
				ob = pack[pos]
				pos++
				backOff = ((backOff + 1) << 7) | int(ob&0x7f)
			}
			delta, err := inflatePackObject(pack, &pos)
			if err != nil {
				return err
			}
			baseOID, ok := offsetMap[objOffset-backOff]
			if !ok {
				return fmt.Errorf("missing OFS_DELTA base")
			}
			baseObj := oidMap[baseOID]
			resolved, err := applyGitDelta(baseObj.data, delta)
			if err != nil {
				return err
			}
			oid := computeGitOID(baseObj.kind, resolved)
			oidMap[oid] = gitResolvedObj{kind: baseObj.kind, data: resolved}
			offsetMap[objOffset] = oid
		case 7: // REF_DELTA
			if pos+20 > len(pack) {
				return fmt.Errorf("truncated REF_DELTA")
			}
			var baseOID [20]byte
			copy(baseOID[:], pack[pos:pos+20])
			pos += 20
			delta, err := inflatePackObject(pack, &pos)
			if err != nil {
				return err
			}
			if baseObj, ok := oidMap[baseOID]; ok {
				resolved, err := applyGitDelta(baseObj.data, delta)
				if err != nil {
					return err
				}
				oid := computeGitOID(baseObj.kind, resolved)
				oidMap[oid] = gitResolvedObj{kind: baseObj.kind, data: resolved}
				offsetMap[objOffset] = oid
			} else {
				pending = append(pending, pendingRefDelta{baseOID: baseOID, delta: delta, objOffset: objOffset})
			}
		default:
			return fmt.Errorf("unsupported git PACK object type %d", kind)
		}
	}

	for len(pending) > 0 {
		progressed := false
		rem := pending[:0]
		for _, p := range pending {
			if baseObj, ok := oidMap[p.baseOID]; ok {
				resolved, err := applyGitDelta(baseObj.data, p.delta)
				if err != nil {
					return err
				}
				oid := computeGitOID(baseObj.kind, resolved)
				oidMap[oid] = gitResolvedObj{kind: baseObj.kind, data: resolved}
				offsetMap[p.objOffset] = oid
				progressed = true
			} else {
				rem = append(rem, p)
			}
		}
		pending = rem
		if !progressed {
			return fmt.Errorf("unresolved REF_DELTA base objects")
		}
	}

	commitObj, ok := oidMap[headOID]
	if !ok || commitObj.kind != 1 {
		return fmt.Errorf("missing HEAD commit in PACK")
	}
	var rootTreeOID [20]byte
	foundTree := false
	for _, line := range strings.Split(string(commitObj.data), "\n") {
		if line == "" {
			break
		}
		if strings.HasPrefix(line, "tree ") && len(line) >= 45 {
			raw, err := hex.DecodeString(line[5:45])
			if err == nil && len(raw) == 20 {
				copy(rootTreeOID[:], raw)
				foundTree = true
			}
			break
		}
	}
	if !foundTree {
		return fmt.Errorf("HEAD commit missing tree header")
	}
	return checkoutGitTree(oidMap, rootTreeOID, "", m)
}

func checkoutGitTree(oidMap map[[20]byte]gitResolvedObj, treeOID [20]byte, prefix string, m *mountEntry) error {
	treeObj, ok := oidMap[treeOID]
	if !ok || treeObj.kind != 2 {
		return fmt.Errorf("missing git tree object")
	}
	data := treeObj.data
	pos := 0
	for pos < len(data) {
		sp := bytes.IndexByte(data[pos:], ' ')
		if sp < 0 {
			return fmt.Errorf("invalid git tree entry")
		}
		modeStr := string(data[pos : pos+sp])
		pos += sp + 1
		nul := bytes.IndexByte(data[pos:], 0)
		if nul < 0 || pos+nul+1+20 > len(data) {
			return fmt.Errorf("truncated git tree entry")
		}
		name := string(data[pos : pos+nul])
		var childOID [20]byte
		copy(childOID[:], data[pos+nul+1:pos+nul+21])
		pos += nul + 21

		rel := name
		if prefix != "" {
			rel = prefix + "/" + name
		}
		switch modeStr {
		case "40000", "040000":
			insertMountDir(m, rel, 0o755, 0)
			if err := checkoutGitTree(oidMap, childOID, rel, m); err != nil {
				return err
			}
		case "120000":
			blob, ok := oidMap[childOID]
			if !ok {
				return fmt.Errorf("missing symlink blob")
			}
			insertMountSymlink(m, rel, string(blob.data), 0o777, 0)
		default:
			blob, ok := oidMap[childOID]
			if !ok {
				return fmt.Errorf("missing file blob")
			}
			perm := uint32(0o644)
			if modeStr == "100755" {
				perm = 0o755
			}
			insertMountFile(m, rel, blob.data, perm, 0)
		}
	}
	return nil
}

func tryMountGitHTTP(client *http.Client, rawURL string, m *mountEntry) (bool, error) {
	base := strings.TrimRight(rawURL, "/")
	candidates := []string{base}
	if !strings.HasSuffix(base, ".git") {
		candidates = append(candidates, base+".git")
	}
	for _, cand := range candidates {
		req, err := http.NewRequest("GET", cand+"/info/refs?service=git-upload-pack", nil)
		if err != nil {
			continue
		}
		req.Header.Set("Accept", "application/x-git-upload-pack-advertisement")
		resp, err := client.Do(req)
		if err != nil {
			continue
		}
		body, readErr := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if readErr != nil || resp.StatusCode != http.StatusOK {
			continue
		}
		ct := resp.Header.Get("Content-Type")
		if !strings.HasPrefix(ct, "application/x-git-upload-pack-advertisement") {
			continue
		}
		head, ok := parseGitAdvertisement(body)
		if !ok {
			continue
		}
		postBody := buildGitUploadPackRequest(head.oidHex)
		postReq, err := http.NewRequest("POST", cand+"/git-upload-pack", bytes.NewReader(postBody))
		if err != nil {
			return true, err
		}
		postReq.Header.Set("Content-Type", "application/x-git-upload-pack-request")
		postResp, err := client.Do(postReq)
		if err != nil {
			return true, err
		}
		packRespBody, err := io.ReadAll(postResp.Body)
		_ = postResp.Body.Close()
		if err != nil {
			return true, err
		}
		if postResp.StatusCode != http.StatusOK {
			return true, fmt.Errorf("git-upload-pack HTTP %d", postResp.StatusCode)
		}
		packBytes, err := demuxGitSideband(packRespBody)
		if err != nil {
			return true, err
		}
		if err := unpackGitPackIntoMount(packBytes, head.oid, m); err != nil {
			return true, err
		}
		return true, nil
	}
	return false, nil
}
