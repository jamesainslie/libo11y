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
// section named name: its 16-byte name field in the load commands, and
// its data.
func patchSection(t *testing.T, name string, fn func(nameField, data []byte)) []byte {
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
	fn(raw[i:i+16], raw[s.Offset:uint64(s.Offset)+s.Size])
	return raw
}

// TestBuildRefusesCompressedSections checks Build refuses zlib-compressed
// debug sections before reading any, because debug/macho would inflate
// one to the length it declares whatever the upload's size. Apple's
// toolchains never write them.
func TestBuildRefusesCompressedSections(t *testing.T) {
	renamed := patchSection(t, "__debug_str", func(name, _ []byte) {
		copy(name, "__zdebug_str\x00\x00\x00\x00")
	})
	zlib := patchSection(t, "__debug_info", func(_, data []byte) {
		copy(data, "ZLIB")
		binary.BigEndian.PutUint64(data[4:], 2<<30) // claims 2 GiB
	})
	for name, raw := range map[string][]byte{"__zdebug name": renamed, "ZLIB header": zlib} {
		t.Run(name, func(t *testing.T) {
			_, err := Build(context.Background(), raw)
			if !errors.Is(err, ErrCompressed) {
				t.Fatalf("err %v, want ErrCompressed", err)
			}
		})
	}
}

func TestBuildStopsWhenItsContextEnds(t *testing.T) {
	slices, err := Slices(readFixture(t, "crash-arm64.dwarf"))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := Build(ctx, slices[0].Data); !errors.Is(err, context.Canceled) {
		t.Fatalf("err %v, want context.Canceled", err)
	}
}
