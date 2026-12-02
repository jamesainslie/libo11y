package dsym

import (
	"bytes"
	"cmp"
	"context"
	"debug/dwarf"
	"debug/macho"
	"errors"
	"fmt"
	"io"
	"path"
	"slices"
	"strings"
)

// Mach-O symbol type bits.
const (
	nStab     = 0xe0 // a debugging entry
	nTypeMask = 0x0e
	nSect     = 0x0e // defined in a section
)

// maxRefDepth bounds how many DW_AT_abstract_origin and
// DW_AT_specification links a name lookup follows.
const maxRefDepth = 8

// ErrCompressed is returned for a file with zlib-compressed debug
// sections. debug/macho would inflate such a section to whatever length
// it declares, so a small upload could claim gigabytes. Apple's
// toolchains never write them.
var ErrCompressed = errors.New("dsym: compressed debug sections (__zdebug_* or ZLIB) are not supported")

// ctxCheckEvery is how many DWARF entries Build reads between checks of
// its context.
const ctxCheckEvery = 4096

// refuseCompressed reports ErrCompressed when any section is named
// __zdebug_* or is a __debug_* section whose data starts with "ZLIB",
// the two forms debug/macho inflates. It reads at most four bytes of
// each section.
func refuseCompressed(f *macho.File) error {
	for _, s := range f.Sections {
		switch {
		case strings.HasPrefix(s.Name, "__zdebug"):
			return ErrCompressed
		case strings.HasPrefix(s.Name, "__debug") && s.Size >= 4:
			var head [4]byte
			if _, err := s.ReadAt(head[:], 0); err != nil {
				return fmt.Errorf("dsym: reading section %s: %w", s.Name, err)
			}
			if string(head[:]) == "ZLIB" {
				return ErrCompressed
			}
		}
	}
	return nil
}

// Build reads one thin Mach-O file with DWARF, such as the file in a
// dSYM bundle's Contents/Resources/DWARF directory or one slice Slices
// returned, and indexes its functions, inlined functions, line table and
// symbol table. It refuses compressed debug sections, and stops with
// ctx's error once ctx ends.
func Build(ctx context.Context, data []byte) (ix *Index, err error) {
	// debug/macho and debug/dwarf are meant to refuse malformed input with
	// an error, but a panic deep in either must not take the caller down.
	defer func() {
		if r := recover(); r != nil {
			ix, err = nil, fmt.Errorf("dsym: malformed debug info: %v", r)
		}
	}()
	f, err := macho.NewFile(bytes.NewReader(data))
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrNotMachO, err)
	}
	defer func() { _ = f.Close() }()
	text := f.Segment("__TEXT")
	if text == nil {
		return nil, errors.New("dsym: no __TEXT segment")
	}
	if err := refuseCompressed(f); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	d, err := f.DWARF()
	if err != nil {
		return nil, fmt.Errorf("dsym: reading DWARF: %w", err)
	}
	b := &builder{ctx: ctx, d: d, base: text.Addr, strIdx: map[string]uint32{}, names: map[dwarf.Offset]string{}}
	if err := b.walk(); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	b.symbols(f)
	return b.finish(), nil
}

// node is a function while the tree is built.
type node struct {
	name     string
	callFile string
	callLine uint32
	spans    []span
	children []*node
}

type builder struct {
	ctx    context.Context
	d      *dwarf.Data
	base   uint64
	strs   []string
	strIdx map[string]uint32
	names  map[dwarf.Offset]string
	roots  []*node
	rows   []lineRow
	syms   []symbol
}

// cu is what one compilation unit's DIEs need.
type cu struct {
	compDir string
	files   []*dwarf.LineFile
}

// walk reads every DIE. A subprogram with code starts a root, wherever it
// is nested; an inlined subroutine with code becomes a child of the
// function it is in, through any lexical blocks between them.
func (b *builder) walk() error {
	r := b.d.Reader()
	var unit cu
	// stack holds, for each open DIE with children, the function its
	// children are in.
	var stack []*node
	for n := 0; ; n++ {
		if n%ctxCheckEvery == 0 {
			if err := b.ctx.Err(); err != nil {
				return err
			}
		}
		e, err := r.Next()
		if err != nil {
			return fmt.Errorf("dsym: reading DWARF: %w", err)
		}
		if e == nil {
			return nil
		}
		if e.Tag == 0 {
			if len(stack) > 0 {
				stack = stack[:len(stack)-1]
			}
			continue
		}
		var in *node
		if len(stack) > 0 {
			in = stack[len(stack)-1]
		}
		self := in
		switch e.Tag {
		case dwarf.TagCompileUnit, dwarf.TagPartialUnit:
			if unit, err = b.unit(e); err != nil {
				return err
			}
			self = nil
		case dwarf.TagSubprogram:
			self = nil
			if spans := b.spans(e); len(spans) > 0 {
				n := &node{name: b.name(e, 0), spans: spans}
				b.roots = append(b.roots, n)
				self = n
			}
		case dwarf.TagInlinedSubroutine:
			if in == nil {
				break
			}
			if spans := b.spans(e); len(spans) > 0 {
				n := &node{name: b.name(e, 0), spans: spans}
				n.callFile, n.callLine = unit.callSite(e)
				in.children = append(in.children, n)
				self = n
			}
		}
		if e.Children {
			stack = append(stack, self)
		}
	}
}

// unit reads a compilation unit's line table.
func (b *builder) unit(e *dwarf.Entry) (cu, error) {
	u := cu{}
	u.compDir, _ = e.Val(dwarf.AttrCompDir).(string)
	lr, err := b.d.LineReader(e)
	if err != nil {
		return u, fmt.Errorf("dsym: reading the line table: %w", err)
	}
	if lr == nil {
		return u, nil
	}
	u.files = lr.Files()
	var le dwarf.LineEntry
	var seq []lineRow
	for n := 1; ; n++ {
		if n%ctxCheckEvery == 0 {
			if err := b.ctx.Err(); err != nil {
				return u, err
			}
		}
		if err := lr.Next(&le); err != nil {
			if errors.Is(err, io.EOF) {
				break
			}
			return u, fmt.Errorf("dsym: reading the line table: %w", err)
		}
		if le.Address >= b.base && le.Address-b.base <= maxOffset {
			row := lineRow{addr: le.Address - b.base}
			if !le.EndSequence && le.File != nil {
				row.file = b.str(u.clean(le.File.Name)) + 1
				row.line = uint32(max(le.Line, 0))
			}
			seq = append(seq, row)
		}
		if le.EndSequence {
			b.rows = append(b.rows, compactSequence(seq)...)
			seq = seq[:0]
		}
	}
	b.rows = append(b.rows, compactSequence(seq)...)
	// Files may grow as the program runs (DW_LNE_define_file).
	u.files = lr.Files()
	return u, nil
}

// callSite resolves an inlined subroutine's DW_AT_call_file through the
// unit's file table.
func (u cu) callSite(e *dwarf.Entry) (string, uint32) {
	var file string
	if i, ok := e.Val(dwarf.AttrCallFile).(int64); ok && i >= 0 && i < int64(len(u.files)) && u.files[i] != nil {
		file = u.clean(u.files[i].Name)
	}
	line, _ := e.Val(dwarf.AttrCallLine).(int64)
	return file, uint32(max(line, 0))
}

// clean keeps a path as DWARF gives it, except that an absolute path
// under the compilation directory loses that prefix. Stacks then name
// files relative to the build's root, not the build machine's checkout.
func (u cu) clean(p string) string {
	if u.compDir == "" || !path.IsAbs(p) {
		return p
	}
	dir := strings.TrimSuffix(u.compDir, "/") + "/"
	if rest, ok := strings.CutPrefix(p, dir); ok && rest != "" {
		return rest
	}
	return p
}

// maxOffset bounds the offsets the index keeps. No binary's code lies
// 2^48 bytes past its __TEXT segment, and the bound keeps every span
// delta Encode writes inside an int64.
const maxOffset = 1 << 48

// spans returns a DIE's address ranges as offsets from __TEXT, leaving
// out empty ranges, any below __TEXT, such as those of functions the
// linker removed, and any past maxOffset.
func (b *builder) spans(e *dwarf.Entry) []span {
	ranges, err := b.d.Ranges(e)
	if err != nil {
		return nil
	}
	var out []span
	for _, r := range ranges {
		if r[0] < b.base || r[1] <= r[0] || r[1]-b.base > maxOffset {
			continue
		}
		out = append(out, span{r[0] - b.base, r[1] - b.base})
	}
	return out
}

// name is a DIE's DW_AT_name, else the name of the DIE its
// DW_AT_abstract_origin or DW_AT_specification refers to, else its
// linkage name.
func (b *builder) name(e *dwarf.Entry, depth int) string {
	if n, ok := e.Val(dwarf.AttrName).(string); ok && n != "" {
		return n
	}
	if depth < maxRefDepth {
		for _, attr := range []dwarf.Attr{dwarf.AttrAbstractOrigin, dwarf.AttrSpecification} {
			if off, ok := e.Val(attr).(dwarf.Offset); ok {
				if n := b.nameAt(off, depth+1); n != "" {
					return n
				}
			}
		}
	}
	for _, attr := range []dwarf.Attr{dwarf.AttrLinkageName, dwarf.Attr(0x2007)} { // 0x2007 is DW_AT_MIPS_linkage_name
		if n, ok := e.Val(attr).(string); ok && n != "" {
			return n
		}
	}
	return ""
}

// nameAt is the name of the DIE at off. Only names found are cached: an
// empty result may come from the depth limit, which a shallower lookup of
// the same DIE would not reach.
func (b *builder) nameAt(off dwarf.Offset, depth int) string {
	if n, ok := b.names[off]; ok {
		return n
	}
	r := b.d.Reader()
	r.Seek(off)
	e, err := r.Next()
	if err != nil || e == nil {
		return ""
	}
	n := b.name(e, depth)
	if n != "" {
		b.names[off] = n
	}
	return n
}

// symbols reads the symbol table's functions in __TEXT,__text, the names
// of code the DWARF does not describe. Each runs to the next one, or to
// the end of the section. Symbols outside the section, such as
// __mh_execute_header, which the linker gives the section number of
// __text, are left out.
func (b *builder) symbols(f *macho.File) {
	if f.Symtab == nil {
		return
	}
	sect, start, end := 0, uint64(0), uint64(0)
	for i, s := range f.Sections {
		if s.Seg == "__TEXT" && s.Name == "__text" {
			sect, start, end = i+1, s.Addr, s.Addr+s.Size
			break
		}
	}
	if sect == 0 {
		return
	}
	type sym struct {
		addr uint64
		ext  bool
		name string
	}
	var syms []sym
	for _, s := range f.Symtab.Syms {
		if s.Type&nStab != 0 || s.Type&nTypeMask != nSect || int(s.Sect) != sect || s.Value < max(start, b.base) || s.Value >= end {
			continue
		}
		syms = append(syms, sym{s.Value, s.Type&0x01 != 0, strings.TrimPrefix(s.Name, "_")})
	}
	// At one address, an external symbol wins over a local one, then the
	// first name in byte order, so the choice is deterministic.
	slices.SortFunc(syms, func(a, b sym) int {
		if c := cmp.Compare(a.addr, b.addr); c != 0 {
			return c
		}
		if a.ext != b.ext {
			if a.ext {
				return -1
			}
			return 1
		}
		return strings.Compare(a.name, b.name)
	})
	syms = slices.CompactFunc(syms, func(a, b sym) bool { return a.addr == b.addr })
	for i, s := range syms {
		next := end
		if i+1 < len(syms) {
			next = syms[i+1].addr
		}
		b.syms = append(b.syms, symbol{addr: s.addr - b.base, size: next - s.addr, name: b.str(s.name)})
	}
}

func (b *builder) str(s string) uint32 {
	if i, ok := b.strIdx[s]; ok {
		return i
	}
	i := uint32(len(b.strs))
	b.strs = append(b.strs, s)
	b.strIdx[s] = i
	return i
}

// finish flattens the tree and sorts the line table.
func (b *builder) finish() *Index {
	ix := &Index{textAddr: b.base}
	var flatten func(n *node)
	flatten = func(n *node) {
		i := len(ix.funcs)
		f := function{name: b.str(n.name), callLine: n.callLine, span0: uint32(len(ix.spans))}
		if n.callFile != "" {
			f.callFile = b.str(n.callFile) + 1
		}
		ix.spans = append(ix.spans, n.spans...)
		f.span1 = uint32(len(ix.spans))
		ix.funcs = append(ix.funcs, f)
		for _, c := range n.children {
			flatten(c)
		}
		ix.funcs[i].end = uint32(len(ix.funcs))
	}
	for _, r := range b.roots {
		flatten(r)
	}
	ix.lines = sortRows(b.rows)
	ix.syms = b.syms
	ix.strs = b.strs
	ix.index()
	return ix
}

// compactSequence keeps, at each address of one sequence, only the last
// row, which is the one that applies there. When that is the sequence's
// end, the address is a gap. rows is reused.
func compactSequence(rows []lineRow) []lineRow {
	out := rows[:0]
	for _, r := range rows {
		if n := len(out); n > 0 && out[n-1].addr == r.addr {
			out[n-1] = r
			continue
		}
		out = append(out, r)
	}
	return out
}

// sortRows orders the rows of compacted sequences by address. Where one
// sequence starts at the address another ends, the start wins over that
// end, so lookups never cross from one sequence into another.
func sortRows(rows []lineRow) []lineRow {
	slices.SortStableFunc(rows, func(a, b lineRow) int {
		if c := cmp.Compare(a.addr, b.addr); c != 0 {
			return c
		}
		return cmp.Compare(min(a.file, 1), min(b.file, 1))
	})
	out := rows[:0]
	for _, r := range rows {
		if n := len(out); n > 0 && out[n-1].addr == r.addr {
			out[n-1] = r
			continue
		}
		out = append(out, r)
	}
	// A sequence end followed by nothing but another end adds nothing.
	return slices.CompactFunc(out, func(a, b lineRow) bool { return a.file == 0 && b.file == 0 })
}
