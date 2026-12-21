package mount

import (
	"bytes"
	"compress/zlib"
	"crypto/sha1"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"path"
	"strconv"
	"strings"
)

type packObjType uint8

const (
	packCommit   packObjType = 1
	packTree     packObjType = 2
	packBlob     packObjType = 3
	packTag      packObjType = 4
	packOfsDelta packObjType = 6
	packRefDelta packObjType = 7
)

type headRef struct {
	OIDHex string
	OID    [20]byte
}

func hexToBytes20(h string) ([20]byte, bool) {
	var out [20]byte
	if len(h) != 40 {
		return out, false
	}
	b, err := hex.DecodeString(h)
	if err != nil || len(b) != 20 {
		return out, false
	}
	copy(out[:], b)
	return out, true
}

func parsePktLines(body []byte) [][]byte {
	var out [][]byte
	pos := 0
	for pos+4 <= len(body) {
		n, err := strconv.ParseUint(string(body[pos:pos+4]), 16, 16)
		if err != nil {
			break
		}
		pos += 4
		if n == 0 {
			out = append(out, nil) // flush
			continue
		}
		if n < 4 || pos+int(n)-4 > len(body) {
			break
		}
		out = append(out, body[pos:pos+int(n)-4])
		pos += int(n) - 4
	}
	return out
}

func parseAdvertisement(body []byte) (headRef, bool) {
	for _, line := range parsePktLines(body) {
		if len(line) == 0 || line[0] == '#' {
			continue
		}
		s := string(line)
		if nul := strings.IndexByte(s, 0); nul >= 0 {
			s = s[:nul]
		}
		s = strings.TrimRight(s, "\r\n")
		if len(s) < 42 || s[40] != ' ' {
			continue
		}
		refName := s[41:]
		if refName == "HEAD" {
			oid, ok := hexToBytes20(s[:40])
			if ok {
				return headRef{OIDHex: s[:40], OID: oid}, true
			}
		}
	}
	return headRef{}, false
}

func pktLine(payload string) []byte {
	return []byte(fmt.Sprintf("%04x%s", len(payload)+4, payload))
}

func buildUploadPackRequest(oidHex string) []byte {
	var buf bytes.Buffer
	buf.Write(pktLine("want " + oidHex + " side-band-64k ofs-delta no-progress\n"))
	buf.Write(pktLine("deepen 1\n"))
	buf.WriteString("0000")
	buf.Write(pktLine("done\n"))
	return buf.Bytes()
}

func demuxSideband(body []byte) ([]byte, error) {
	var pack bytes.Buffer
	for _, line := range parsePktLines(body) {
		if len(line) == 0 {
			continue
		}
		if bytes.HasPrefix(line, []byte("NAK")) || bytes.HasPrefix(line, []byte("ACK")) ||
			bytes.HasPrefix(line, []byte("shallow ")) || bytes.HasPrefix(line, []byte("unshallow ")) {
			continue
		}
		if line[0] == 1 {
			pack.Write(line[1:])
		} else if line[0] == 3 {
			return nil, fmt.Errorf("git remote error: %s", strings.TrimSpace(string(line[1:])))
		}
	}
	if pack.Len() == 0 {
		if bytes.HasPrefix(body, []byte("PACK")) {
			return body, nil
		}
		return nil, fmt.Errorf("empty PACK payload in upload-pack response")
	}
	return pack.Bytes(), nil
}

func readVarintLE(buf []byte, pos *int) (int, error) {
	var val uint64
	var shift uint
	for {
		if *pos >= len(buf) {
			return 0, fmt.Errorf("truncated varint")
		}
		b := buf[*pos]
		*pos++
		val |= uint64(b&0x7f) << shift
		if (b & 0x80) == 0 {
			return int(val), nil
		}
		shift += 7
		if shift >= 63 {
			return 0, fmt.Errorf("varint overflow")
		}
	}
}

func applyGitDelta(base, delta []byte) ([]byte, error) {
	pos := 0
	srcSize, err := readVarintLE(delta, &pos)
	if err != nil {
		return nil, err
	}
	if srcSize != len(base) {
		return nil, fmt.Errorf("delta base size mismatch: got %d, want %d", len(base), srcSize)
	}
	dstSize, err := readVarintLE(delta, &pos)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 0, dstSize)
	for pos < len(delta) {
		cmd := delta[pos]
		pos++
		if (cmd & 0x80) != 0 {
			var copyOff, copySize int
			if (cmd & 0x01) != 0 {
				copyOff |= int(delta[pos])
				pos++
			}
			if (cmd & 0x02) != 0 {
				copyOff |= int(delta[pos]) << 8
				pos++
			}
			if (cmd & 0x04) != 0 {
				copyOff |= int(delta[pos]) << 16
				pos++
			}
			if (cmd & 0x08) != 0 {
				copyOff |= int(delta[pos]) << 24
				pos++
			}
			if (cmd & 0x10) != 0 {
				copySize |= int(delta[pos])
				pos++
			}
			if (cmd & 0x20) != 0 {
				copySize |= int(delta[pos]) << 8
				pos++
			}
			if (cmd & 0x40) != 0 {
				copySize |= int(delta[pos]) << 16
				pos++
			}
			if copySize == 0 {
				copySize = 0x10000
			}
			if copyOff+copySize > len(base) {
				return nil, fmt.Errorf("delta copy out of bounds")
			}
			out = append(out, base[copyOff:copyOff+copySize]...)
		} else if cmd > 0 {
			n := int(cmd)
			if pos+n > len(delta) {
				return nil, fmt.Errorf("delta insert out of bounds")
			}
			out = append(out, delta[pos:pos+n]...)
			pos += n
		} else {
			return nil, fmt.Errorf("reserved delta opcode 0")
		}
	}
	if len(out) != dstSize {
		return nil, fmt.Errorf("delta output size mismatch: got %d, want %d", len(out), dstSize)
	}
	return out, nil
}

func computeGitOID(kind packObjType, data []byte) [20]byte {
	var name string
	switch kind {
	case packCommit:
		name = "commit"
	case packTree:
		name = "tree"
	case packBlob:
		name = "blob"
	case packTag:
		name = "tag"
	default:
		name = "blob"
	}
	h := sha1.New()
	fmt.Fprintf(h, "%s %d\x00", name, len(data))
	h.Write(data)
	var out [20]byte
	h.Sum(out[:0])
	return out
}

type gitObject struct {
	kind packObjType
	data []byte
}

func inflatePackObject(pack []byte, pos *int) ([]byte, error) {
	br := bytes.NewReader(pack[*pos:])
	zr, err := zlib.NewReader(br)
	if err != nil {
		return nil, fmt.Errorf("open pack zlib stream: %w", err)
	}
	data, err := io.ReadAll(zr)
	_ = zr.Close()
	if err != nil {
		return nil, fmt.Errorf("inflate pack object: %w", err)
	}
	consumed := len(pack[*pos:]) - br.Len()
	*pos += consumed
	return data, nil
}

func UnpackPackIntoMount(fs *MemFS, pack []byte, headOID [20]byte) error {
	if len(pack) < 32 || string(pack[0:4]) != "PACK" {
		return fmt.Errorf("invalid PACK header")
	}
	ver := uint32(pack[4])<<24 | uint32(pack[5])<<16 | uint32(pack[6])<<8 | uint32(pack[7])
	if ver != 2 {
		return fmt.Errorf("unsupported PACK version %d", ver)
	}
	objCount := int(uint32(pack[8])<<24 | uint32(pack[9])<<16 | uint32(pack[10])<<8 | uint32(pack[11]))

	byOffset := make(map[int]gitObject, objCount)
	byOID := make(map[[20]byte]gitObject, objCount)

	pos := 12
	for i := 0; i < objCount; i++ {
		objStart := pos
		if pos >= len(pack) {
			return fmt.Errorf("truncated PACK at object %d", i)
		}
		b := pack[pos]
		pos++
		typ := packObjType((b >> 4) & 0x7)
		shift := uint(4)
		for (b & 0x80) != 0 {
			if pos >= len(pack) {
				return fmt.Errorf("truncated PACK object size")
			}
			b = pack[pos]
			pos++
			shift += 7
			_ = shift
		}

		var obj gitObject
		switch typ {
		case packCommit, packTree, packBlob, packTag:
			data, err := inflatePackObject(pack, &pos)
			if err != nil {
				return err
			}
			obj = gitObject{kind: typ, data: data}
		case packOfsDelta:
			b0 := pack[pos]
			pos++
			deltaOff := int(b0 & 0x7f)
			for (b0 & 0x80) != 0 {
				b0 = pack[pos]
				pos++
				deltaOff = ((deltaOff + 1) << 7) | int(b0&0x7f)
			}
			base, ok := byOffset[objStart-deltaOff]
			if !ok {
				return fmt.Errorf("OFS_DELTA base not found at offset %d", objStart-deltaOff)
			}
			delta, err := inflatePackObject(pack, &pos)
			if err != nil {
				return err
			}
			data, err := applyGitDelta(base.data, delta)
			if err != nil {
				return err
			}
			obj = gitObject{kind: base.kind, data: data}
		case packRefDelta:
			if pos+20 > len(pack) {
				return fmt.Errorf("truncated REF_DELTA base OID")
			}
			var baseOID [20]byte
			copy(baseOID[:], pack[pos:pos+20])
			pos += 20
			base, ok := byOID[baseOID]
			if !ok {
				return fmt.Errorf("REF_DELTA base not found: %x", baseOID)
			}
			delta, err := inflatePackObject(pack, &pos)
			if err != nil {
				return err
			}
			data, err := applyGitDelta(base.data, delta)
			if err != nil {
				return err
			}
			obj = gitObject{kind: base.kind, data: data}
		default:
			return fmt.Errorf("unsupported PACK object type %d", typ)
		}

		oid := computeGitOID(obj.kind, obj.data)
		byOffset[objStart] = obj
		byOID[oid] = obj
	}

	commit, ok := byOID[headOID]
	if !ok || commit.kind != packCommit {
		return fmt.Errorf("HEAD commit %x not found in PACK", headOID)
	}
	treeOID, ok := parseCommitTreeOID(commit.data)
	if !ok {
		return fmt.Errorf("HEAD commit missing tree header")
	}
	return checkoutTreeRecursive(fs, byOID, treeOID, "")
}

func parseCommitTreeOID(data []byte) ([20]byte, bool) {
	for _, line := range strings.Split(string(data), "\n") {
		if line == "" {
			break
		}
		if strings.HasPrefix(line, "tree ") {
			return hexToBytes20(strings.TrimPrefix(line, "tree "))
		}
	}
	return [20]byte{}, false
}

func checkoutTreeRecursive(fs *MemFS, byOID map[[20]byte]gitObject, treeOID [20]byte, prefix string) error {
	tree, ok := byOID[treeOID]
	if !ok || tree.kind != packTree {
		return fmt.Errorf("tree object %x not found", treeOID)
	}
	pos := 0
	d := tree.data
	for pos < len(d) {
		sp := bytes.IndexByte(d[pos:], ' ')
		if sp < 0 {
			break
		}
		modeStr := string(d[pos : pos+sp])
		pos += sp + 1
		nul := bytes.IndexByte(d[pos:], 0)
		if nul < 0 {
			break
		}
		name := string(d[pos : pos+nul])
		pos += nul + 1
		if pos+20 > len(d) {
			break
		}
		var oid [20]byte
		copy(oid[:], d[pos:pos+20])
		pos += 20

		rel := name
		if prefix != "" {
			rel = path.Join(prefix, name)
		}
		modeVal, _ := strconv.ParseUint(modeStr, 8, 32)
		switch modeVal {
		case 0o040000:
			fs.InsertDir(rel, 0o755, 0)
			if err := checkoutTreeRecursive(fs, byOID, oid, rel); err != nil {
				return err
			}
		case 0o120000:
			if blob, ok := byOID[oid]; ok {
				fs.InsertSymlink(rel, string(blob.data), 0o777, 0)
			}
		case 0o100755:
			if blob, ok := byOID[oid]; ok {
				fs.InsertFile(rel, blob.data, 0o755, 0)
			}
		default:
			if blob, ok := byOID[oid]; ok {
				fs.InsertFile(rel, blob.data, 0o644, 0)
			}
		}
	}
	return nil
}

// TryMountGitHTTP probes repoURL as a Git Smart HTTP endpoint (retrying once with .git)
// and checks out the shallow HEAD tree into fs. Returns (false, nil) if the URL is not a Git repo.
func TryMountGitHTTP(repoURL string, fs *MemFS, client *http.Client) (bool, error) {
	if client == nil {
		client = http.DefaultClient
	}
	base := strings.TrimRight(repoURL, "/")
	candidates := []string{base}
	if !strings.HasSuffix(strings.ToLower(base), ".git") {
		candidates = append(candidates, base+".git")
	}

	var chosen string
	var head headRef
	var found bool
	for _, c := range candidates {
		resp, err := client.Get(c + "/info/refs?service=git-upload-pack")
		if err != nil {
			continue
		}
		body, readErr := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if readErr != nil || resp.StatusCode != http.StatusOK {
			continue
		}
		ct := strings.ToLower(resp.Header.Get("Content-Type"))
		if !strings.Contains(ct, "git-upload-pack-advertisement") {
			continue
		}
		h, ok := parseAdvertisement(body)
		if !ok {
			continue
		}
		chosen = c
		head = h
		found = true
		break
	}
	if !found {
		return false, nil
	}

	reqBody := buildUploadPackRequest(head.OIDHex)
	req, err := http.NewRequest(http.MethodPost, chosen+"/git-upload-pack", bytes.NewReader(reqBody))
	if err != nil {
		return true, err
	}
	req.Header.Set("Content-Type", "application/x-git-upload-pack-request")
	resp, err := client.Do(req)
	if err != nil {
		return true, err
	}
	respBytes, err := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if err != nil {
		return true, err
	}
	if resp.StatusCode != http.StatusOK {
		return true, fmt.Errorf("git-upload-pack HTTP %d", resp.StatusCode)
	}
	pack, err := demuxSideband(respBytes)
	if err != nil {
		return true, err
	}
	if err := UnpackPackIntoMount(fs, pack, head.OID); err != nil {
		return true, err
	}
	return true, nil
}
