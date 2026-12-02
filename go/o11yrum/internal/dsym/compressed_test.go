package dsym

import (
	"bytes"
	"context"
	"debug/macho"
	"encoding/binary"
	"errors"
	"testing"
)

// patchSection returns a copy of the thin fixture with fn applied to the
// section named name: its 80-byte section_64 header in the load commands
// (the name is the first 16 bytes), and its data.
func patchSection(t *testing.T, name string, fn func(header, data []byte)) []byte {
	t.Helper()
	raw := bytes.Clone(readFixture(t, "crash-arm64.dwarf"))
	f, err := macho.NewFile(bytes.NewReader(raw))
	if err != nil {
		t.Fatal(err)
	}
	s := f.Section(name)
	if s == nil {
		t.Fatalf("no section %s", name)
	}
	i := bytes.Index(raw, append([]byte(name), make([]byte, 16-len(name))...))
	if i < 0 {
		t.Fatalf("no name field for %s", name)
	}
	fn(raw[i:i+80], raw[s.Offset:uint64(s.Offset)+s.Size])
	return raw
}

// The section_64 fields patchSection's header holds, after the 16-byte
// section and segment names.
const (
	sectSizeAt   = 40 // uint64
	sectOffsetAt = 48 // uint32
)

// TestBuildRefusesCompressedSections checks Build refuses zlib-compressed
// debug sections before reading any, because debug/macho would inflate
// one to the length it declares whatever the upload's size. Apple's
// toolchains never write them.
func TestBuildRefusesCompressedSections(t *testing.T) {
	renamed := patchSection(t, "__debug_str", func(h, _ []byte) {
		copy(h, "__zdebug_str\x00\x00\x00\x00")
	})
	zlib := patchSection(t, "__debug_info", func(_, data []byte) {
		copy(data, "ZLIB")
		binary.BigEndian.PutUint64(data[4:], 2<<30) // claims 2 GiB
	})
	for name, raw := range map[string][]byte{"__zdebug name": renamed, "ZLIB header": zlib} {
		t.Run(name, func(t *testing.T) {
			_, err := Build(context.Background(), raw, 0)
			if !errors.Is(err, ErrCompressed) {
				t.Fatalf("err %v, want ErrCompressed", err)
			}
		})
	}
}

// TestBuildRefusesSectionsThatCouldBeReadTwice checks Build refuses debug
// sections debug/macho would copy more than once, or past the file:
// two with one name, two over the same bytes, or one past the end. A
// slice of many such headers would otherwise cost its size many times.
func TestBuildRefusesSectionsThatCouldBeReadTwice(t *testing.T) {
	info := func() (off uint32) {
		f, err := macho.NewFile(bytes.NewReader(readFixture(t, "crash-arm64.dwarf")))
		if err != nil {
			t.Fatal(err)
		}
		return f.Section("__debug_info").Offset
	}()
	cases := map[string][]byte{
		"a name twice": patchSection(t, "__debug_line", func(h, _ []byte) {
			copy(h, "__debug_info\x00\x00\x00\x00")
		}),
		"overlapping": patchSection(t, "__debug_str", func(h, _ []byte) {
			binary.LittleEndian.PutUint32(h[sectOffsetAt:], info)
		}),
		"past the end": patchSection(t, "__debug_str", func(h, _ []byte) {
			binary.LittleEndian.PutUint64(h[sectSizeAt:], 1<<40)
		}),
	}
	for name, raw := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := Build(context.Background(), raw, 0); !errors.Is(err, ErrBadSections) {
				t.Fatalf("err %v, want ErrBadSections", err)
			}
		})
	}
}

// TestBuildStopsAtItsSizeLimit checks Build refuses an index larger than
// its limit, while it builds or once it has.
func TestBuildStopsAtItsSizeLimit(t *testing.T) {
	slices, err := Slices(readFixture(t, "crash-arm64.dwarf"))
	if err != nil {
		t.Fatal(err)
	}
	full, err := Build(context.Background(), slices[0].Data, 0)
	if err != nil {
		t.Fatal(err)
	}
	for _, limit := range []int64{full.Size() / 4, full.Size() - 1} {
		if _, err := Build(context.Background(), slices[0].Data, limit); !errors.Is(err, ErrTooLarge) {
			t.Fatalf("limit %d of %d: err %v, want ErrTooLarge", limit, full.Size(), err)
		}
	}
	if _, err := Build(context.Background(), slices[0].Data, full.Size()); err != nil {
		t.Fatalf("a limit the index fits: %v", err)
	}
}

func TestBuildStopsWhenItsContextEnds(t *testing.T) {
	slices, err := Slices(readFixture(t, "crash-arm64.dwarf"))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := Build(ctx, slices[0].Data, 0); !errors.Is(err, context.Canceled) {
		t.Fatalf("err %v, want context.Canceled", err)
	}
}

// fatOf builds a universal file whose members all point at one copy of
// thin, each with its own CPU subtype.
func fatOf(t *testing.T, thin []byte, members int) []byte {
	t.Helper()
	const align = 14 // 16 KiB
	off := uint32(1 << align)
	var b bytes.Buffer
	_ = binary.Write(&b, binary.BigEndian, []uint32{0xcafebabe, uint32(members)})
	for i := range members {
		_ = binary.Write(&b, binary.BigEndian, []uint32{uint32(macho.CpuArm64), uint32(i), off, uint32(len(thin)), align})
	}
	out := make([]byte, int(off)+len(thin))
	copy(out, b.Bytes())
	copy(out[off:], thin)
	return out
}

// TestSlicesRefusesOverlappingOrManyMembers checks a universal file whose
// members share bytes, or that has more members than any real dSYM, is
// refused: each member would be indexed and stored on its own.
func TestSlicesRefusesOverlappingOrManyMembers(t *testing.T) {
	thin := readFixture(t, "crash-arm64.dwarf")
	if _, err := Slices(fatOf(t, thin, 1)); err != nil {
		t.Fatalf("one member: %v", err)
	}
	for _, n := range []int{2, maxSlices + 1} {
		if _, err := Slices(fatOf(t, thin, n)); !errors.Is(err, ErrNotMachO) {
			t.Fatalf("%d members over one copy: err %v", n, err)
		}
	}
}
