package o11yrum

import (
	"bytes"
	stdgzip "compress/gzip"
	"errors"
	"io"
	"math/rand/v2"
	"sync"
	"testing"
)

// payloads returns bodies from empty to a few MiB, some compressible and
// some not.
func payloads() [][]byte {
	rng := rand.New(rand.NewPCG(1, 2))
	random := make([]byte, 256<<10)
	for i := range random {
		random[i] = byte(rng.Uint32())
	}
	return [][]byte{
		{},
		[]byte("x"),
		bytes.Repeat([]byte(`{"key":"service.name","value":{"stringValue":"shop-web"}},`), 1000),
		random,
		bytes.Repeat([]byte("otlp "), 1<<20),
	}
}

// TestGzipPoolsRoundTrip checks both pools produce standard gzip that the
// standard library and gunzip both read back, from many goroutines at once
// so the race detector sees the pools shared.
func TestGzipPoolsRoundTrip(t *testing.T) {
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			for _, p := range []*gzipPool{sinkGzip, storeGzip} {
				for _, want := range payloads() {
					gz, err := p.compress(want)
					if err != nil {
						t.Errorf("level %d: compress: %v", p.level, err)
						return
					}
					zr, err := stdgzip.NewReader(bytes.NewReader(gz))
					if err != nil {
						t.Errorf("level %d: compress made no gzip stream: %v", p.level, err)
						return
					}
					if got, err := io.ReadAll(zr); err != nil || !bytes.Equal(got, want) {
						t.Errorf("level %d: the standard library read back %d bytes (%v), want %d", p.level, len(got), err, len(want))
					}
					if got, err := gunzip(gz, int64(len(want))); err != nil || !bytes.Equal(got, want) {
						t.Errorf("level %d: gunzip read back %d bytes (%v), want %d", p.level, len(got), err, len(want))
					}
				}
			}
		})
	}
	wg.Wait()
}

// TestSinkGzipFavoursSpeed checks the sink compresses at BestSpeed and
// stored objects at the default level, which is smaller.
func TestSinkGzipFavoursSpeed(t *testing.T) {
	body := bytes.Repeat([]byte(`{"key":"o11y.rum.view.name","value":{"stringValue":"/products/$id"}},{"key":"n","value":{"intValue":"42"}}`), 4000)
	fast, err := sinkGzip.compress(body)
	if err != nil {
		t.Fatal(err)
	}
	small, err := storeGzip.compress(body)
	if err != nil {
		t.Fatal(err)
	}
	if len(small) >= len(fast) {
		t.Errorf("the store level made %d bytes, the sink level %d: the store must compress harder", len(small), len(fast))
	}
}

// TestGunzipRecoversFromBadInput checks a pooled reader that met a broken
// stream does not poison the next request.
func TestGunzipRecoversFromBadInput(t *testing.T) {
	good, err := sinkGzip.compress([]byte("hello"))
	if err != nil {
		t.Fatal(err)
	}
	truncated := good[:len(good)-6]
	for range 4 {
		if _, err := gunzip([]byte("not gzip"), 1<<20); !errors.Is(err, errDecode) {
			t.Fatalf("garbage: err %v, want errDecode", err)
		}
		if _, err := gunzip(truncated, 1<<20); !errors.Is(err, errDecode) {
			t.Fatalf("truncated: err %v, want errDecode", err)
		}
		if got, err := gunzip(good, 1<<20); err != nil || string(got) != "hello" {
			t.Fatalf("after bad input: %q, %v", got, err)
		}
	}
}

// TestGunzipCapsOutput checks the cap holds exactly at the boundary.
func TestGunzipCapsOutput(t *testing.T) {
	body := bytes.Repeat([]byte("a"), 1000)
	gz, err := sinkGzip.compress(body)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := gunzip(gz, 1000); err != nil {
		t.Errorf("at the cap: %v", err)
	}
	if _, err := gunzip(gz, 999); !errors.Is(err, errDecompressedTooLarge) {
		t.Errorf("one byte over the cap: err %v", err)
	}
}

// TestReadRawUsesSizeHint checks a body is read whole and capped the same
// way whatever length it declares.
func TestReadRawUsesSizeHint(t *testing.T) {
	body := bytes.Repeat([]byte("b"), 5000)
	for _, hint := range []int64{-1, 0, 10, 4000, 5000, 8000} {
		got, _, err := readRaw(bytes.NewReader(body), "", 8000, hint)
		if err != nil || !bytes.Equal(got, body) {
			t.Errorf("hint %d: read %d bytes, %v", hint, len(got), err)
		}
	}
	if _, _, err := readRaw(bytes.NewReader(body), "", 4999, -1); !errors.Is(err, errTooLarge) {
		t.Errorf("an undeclared body over the cap: err %v", err)
	}
}

// failingReader fails the test if anything reads it.
type failingReader struct{ t *testing.T }

func (f failingReader) Read([]byte) (int, error) {
	f.t.Error("the body was read")
	return 0, io.EOF
}

// TestReadRawRefusesDeclaredOversize checks a declared length over the
// cap is refused before a byte is read.
func TestReadRawRefusesDeclaredOversize(t *testing.T) {
	if _, _, err := readRaw(failingReader{t}, "", 8000, 8001); !errors.Is(err, errTooLarge) {
		t.Errorf("err %v, want errTooLarge", err)
	}
}

// TestReadRawPresizeIsBounded checks a client that declares a large body
// and sends a small one makes the gateway reserve at most maxBodyPresize.
func TestReadRawPresizeIsBounded(t *testing.T) {
	got, _, err := readRaw(bytes.NewReader([]byte("tiny")), "", 1<<20, 1<<20)
	if err != nil {
		t.Fatal(err)
	}
	// The allocator rounds up to a size class, so allow twice the presize;
	// the point is never reserving the declared 1 MiB.
	if c := cap(got); c > 2*(maxBodyPresize+bytes.MinRead) {
		t.Errorf("reserved %d bytes for a 4-byte body that declared 1 MiB", c)
	}
}

// TestInflatedSizeHint checks the hint reads the trailer and is bounded by
// the cap and by what the body could honestly inflate to.
func TestInflatedSizeHint(t *testing.T) {
	body := bytes.Repeat([]byte("z"), 70000)
	gz, err := sinkGzip.compress(body)
	if err != nil {
		t.Fatal(err)
	}
	if got := inflatedSizeHint(gz, 1<<20); got != 70000 {
		t.Errorf("hint %d, want the trailer's 70000", got)
	}
	if got := inflatedSizeHint(gz, 1000); got != 1001 {
		t.Errorf("hint %d, want the cap plus one", got)
	}
	// A tiny body claiming 4 GiB gets at most what deflate could produce
	// from it, not the cap.
	tiny, err := sinkGzip.compress([]byte("x"))
	if err != nil {
		t.Fatal(err)
	}
	lying := append(bytes.Clone(tiny[:len(tiny)-4]), 0xff, 0xff, 0xff, 0xff)
	if got, limit := inflatedSizeHint(lying, 5<<20), len(lying)*maxDeflateRatio; got > limit {
		t.Errorf("a %d-byte body claiming 4 GiB got hint %d, over %d", len(lying), got, limit)
	}
	if got := inflatedSizeHint([]byte("short"), 1<<20); got != 0 {
		t.Errorf("a short body gave hint %d", got)
	}
	// The trailer is also checked against the data, so a lie never yields
	// a body: it costs the liar an error.
	if _, err := gunzip(lying, 5<<20); !errors.Is(err, errDecode) {
		t.Errorf("a trailer that disagrees with the data must fail its checksum: %v", err)
	}
}

// TestGzipHeader checks both pools write "no modification time", as
// compress/gzip does, and the sink's stream says it was compressed for
// speed (XFL 4).
func TestGzipHeader(t *testing.T) {
	for _, p := range []*gzipPool{sinkGzip, storeGzip} {
		for range 3 { // fresh and pooled writers alike
			gz, err := p.compress([]byte("header"))
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(gz[4:8], []byte{0, 0, 0, 0}) {
				t.Errorf("level %d: MTIME %x, want 0", p.level, gz[4:8])
			}
		}
	}
	gz, err := sinkGzip.compress([]byte("header"))
	if err != nil {
		t.Fatal(err)
	}
	if gz[8] != 4 {
		t.Errorf("the sink's XFL is %d, want 4 (fastest)", gz[8])
	}
}

// TestGzipPoolsNoAliasing keeps many outputs while the pools are reused,
// then checks every one, so an output that shares memory with a pooled
// writer or reader would show as corruption.
func TestGzipPoolsNoAliasing(t *testing.T) {
	type kept struct{ gz, plain, inflated []byte }
	var all []kept
	for i := range 200 {
		plain := bytes.Repeat([]byte{byte('a' + i%26)}, 100+i*37)
		gz, err := sinkGzip.compress(plain)
		if err != nil {
			t.Fatal(err)
		}
		inflated, err := gunzip(gz, 1<<20)
		if err != nil {
			t.Fatal(err)
		}
		all = append(all, kept{gz, plain, inflated})
	}
	for i, k := range all {
		if !bytes.Equal(k.inflated, k.plain) {
			t.Fatalf("output %d changed after the pools were reused", i)
		}
		if got, err := gunzip(k.gz, 1<<20); err != nil || !bytes.Equal(got, k.plain) {
			t.Fatalf("compressed output %d changed after the pools were reused", i)
		}
	}
}
