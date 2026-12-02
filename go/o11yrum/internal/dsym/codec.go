package dsym

import (
	"encoding/binary"
	"errors"
	"fmt"
	"math"
)

// The encoded index, format version 1. It is a small hand-rolled binary
// format rather than encoding/gob or JSON because the index must decode
// with every length checked against the bytes left, so a corrupt or
// hostile object can never make the decoder allocate more than the
// object's own size; gob decodes untrusted lengths and type descriptors
// itself. Varints and deltas keep it compact: addresses and sizes in a
// line table are small steps, so most rows take three or four bytes, and
// a string table stores each file and function name once.
//
// All integers are unsigned LEB128 varints unless marked zigzag:
//
//	magic        8 bytes, "O11YSYM" and the format version byte 0x01
//	text_addr    the __TEXT segment's address
//	n_strs       then each string: length, bytes
//	n_funcs      then each function, in depth-first order:
//	               name (string index), call_file (string index + 1,
//	               0 for none), call_line, descendants (functions
//	               nested in it), n_spans, then each span: low as a
//	               zigzag delta from the previous span's low, and
//	               high - low
//	n_lines      then each row, by address: address delta from the
//	               previous row, file (string index + 1, 0 ends a
//	               sequence), line
//	n_syms       then each symbol, by address: address delta from the
//	               previous symbol, size, name (string index)
//
// The data must end with the last symbol.
const magic = "O11YSYM\x01"

// Encode writes the index in its binary format. Equal indexes encode to
// equal bytes.
func (ix *Index) Encode() []byte {
	b := make([]byte, 0, 64+16*len(ix.lines)+8*len(ix.spans))
	b = append(b, magic...)
	b = binary.AppendUvarint(b, ix.textAddr)
	b = binary.AppendUvarint(b, uint64(len(ix.strs)))
	for _, s := range ix.strs {
		b = binary.AppendUvarint(b, uint64(len(s)))
		b = append(b, s...)
	}
	b = binary.AppendUvarint(b, uint64(len(ix.funcs)))
	var prevLow uint64
	for i, f := range ix.funcs {
		b = binary.AppendUvarint(b, uint64(f.name))
		b = binary.AppendUvarint(b, uint64(f.callFile))
		b = binary.AppendUvarint(b, uint64(f.callLine))
		b = binary.AppendUvarint(b, uint64(f.end)-uint64(i)-1)
		b = binary.AppendUvarint(b, uint64(f.span1-f.span0))
		for _, s := range ix.spans[f.span0:f.span1] {
			b = binary.AppendVarint(b, int64(s.low-prevLow)) // a wrapped difference round-trips through int64
			b = binary.AppendUvarint(b, s.high-s.low)
			prevLow = s.low
		}
	}
	b = binary.AppendUvarint(b, uint64(len(ix.lines)))
	var prev uint64
	for _, r := range ix.lines {
		b = binary.AppendUvarint(b, r.addr-prev)
		b = binary.AppendUvarint(b, uint64(r.file))
		b = binary.AppendUvarint(b, uint64(r.line))
		prev = r.addr
	}
	b = binary.AppendUvarint(b, uint64(len(ix.syms)))
	prev = 0
	for _, s := range ix.syms {
		b = binary.AppendUvarint(b, s.addr-prev)
		b = binary.AppendUvarint(b, s.size)
		b = binary.AppendUvarint(b, uint64(s.name))
		prev = s.addr
	}
	return b
}

// errCorrupt is returned for data that is not a valid encoded index.
var errCorrupt = errors.New("dsym: corrupt symbol index")

// decoder reads varints, failing once on the first problem.
type decoder struct {
	b   []byte
	err error
}

func (d *decoder) fail(what string) {
	if d.err == nil {
		d.err = fmt.Errorf("%w: %s", errCorrupt, what)
	}
}

func (d *decoder) uvarint(what string) uint64 {
	if d.err != nil {
		return 0
	}
	v, n := binary.Uvarint(d.b)
	if n <= 0 {
		d.fail(what)
		return 0
	}
	d.b = d.b[n:]
	return v
}

func (d *decoder) varint(what string) int64 {
	if d.err != nil {
		return 0
	}
	v, n := binary.Varint(d.b)
	if n <= 0 {
		d.fail(what)
		return 0
	}
	d.b = d.b[n:]
	return v
}

// count reads a count of items each at least minBytes long, refusing one
// the remaining data cannot hold, so no allocation is sized by an
// unchecked length.
func (d *decoder) count(what string, minBytes int) int {
	n := d.uvarint(what)
	if d.err == nil && n > uint64(len(d.b)/minBytes) {
		d.fail(what + " exceeds the data")
		return 0
	}
	return int(n) // bounded by len(d.b) above
}

// u32 reads a varint that must be below limit.
func (d *decoder) u32(what string, limit uint64) uint32 {
	v := d.uvarint(what)
	if d.err == nil && (v >= limit || v > math.MaxUint32) {
		d.fail(what + " out of range")
		return 0
	}
	return uint32(v) // bounded above
}

// Decode reads an index Encode wrote. It checks every count, index and
// nesting, so Lookup on a decoded index cannot go out of range.
func Decode(data []byte) (*Index, error) {
	if len(data) < len(magic) || string(data[:len(magic)]) != magic {
		return nil, fmt.Errorf("%w: not a version 1 symbol index", errCorrupt)
	}
	d := &decoder{b: data[len(magic):]}
	ix := &Index{textAddr: d.uvarint("text address")}

	nStrs := d.count("string count", 1)
	ix.strs = make([]string, 0, nStrs)
	for range nStrs {
		n := d.uvarint("string length")
		if d.err == nil && n > uint64(len(d.b)) {
			d.fail("string length exceeds the data")
		}
		if d.err != nil {
			return nil, d.err
		}
		ix.strs = append(ix.strs, string(d.b[:n]))
		d.b = d.b[n:]
	}
	strLimit := uint64(len(ix.strs))

	nFuncs := d.count("function count", 5)
	ix.funcs = make([]function, 0, nFuncs)
	// open holds the ends of the functions the next one is nested in.
	var open []uint64
	var prevLow uint64
	for i := range nFuncs {
		f := function{
			name:     d.u32("function name", strLimit),
			callFile: d.u32("call file", strLimit+1),
			callLine: d.u32("call line", math.MaxUint32+1),
		}
		// The descendant count is checked before it is added, so a huge one
		// cannot wrap end around to a value at or below i, which would
		// stop index and Lookup from moving forward.
		desc := d.uvarint("descendants")
		if d.err == nil && desc >= uint64(nFuncs-i) {
			d.fail("function nesting")
		}
		end := uint64(i) + 1 + desc
		for len(open) > 0 && open[len(open)-1] <= uint64(i) {
			open = open[:len(open)-1]
		}
		if d.err == nil && len(open) > 0 && end > open[len(open)-1] {
			d.fail("function nesting")
		}
		open = append(open, end)
		nSpans := d.count("span count", 2)
		f.end = uint32(end) // end <= nFuncs, which fits the data
		f.span0 = uint32(len(ix.spans))
		for range nSpans {
			delta := d.varint("span start")
			size := d.uvarint("span size")
			low := prevLow + uint64(delta) // wraps as Encode's subtraction did
			if d.err == nil && (delta < 0 && low > prevLow || delta > 0 && low < prevLow || low+size < low) {
				d.fail("span out of range")
			}
			ix.spans = append(ix.spans, span{low, low + size})
			prevLow = low
		}
		f.span1 = uint32(len(ix.spans))
		if d.err != nil {
			return nil, d.err
		}
		ix.funcs = append(ix.funcs, f)
	}

	nLines := d.count("line count", 3)
	ix.lines = make([]lineRow, 0, nLines)
	var addr uint64
	for range nLines {
		next := addr + d.uvarint("line address")
		if d.err == nil && next < addr {
			d.fail("line address overflows")
		}
		addr = next
		ix.lines = append(ix.lines, lineRow{addr: addr, file: d.u32("line file", strLimit+1), line: d.u32("line", math.MaxUint32+1)})
	}

	nSyms := d.count("symbol count", 3)
	ix.syms = make([]symbol, 0, nSyms)
	addr = 0
	for range nSyms {
		next := addr + d.uvarint("symbol address")
		size := d.uvarint("symbol size")
		if d.err == nil && (next < addr || next+size < next) {
			d.fail("symbol address overflows")
		}
		addr = next
		ix.syms = append(ix.syms, symbol{addr: addr, size: size, name: d.u32("symbol name", strLimit)})
	}
	if d.err == nil && len(d.b) != 0 {
		d.fail("trailing data")
	}
	if d.err != nil {
		return nil, d.err
	}
	ix.index()
	return ix, nil
}
