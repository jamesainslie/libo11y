package dsym

import "sort"

// Frame is one function of a resolved address. File and Line are empty
// when the debug info does not say, as for a name found only in the
// symbol table.
type Frame struct {
	Function string
	File     string
	Line     int
}

// Index resolves offsets from the start of a binary's __TEXT segment to
// functions, files and lines. Build makes one from a dSYM; Decode reads
// one Encode wrote. It is read-only once made and safe for concurrent
// use.
type Index struct {
	textAddr uint64
	strs     []string
	// funcs holds every function with code, in depth-first order: each
	// subprogram is followed by the inlined functions in it.
	funcs []function
	// spans holds the address ranges of every function, funcs[i]'s at
	// spans[funcs[i].span0:funcs[i].span1].
	spans []span
	// lines holds the line table rows sorted by address. A row with file
	// 0 marks the end of a sequence: no line covers the addresses from
	// it to the next row.
	lines []lineRow
	// syms holds the symbol table's functions in __TEXT,__text, sorted by
	// address.
	syms []symbol

	// roots holds the spans of the subprograms (functions at depth 0),
	// sorted by start, and reach[i] the highest end among roots[:i+1].
	// Both are derived from funcs and spans.
	roots []rootSpan
	reach []uint64
}

// function is a subprogram or an inlined function.
type function struct {
	name uint32 // index into strs
	// callFile (index into strs plus one, 0 for none) and callLine are
	// where the enclosing function calls an inlined one. A subprogram
	// has none.
	callFile uint32
	callLine uint32
	// end is the index in funcs after this function's last descendant.
	end          uint32
	span0, span1 uint32
}

// span is a half-open range of offsets.
type span struct{ low, high uint64 }

type lineRow struct {
	addr uint64
	file uint32 // index into strs plus one; 0 ends a sequence
	line uint32
}

type symbol struct {
	addr, size uint64
	name       uint32
}

type rootSpan struct {
	span
	fn uint32
}

// maxLookupSteps bounds the root spans, functions and spans one Lookup
// reads. A real index needs a few hundred at most; an index laid out to
// cost more, such as one root reaching over thousands or one function
// with thousands of inlined functions at one level, gives up instead,
// with the chain found so far. Offsets come from public ingest.
const maxLookupSteps = 1 << 14

// Lookup resolves offset, an address minus the binary's __TEXT address,
// to the chain of functions at it, innermost first: the deepest inlined
// function at the line table's location, then each enclosing function
// at the call site of the one inlined into it, ending with the
// subprogram. An address no subprogram covers resolves to the name the
// symbol table gives it, with no file or line. Lookup returns nil when
// nothing covers offset. It reads at most about maxLookupSteps root
// spans, functions and spans, which bounds the chain's depth too.
func (ix *Index) Lookup(offset uint64) []Frame {
	steps := maxLookupSteps
	root, ok := ix.root(offset, &steps)
	if !ok {
		if name, ok := ix.symbol(offset); ok {
			return []Frame{{Function: name}}
		}
		return nil
	}
	chain := []uint32{root}
	for cur := root; ; {
		next, ok := ix.child(cur, offset, &steps)
		if !ok {
			break
		}
		chain = append(chain, next)
		cur = next
	}
	frames := make([]Frame, 0, len(chain))
	deepest := Frame{Function: ix.name(chain, len(chain)-1, offset)}
	deepest.File, deepest.Line = ix.line(offset)
	frames = append(frames, deepest)
	for k := len(chain) - 2; k >= 0; k-- {
		inlined := ix.funcs[chain[k+1]]
		f := Frame{Function: ix.name(chain, k, offset), Line: int(inlined.callLine)}
		if inlined.callFile > 0 {
			f.File = ix.strs[inlined.callFile-1]
		}
		frames = append(frames, f)
	}
	return frames
}

// name is the name of chain[k]. A subprogram without one takes the
// symbol table's name at offset; an inlined function without one stays
// unnamed, since that symbol names the function it is inlined into.
func (ix *Index) name(chain []uint32, k int, offset uint64) string {
	if n := ix.strs[ix.funcs[chain[k]].name]; n != "" || k > 0 {
		return n
	}
	n, _ := ix.symbol(offset)
	return n
}

// root finds the subprogram covering offset, within steps.
func (ix *Index) root(offset uint64, steps *int) (uint32, bool) {
	i := sort.Search(len(ix.roots), func(i int) bool { return ix.roots[i].low > offset }) - 1
	for ; i >= 0 && ix.reach[i] > offset; i-- {
		if *steps--; *steps < 0 {
			return 0, false
		}
		if ix.roots[i].high > offset {
			return ix.roots[i].fn, true
		}
	}
	return 0, false
}

// child finds the function directly inlined into parent that covers
// offset, within steps.
func (ix *Index) child(parent uint32, offset uint64, steps *int) (uint32, bool) {
	end := ix.funcs[parent].end
	for c := parent + 1; c < end; c = ix.funcs[c].end {
		if *steps--; *steps < 0 {
			return 0, false
		}
		if ix.covers(c, offset, steps) {
			return c, true
		}
	}
	return 0, false
}

// covers reports whether function i covers offset, counting each span it
// reads against steps.
func (ix *Index) covers(i uint32, offset uint64, steps *int) bool {
	f := ix.funcs[i]
	for _, s := range ix.spans[f.span0:f.span1] {
		if *steps--; *steps < 0 {
			return false
		}
		if s.low <= offset && offset < s.high {
			return true
		}
	}
	return false
}

// line finds the file and line of offset in the line table.
func (ix *Index) line(offset uint64) (string, int) {
	i := sort.Search(len(ix.lines), func(i int) bool { return ix.lines[i].addr > offset }) - 1
	if i < 0 || ix.lines[i].file == 0 || ix.lines[i].line == 0 {
		return "", 0
	}
	return ix.strs[ix.lines[i].file-1], int(ix.lines[i].line)
}

// symbol finds the symbol table's function at offset.
func (ix *Index) symbol(offset uint64) (string, bool) {
	i := sort.Search(len(ix.syms), func(i int) bool { return ix.syms[i].addr > offset }) - 1
	if i < 0 || offset-ix.syms[i].addr >= ix.syms[i].size {
		return "", false
	}
	return ix.strs[ix.syms[i].name], true
}

// TextAddr is the __TEXT segment's address in the binary, which every
// offset counts from.
func (ix *Index) TextAddr() uint64 { return ix.textAddr }

// What Size counts for each part of an index, in bytes.
const (
	strHeader = 16
	fnSize    = 20
	spanSize  = 16
	lineSize  = 16
	symSize   = 24
	rootSize  = 32 // a rootSpan and its reach
	overhead  = 256
)

// Size estimates the memory the index holds, for a cache's byte budget.
func (ix *Index) Size() int64 {
	n := int64(overhead)
	for _, s := range ix.strs {
		n += strHeader + int64(len(s))
	}
	n += int64(len(ix.funcs))*fnSize + int64(len(ix.spans))*spanSize +
		int64(len(ix.lines))*lineSize + int64(len(ix.syms))*symSize + int64(len(ix.roots))*rootSize
	return n
}

// index derives roots and reach from funcs and spans. Every function at
// depth 0 is a root.
func (ix *Index) index() {
	ix.roots = ix.roots[:0]
	for i := uint32(0); i < uint32(len(ix.funcs)); i = ix.funcs[i].end {
		f := ix.funcs[i]
		for _, s := range ix.spans[f.span0:f.span1] {
			ix.roots = append(ix.roots, rootSpan{span: s, fn: i})
		}
	}
	sort.SliceStable(ix.roots, func(a, b int) bool { return ix.roots[a].low < ix.roots[b].low })
	ix.reach = make([]uint64, len(ix.roots))
	var hi uint64
	for i, r := range ix.roots {
		hi = max(hi, r.high)
		ix.reach[i] = hi
	}
}
