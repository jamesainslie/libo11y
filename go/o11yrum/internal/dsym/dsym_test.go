package dsym

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"os"
	"reflect"
	"testing"
	"time"
)

// The fixture, built by ../../testdata/dsym/generate.sh. Both slices put
// __TEXT at 0x100000000, so an address there is 0x100000000 + offset.
const (
	fixtureDir   = "../../testdata/dsym/"
	uuidArm64    = "BE4B73DF-86B0-3BC2-802F-18DEA11AE090"
	uuidX8664    = "B6193D59-F3F2-34A4-89A6-A658C03C4C14"
	fixtureText  = 0x100000000
	fixtureCFile = "crash.c"
)

func readFixture(t testing.TB, name string) []byte {
	t.Helper()
	b, err := os.ReadFile(fixtureDir + name)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func buildFixture(t testing.TB, name string) *Index {
	t.Helper()
	slices, err := Slices(readFixture(t, name))
	if err != nil {
		t.Fatal(err)
	}
	if len(slices) != 1 {
		t.Fatalf("%d slices", len(slices))
	}
	ix, err := Build(context.Background(), slices[0].Data, 0)
	if err != nil {
		t.Fatal(err)
	}
	return ix
}

func TestSlices(t *testing.T) {
	for name, want := range map[string][]struct{ uuid, arch string }{
		"crash-arm64.dwarf":     {{uuidArm64, "arm64"}},
		"crash-x86_64.dwarf":    {{uuidX8664, "x86_64"}},
		"crash-universal.dwarf": {{uuidX8664, "x86_64"}, {uuidArm64, "arm64"}}, // llvm-lipo orders members by alignment
	} {
		t.Run(name, func(t *testing.T) {
			raw := readFixture(t, name)
			slices, err := Slices(raw)
			if err != nil {
				t.Fatal(err)
			}
			var got []struct{ uuid, arch string }
			for _, s := range slices {
				if !s.HasUUID || !s.HasDWARF {
					t.Errorf("%s: uuid %v, dwarf %v", s.Arch, s.HasUUID, s.HasDWARF)
				}
				got = append(got, struct{ uuid, arch string }{FormatUUID(s.UUID), s.Arch})
			}
			if !reflect.DeepEqual(got, want) {
				t.Fatalf("got %v, want %v", got, want)
			}
		})
	}
}

// TestUniversalSlicesAreTheThinFiles checks a universal file's slices
// are the bytes of the thin files it was made from.
func TestUniversalSlicesAreTheThinFiles(t *testing.T) {
	slices, err := Slices(readFixture(t, "crash-universal.dwarf"))
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range slices {
		thin := readFixture(t, "crash-"+s.Arch+".dwarf")
		if !bytes.Equal(s.Data, thin) {
			t.Errorf("%s: slice of %d bytes differs from the %d byte thin file", s.Arch, len(s.Data), len(thin))
		}
	}
}

func TestSlicesRefusesOtherFiles(t *testing.T) {
	for name, data := range map[string][]byte{
		"empty":     nil,
		"text":      []byte("not a Mach-O file at all"),
		"elf":       append([]byte("\x7fELF"), make([]byte, 60)...),
		"short fat": {0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 1},
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := Slices(data); !errors.Is(err, ErrNotMachO) {
				t.Fatalf("err %v", err)
			}
		})
	}
}

func TestUUIDForms(t *testing.T) {
	u, ok := ParseUUID(uuidArm64)
	if !ok {
		t.Fatal("refused the canonical form")
	}
	if FormatUUID(u) != uuidArm64 || UUIDKey(u) != "be4b73df86b03bc2802f18dea11ae090" {
		t.Fatalf("%s %s", FormatUUID(u), UUIDKey(u))
	}
	for _, s := range []string{"be4b73df-86b0-3bc2-802f-18dea11ae090", "BE4B73DF86B03BC2802F18DEA11AE090"} {
		if v, ok := ParseUUID(s); !ok || v != u {
			t.Errorf("%s: %v %v", s, v, ok)
		}
	}
	for _, s := range []string{"", "BE4B73DF", "ZZ4B73DF-86B0-3BC2-802F-18DEA11AE090", uuidArm64 + "00"} {
		if _, ok := ParseUUID(s); ok {
			t.Errorf("%q accepted", s)
		}
	}
}

func TestLookup(t *testing.T) {
	fn := func(name string, line int) Frame { return Frame{Function: name, File: fixtureCFile, Line: line} }
	for _, tc := range []struct {
		file   string
		offset uint64
		want   []Frame
	}{
		// The store in scale, inlined into crash_now at line 13.
		{"crash-arm64.dwarf", 0x1500, []Frame{fn("scale", 8), fn("crash_now", 13)}},
		{"crash-arm64.dwarf", 0x14f8, []Frame{fn("scale", 7), fn("crash_now", 13)}},
		{"crash-arm64.dwarf", 0x14ec, []Frame{fn("crash_now", 12)}},
		{"crash-arm64.dwarf", 0x150c, []Frame{fn("crash_now", 15)}},
		{"crash-arm64.dwarf", 0x1530, []Frame{fn("main", 24)}},
		// helper.c has no debug info: only the symbol table names it.
		{"crash-arm64.dwarf", 0x1554, []Frame{{Function: "nodebug_helper"}}},
		// In the Mach-O header: nothing is there.
		{"crash-arm64.dwarf", 0x10, nil},
		{"crash-arm64.dwarf", 1 << 40, nil},
		{"crash-x86_64.dwarf", 0x14f6, []Frame{fn("scale", 8), fn("crash_now", 13)}},
		{"crash-x86_64.dwarf", 0x14f9, []Frame{fn("scale", 8), fn("crash_now", 13)}},
		{"crash-x86_64.dwarf", 0x1504, []Frame{fn("crash_now", 15)}},
		// Padding after crash_now's sequence ends at 0x1506: no subprogram
		// and no line row covers it, so the symbol table names it, and the
		// line lookup does not run on into main's sequence.
		{"crash-x86_64.dwarf", 0x1508, []Frame{{Function: "crash_now"}}},
		{"crash-x86_64.dwarf", 0x1520, []Frame{fn("main", 23)}},
		{"crash-x86_64.dwarf", 0x1545, []Frame{{Function: "nodebug_helper"}}},
	} {
		ix := buildFixture(t, tc.file)
		if got := ix.Lookup(tc.offset); !reflect.DeepEqual(got, tc.want) {
			t.Errorf("%s %#x: got %+v, want %+v", tc.file, tc.offset, got, tc.want)
		}
	}
}

func TestTextAddr(t *testing.T) {
	if got := buildFixture(t, "crash-arm64.dwarf").TextAddr(); got != fixtureText {
		t.Fatalf("__TEXT at %#x", got)
	}
}

// TestEncodeRoundTrip checks a decoded index answers as the built one
// does, and that encoding is deterministic.
func TestEncodeRoundTrip(t *testing.T) {
	for _, file := range []string{"crash-arm64.dwarf", "crash-x86_64.dwarf"} {
		built := buildFixture(t, file)
		enc := built.Encode()
		if again := buildFixture(t, file).Encode(); !bytes.Equal(enc, again) {
			t.Fatalf("%s: two builds encode differently", file)
		}
		dec, err := Decode(enc)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(dec.Encode(), enc) {
			t.Fatalf("%s: a decoded index encodes differently", file)
		}
		for off := uint64(0x1400); off < 0x1600; off++ {
			if a, b := built.Lookup(off), dec.Lookup(off); !reflect.DeepEqual(a, b) {
				t.Fatalf("%s %#x: built %+v, decoded %+v", file, off, a, b)
			}
		}
		if dec.Size() <= int64(len(enc)) {
			t.Errorf("%s: in-memory size %d is less than the %d encoded bytes", file, dec.Size(), len(enc))
		}
		t.Logf("%s: %d byte DWARF file, %d byte index", file, len(readFixture(t, file)), len(enc))
	}
}

func TestDecodeRefusesBadInput(t *testing.T) {
	good := buildFixture(t, "crash-arm64.dwarf").Encode()
	cases := map[string][]byte{
		"empty":        nil,
		"bad magic":    append([]byte("NOTMAGIC"), good[len(magic):]...),
		"truncated":    good[:len(good)/2],
		"trailing":     append(append([]byte(nil), good...), 0),
		"huge count":   append(append([]byte(nil), good[:len(magic)+1]...), 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f),
		"only header":  []byte(magic),
		"wrong format": append([]byte(magic[:len(magic)-1]), magic[len(magic)-1]+1),
	}
	for name, b := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := Decode(b); err == nil {
				t.Fatal("decoded")
			}
		})
	}
	// Every truncation fails cleanly rather than panicking.
	for n := range len(good) {
		if _, err := Decode(good[:n]); err == nil {
			t.Fatalf("a %d byte prefix decoded", n)
		}
	}
}

func TestBuildRefusesNonDWARF(t *testing.T) {
	if _, err := Build(context.Background(), []byte("nope"), 0); err == nil {
		t.Fatal("built an index from text")
	}
}

// wrappingIndex is an encoded index whose one function claims 2^64-1
// descendants, so a decoder that adds before it checks wraps around.
func wrappingIndex() []byte {
	b := []byte(magic)
	b = append(b, 0)    // text address
	b = append(b, 1, 0) // one empty string
	b = append(b, 1)    // one function
	b = append(b, 0, 0, 0)
	b = binary.AppendUvarint(b, ^uint64(0)) // descendants
	b = append(b, 0)                        // no spans
	return append(b, 0, 0)                  // no lines, no symbols
}

func TestDecodeRefusesWrappingNesting(t *testing.T) {
	done := make(chan error, 1)
	go func() {
		_, err := Decode(wrappingIndex())
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("decoded")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Decode did not return")
	}
}

// TestSortRows checks a sequence that ends where its last row starts
// leaves a gap there, and a sequence starting where another ends wins.
func TestSortRows(t *testing.T) {
	end := func(addr uint64) lineRow { return lineRow{addr: addr} }
	row := func(addr uint64, line uint32) lineRow { return lineRow{addr: addr, file: 1, line: line} }
	seqA := compactSequence([]lineRow{row(0x10, 5), row(0x20, 6), end(0x20)})
	seqB := compactSequence([]lineRow{row(0x100, 9), row(0x100, 10), end(0x110)})
	seqC := compactSequence([]lineRow{row(0x110, 11), end(0x120)})
	got := sortRows(append(append(append([]lineRow(nil), seqC...), seqA...), seqB...))
	want := []lineRow{row(0x10, 5), end(0x20), row(0x100, 10), row(0x110, 11), end(0x120)}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v\nwant %+v", got, want)
	}
}

// TestUnnamedInlinedFunction checks an inlined function without a name
// shows as unnamed, not as the symbol of the function it is inlined into.
func TestUnnamedInlinedFunction(t *testing.T) {
	ix := &Index{
		strs:  []string{"outer", "", "a.c"},
		funcs: []function{{name: 0, end: 2, span0: 0, span1: 1}, {name: 1, callFile: 3, callLine: 7, end: 2, span0: 1, span1: 2}},
		spans: []span{{0, 0x100}, {0x10, 0x20}},
		syms:  []symbol{{addr: 0, size: 0x100, name: 0}},
	}
	ix.index()
	want := []Frame{{Function: ""}, {Function: "outer", File: "a.c", Line: 7}}
	if got := ix.Lookup(0x18); !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

// TestLookupBoundsItsWork checks one Lookup reads at most about
// maxLookupSteps functions and spans, however the index is laid out:
// many roots behind one that reaches far, or many inlined functions in
// one, give up rather than read them all.
func TestLookupBoundsItsWork(t *testing.T) {
	const n = maxLookupSteps + 10
	wide := &Index{strs: []string{"f"}}
	wide.funcs = append(wide.funcs, function{span0: 0, span1: 1, end: 1})
	wide.spans = append(wide.spans, span{0, 1 << 30})
	for i := range n {
		wide.funcs = append(wide.funcs, function{span0: uint32(len(wide.spans)), span1: uint32(len(wide.spans) + 1), end: uint32(len(wide.funcs) + 1)})
		wide.spans = append(wide.spans, span{uint64(i + 1), uint64(i + 2)})
	}
	wide.index()
	if got := wide.Lookup(n + 100); got != nil {
		t.Fatalf("many roots: %v", got)
	}
	deep := &Index{strs: []string{"f"}}
	deep.funcs = append(deep.funcs, function{span0: 0, span1: 1, end: n + 2})
	deep.spans = append(deep.spans, span{0, 100})
	for i := range n + 1 {
		deep.funcs = append(deep.funcs, function{span0: uint32(i + 1), span1: uint32(i + 2), end: uint32(i + 2)})
		deep.spans = append(deep.spans, span{0, 1})
	}
	deep.spans[len(deep.spans)-1] = span{50, 51}
	deep.index()
	if got := deep.Lookup(50); len(got) != 1 {
		t.Fatalf("many inlined functions: %d frames", len(got))
	}
}
