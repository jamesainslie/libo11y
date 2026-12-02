package dsym

import (
	"context"
	"testing"
)

// fuzzSeeds adds the fixtures and a few truncated Mach-O headers.
func fuzzSeeds(f *testing.F, thin bool) {
	f.Helper()
	for _, name := range []string{"crash-arm64.dwarf", "crash-x86_64.dwarf", "crash-universal.dwarf"} {
		raw := readFixture(f, name)
		if !thin {
			f.Add(raw)
			continue
		}
		slices, err := Slices(raw)
		if err != nil {
			f.Fatal(err)
		}
		for _, s := range slices {
			f.Add(s.Data)
		}
	}
	f.Add([]byte("\xca\xfe\xba\xbe\x00\x00\x00\x01"))
	f.Add([]byte("\xcf\xfa\xed\xfe"))
}

// FuzzSlices checks Slices never panics on any input, and that the slices
// it returns, which never overlap, fit in the input together. CI runs the
// seed corpus only.
func FuzzSlices(f *testing.F) {
	fuzzSeeds(f, false)
	f.Fuzz(func(t *testing.T, data []byte) {
		slices, err := Slices(data)
		if err != nil {
			return
		}
		total := 0
		for _, s := range slices {
			total += len(s.Data)
		}
		if total > len(data) {
			t.Fatalf("slices of %d bytes in all from %d", total, len(data))
		}
	})
}

// FuzzBuild checks Build never panics or hangs on any input, and that an
// index it builds encodes to bytes Decode reads back. CI runs the seed
// corpus only.
func FuzzBuild(f *testing.F) {
	fuzzSeeds(f, true)
	f.Fuzz(func(t *testing.T, data []byte) {
		ix, err := Build(context.Background(), data, 64<<20)
		if err != nil {
			return
		}
		_ = ix.Lookup(0x1500)
		if _, err := Decode(ix.Encode()); err != nil {
			t.Fatalf("a built index does not decode: %v", err)
		}
	})
}
