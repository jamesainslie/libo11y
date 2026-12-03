package dsym

import (
	"context"
	"debug/dwarf"
	"errors"
	"testing"
)

// sharedRanges builds DWARF 4 of one unit with dies subprograms, all of
// whose DW_AT_ranges name one list of n ranges, each 8 bytes long and
// starting at 0x1000.
func sharedRanges(t *testing.T, dies, n int) *dwarf.Data {
	t.Helper()
	return rangesAt(t, dies, n, 0)
}

// rangesAt is sharedRanges with every DW_AT_ranges at offset off.
func rangesAt(t *testing.T, dies, n int, off uint32) *dwarf.Data {
	t.Helper()
	abbrev := []byte{
		1, 0x11, 1, 0, 0, // compile_unit, children, no attributes
		2, 0x2e, 0, 0x55, 0x17, 0, 0, // subprogram, DW_AT_ranges sec_offset
		0,
	}
	var body []byte
	body = append(body, 1)
	for range dies {
		body = le.AppendUint32(append(body, 2), off)
	}
	body = append(body, 0)
	info := le.AppendUint32(nil, uint32(2+4+1+len(body)))
	info = le.AppendUint16(info, 4)
	info = le.AppendUint32(info, 0)
	info = append(info, 8)
	info = append(info, body...)
	var ranges []byte
	for i := range n {
		ranges = le.AppendUint64(ranges, uint64(0x1000+16*i))
		ranges = le.AppendUint64(ranges, uint64(0x1000+16*i+8))
	}
	ranges = append(ranges, make([]byte, 16)...)
	d, err := dwarf.New(abbrev, nil, nil, info, nil, nil, ranges, nil)
	if err != nil {
		t.Fatal(err)
	}
	return d
}

// TestBuildChargesEachRangeListItReads checks the builder charges every
// range list it expands to its limit as it reads it, kept or not, so
// DIEs that all name one long list stop the build once the ranges read
// pass the limit, not thousands of DIEs later.
func TestBuildChargesEachRangeListItReads(t *testing.T) {
	const dies, n = 1000, 1000
	limit := int64(4 * n * spanSize)
	for name, base := range map[string]uint64{
		"ranges kept":     0,
		"ranges left out": 1 << 40, // every range is below __TEXT
	} {
		t.Run(name, func(t *testing.T) {
			b := &builder{
				ctx: context.Background(), limit: limit, d: sharedRanges(t, dies, n), base: base,
				strIdx: map[string]uint32{}, names: map[dwarf.Offset]string{},
				programs: map[int64][]*dwarf.LineFile{},
			}
			if err := b.walk(); !errors.Is(err, ErrTooLarge) {
				t.Fatalf("err %v after holding %d bytes, want ErrTooLarge", err, b.held)
			}
			if most := limit + n*spanSize + fnSize; b.held > most {
				t.Fatalf("held %d bytes, more than the limit and one list (%d)", b.held, most)
			}
		})
	}
}

// TestBuildStopsBetweenRangeLists checks the builder sees its context
// end between one range list and the next.
func TestBuildStopsBetweenRangeLists(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	b := &builder{
		ctx: ctx, d: sharedRanges(t, 10, 10),
		strIdx: map[string]uint32{}, names: map[dwarf.Offset]string{},
		programs: map[int64][]*dwarf.LineFile{},
	}
	r := b.d.Reader()
	_, _ = r.Next() // the unit
	e, _ := r.Next()
	cancel()
	if _, err := b.spans(e); !errors.Is(err, context.Canceled) {
		t.Fatalf("err %v", err)
	}
}

// TestBuildRefusesARangeListItCannotRead checks a range list debug/dwarf
// cannot read fails the build rather than being skipped: reading it may
// have cost a whole section, and many DIEs can name it.
func TestBuildRefusesARangeListItCannotRead(t *testing.T) {
	b := &builder{
		ctx: context.Background(), d: rangesAt(t, 3, 4, 1<<20),
		strIdx: map[string]uint32{}, names: map[dwarf.Offset]string{},
		programs: map[int64][]*dwarf.LineFile{},
	}
	err := b.walk()
	if err == nil || errors.Is(err, ErrTooLarge) {
		t.Fatalf("err %v, want a range list error", err)
	}
}
