package o11yrum

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"

	"go.opentelemetry.io/collector/pdata/pcommon"

	"github.com/libo11y/libo11y/go/o11yrum/internal/dsym"
)

// A native stack, as spec section 6 has it, lists the frames innermost
// first, one per line, as
//
//	<index> <binary> 0x<address> 0x<load address> + <offset>
//
// where offset is decimal and counts from the start of the binary's
// __TEXT segment. o11y.rum.error.binary_images lists the binaries, one per
// line, as "<UUID> <load address> <name>". A record that carries
// o11y.rum.error.binary_images is native.

// nativeFrame is one parsed line of a native stack.
type nativeFrame struct {
	ok bool
	// rest is the line after its index, kept to renumber a frame that does
	// not resolve without otherwise changing it.
	rest   string
	binary string
	addr   string // the address as written, 0x and all
	load   uint64
	offset uint64
}

// lineSpace is the white space that separates the fields of a line.
const lineSpace = " \t\r"

// cutLastField splits the last white-space separated field off s.
func cutLastField(s string) (rest, field string) {
	s = strings.TrimRight(s, lineSpace)
	i := strings.LastIndexAny(s, lineSpace)
	if i < 0 {
		return "", s
	}
	return s[:i], s[i+1:]
}

// cutFirstField splits the first white-space separated field off s.
func cutFirstField(s string) (field, rest string) {
	s = strings.TrimLeft(s, lineSpace)
	i := strings.IndexAny(s, lineSpace)
	if i < 0 {
		return s, ""
	}
	return s[:i], s[i:]
}

// parseHex reads a 0x-prefixed hexadecimal number.
func parseHex(s string) (uint64, bool) {
	if len(s) < 3 || s[0] != '0' || (s[1] != 'x' && s[1] != 'X') {
		return 0, false
	}
	v, err := strconv.ParseUint(s[2:], 16, 64)
	return v, err == nil
}

// parseNativeFrame parses one stack line. The binary name may hold
// spaces, so the line is read from the right: the last three fields are
// the load address, "+" and the offset, the field before them the
// address, the first field the index, and the rest the name.
func parseNativeFrame(line string) nativeFrame {
	index, rest := cutFirstField(line)
	if index == "" || strings.Trim(index, "0123456789") != "" {
		return nativeFrame{}
	}
	body, offTok := cutLastField(rest)
	body, plus := cutLastField(body)
	body, loadTok := cutLastField(body)
	body, addrTok := cutLastField(body)
	name := strings.Trim(body, lineSpace)
	offset, err := strconv.ParseUint(offTok, 10, 64)
	load, loadOK := parseHex(loadTok)
	_, addrOK := parseHex(addrTok)
	if err != nil || plus != "+" || !loadOK || !addrOK || name == "" {
		return nativeFrame{}
	}
	return nativeFrame{ok: true, rest: rest, binary: name, addr: addrTok, load: load, offset: offset}
}

// binaryImage is one line of o11y.rum.error.binary_images.
type binaryImage struct {
	uuid [16]byte
	load uint64
	name string
}

// parseBinaryImages reads o11y.rum.error.binary_images. A line that does
// not parse is skipped.
func parseBinaryImages(s string) []binaryImage {
	var images []binaryImage
	for line := range strings.SplitSeq(s, "\n") {
		uuidTok, rest := cutFirstField(line)
		loadTok, rest := cutFirstField(rest)
		name := strings.Trim(rest, lineSpace)
		uuid, ok := dsym.ParseUUID(uuidTok)
		load, loadOK := parseHex(loadTok)
		if !ok || !loadOK || name == "" {
			continue
		}
		images = append(images, binaryImage{uuid: uuid, load: load, name: name})
	}
	return images
}

// imageOf finds the image a frame is in: by load address, else by name.
func imageOf(images []binaryImage, f nativeFrame) (binaryImage, bool) {
	for _, im := range images {
		if im.load == f.load {
			return im, true
		}
	}
	for _, im := range images {
		if im.name == f.binary {
			return im, true
		}
	}
	return binaryImage{}, false
}

// nativeOut is one line of a symbolicated native stack.
type nativeOut struct {
	text string
	// frame is set for a stack frame, which is numbered; a line that did
	// not parse is kept as it was and is not.
	frame    bool
	resolved bool
	binary   string
	function string // set when resolved
	offset   uint64
}

// indexLoad is a batch's result for one symbol index key.
type indexLoad struct {
	ix      *dsym.Index
	err     error
	skipped bool // over the batch's load budget, or another index loading
}

// resolveNative symbolicates a native exception.stacktrace through the
// symbol indexes of its binaries and sets o11y.rum.error.fingerprint. The
// stack is rewritten only when at least one frame resolved.
func (s *symbolicator) resolveNative(ctx context.Context, namespace string, attrs pcommon.Map, images string, tally frameTally, budget *loadBudget) {
	var out []nativeOut
	if v, ok := attrs.Get(keyExcStacktrace); ok && v.Type() == pcommon.ValueTypeStr {
		var anyResolved bool
		out, anyResolved = s.symbolicateNative(ctx, namespace, v.Str(), parseBinaryImages(images), tally, budget)
		if anyResolved {
			texts := make([]string, len(out))
			for i, o := range out {
				texts[i] = o.text
			}
			v.SetStr(truncateLines(strings.Join(texts, "\n"), s.maxValueLen))
		}
	}
	attrs.PutStr(keyErrorFingerprint, nativeFingerprint(strAttr(attrs, keyExcType), strAttr(attrs, keyExcMessage), out))
}

// symbolicateNative resolves each frame of stack and returns the output
// lines, renumbered from 0, and whether any frame resolved. A resolved
// frame becomes one line per function of its inline chain, innermost
// first, all with the frame's address. Frames past maxFrames are dropped,
// and so are the lines and frames after the output passes maxValueLen,
// which truncation would cut anyway.
func (s *symbolicator) symbolicateNative(ctx context.Context, namespace, stack string, images []binaryImage, tally frameTally, budget *loadBudget) ([]nativeOut, bool) {
	var out []nativeOut
	anyResolved, frames, n, size := false, 0, 0, 0
	full := func(o nativeOut) bool {
		out = append(out, o)
		size += len(o.text) + 1
		return s.maxValueLen > 0 && size > s.maxValueLen
	}
	for line := range strings.SplitSeq(stack, "\n") {
		f := parseNativeFrame(line)
		if !f.ok {
			if full(nativeOut{text: line}) {
				break
			}
			continue
		}
		if frames == s.maxFrames {
			break
		}
		chain, result := s.lookupNative(ctx, namespace, images, f, frames, budget)
		frames++
		tally[result]++
		if len(chain) == 0 {
			n++
			if full(nativeOut{text: strconv.Itoa(n-1) + f.rest, frame: true, binary: f.binary, offset: f.offset}) {
				break
			}
			continue
		}
		anyResolved = true
		stop := false
		for _, fn := range chain {
			name := fn.Function
			if name == "" {
				name = "?"
			}
			text := fmt.Sprintf("%d %s %s %s", n, f.binary, f.addr, name)
			switch {
			case fn.File != "" && fn.Line > 0:
				text += fmt.Sprintf(" (%s:%d)", fn.File, fn.Line)
			case fn.File != "":
				text += " (" + fn.File + ")"
			}
			n++
			if stop = full(nativeOut{text: text, frame: true, resolved: true, binary: f.binary, function: name, offset: f.offset}); stop {
				break
			}
		}
		if stop {
			break
		}
	}
	return out, anyResolved
}

// lookupNative resolves one frame, the pos-th of its stack, and returns
// its inline chain with the frame result to count. Every frame but the
// first holds a return address, the instruction after a call, so it is
// looked up one byte earlier, inside the call, which keeps a call that
// ends a function or a line from resolving to what follows it. A frame
// past the batch's deadline is skipped, even with its index cached:
// public ingest picks the frames, and each costs a lookup. Waiting for a
// cold index ends at the deadline too, and the deadline is checked again
// just before the lookup.
func (s *symbolicator) lookupNative(ctx context.Context, namespace string, images []binaryImage, f nativeFrame, pos int, budget *loadBudget) ([]dsym.Frame, string) {
	im, ok := imageOf(images, f)
	if !ok || !validSegment(namespace) || budget.expired() {
		return nil, frameSkipped
	}
	r := s.index(ctx, dsymKey(namespace, dsym.UUIDKey(im.uuid), dsymIndexObject), budget)
	switch {
	case r.skipped:
		return nil, frameSkipped
	case r.err != nil:
		return nil, frameError
	case r.ix == nil:
		return nil, frameMiss
	}
	if budget.expired() {
		return nil, frameSkipped // the index came in after the batch's deadline
	}
	off := f.offset
	if pos > 0 && off > 0 {
		off--
	}
	chain := r.ix.Lookup(off)
	if len(chain) == 0 {
		return nil, frameUnmapped
	}
	return chain, frameHit
}

// index returns the symbol index under key. A batch reads each key from
// the store at most once, and only within its load budget. It keeps no
// index of its own: an index is used from the shared cache, so the
// cache's byte budget bounds what indexes hold, and a frame whose index
// the cache has dropped since the batch loaded it is skipped.
func (s *symbolicator) index(ctx context.Context, key string, budget *loadBudget) indexLoad {
	if v, err, cached := s.cache.lookupObject(key); cached {
		ix, _ := v.(*dsym.Index)
		return indexLoad{ix: ix, err: err}
	}
	if r, ok := budget.indexes[key]; ok {
		return r
	}
	var r indexLoad
	switch {
	case ctx.Err() != nil:
		r.err = ctx.Err()
	case !budget.allow():
		r.skipped = true
	default:
		// The wait ends at the batch's deadline; the load itself goes on,
		// detached and bounded, for the cache.
		wait, cancel := context.WithDeadline(ctx, budget.deadline)
		r.ix, r.err = s.cache.getIndex(wait, key)
		late := r.err != nil && ctx.Err() == nil && errors.Is(wait.Err(), context.DeadlineExceeded)
		cancel()
		if late || errors.Is(r.err, errIndexBusy) {
			r = indexLoad{skipped: true}
		}
	}
	if budget.indexes == nil {
		budget.indexes = map[string]indexLoad{}
	}
	budget.indexes[key] = indexLoad{err: r.err, skipped: r.skipped || r.ix != nil}
	return r
}

// nativeFingerprint is a native error's grouping key: a hash of the
// exception type and the binary and function of the first five resolved
// output lines, inlined functions counted. With none resolved it takes
// the binary and offset of the first five frames, which do not move with
// the load address. With no frames it falls back to the message with
// digits folded, as fingerprint does.
func nativeFingerprint(excType, message string, out []nativeOut) string {
	h := sha256.New()
	_, _ = io.WriteString(h, "o11yrum-fp-native-v1\n"+excType+"\n")
	n := 0
	for _, o := range out {
		if !o.resolved {
			continue
		}
		_, _ = io.WriteString(h, o.binary+"\n"+o.function+"\n")
		if n++; n == fingerprintFrames {
			break
		}
	}
	if n == 0 {
		for _, o := range out {
			if !o.frame {
				continue
			}
			_, _ = io.WriteString(h, o.binary+"\n+"+strconv.FormatUint(o.offset, 10)+"\n")
			if n++; n == fingerprintFrames {
				break
			}
		}
	}
	if n == 0 {
		_, _ = io.WriteString(h, truncateUTF8(digits.ReplaceAllString(message, "0"), 256))
	}
	return hex.EncodeToString(h.Sum(nil)[:16])
}
