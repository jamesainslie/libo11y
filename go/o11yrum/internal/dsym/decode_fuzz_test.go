package dsym

import (
	"bytes"
	"testing"
)

// FuzzDecode checks Decode never panics, a decoded index answers any
// lookup without panicking, and a decoded index encodes to bytes that
// decode to the same encoding. CI runs the seed corpus only.
func FuzzDecode(f *testing.F) {
	for _, name := range []string{"crash-arm64.dwarf", "crash-x86_64.dwarf"} {
		f.Add(buildFixture(f, name).Encode())
	}
	f.Add([]byte(magic))
	f.Add(wrappingIndex())
	f.Add([]byte(magic + "\x00\x00\x00\x00\x00"))
	f.Fuzz(func(t *testing.T, data []byte) {
		ix, err := Decode(data)
		if err != nil {
			return
		}
		for _, off := range []uint64{0, 1, 0x1500, 1 << 32, ^uint64(0)} {
			_ = ix.Lookup(off)
		}
		if ix.Size() <= 0 {
			t.Fatalf("size %d", ix.Size())
		}
		enc := ix.Encode()
		again, err := Decode(enc)
		if err != nil {
			t.Fatalf("a re-encoded index does not decode: %v", err)
		}
		if !bytes.Equal(again.Encode(), enc) {
			t.Fatal("encoding is not stable")
		}
	})
}
