package o11yrum

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"sync"
	"time"

	"github.com/klauspost/compress/gzip"
)

// Compression runs on every exported batch and every compressed request,
// so its writers and readers are pooled: a fresh gzip writer allocates
// about 800 KiB of window and tables, and a reader about 40 KiB. The
// klauspost implementation writes and reads the same gzip format as
// compress/gzip, several times faster. It refuses a header with reserved
// flag bits set, which compress/gzip accepts; no OTLP client sets them.

// gzipPool hands out gzip writers of one compression level.
type gzipPool struct {
	level int
	pool  sync.Pool
}

var (
	// sinkGzip compresses batches for the collector, usually the node's
	// own, so it favours speed over size.
	sinkGzip = &gzipPool{level: gzip.BestSpeed}
	// storeGzip compresses objects kept in the object store, such as
	// replay segments, so it favours size.
	storeGzip = &gzipPool{level: gzip.DefaultCompression}
	// gzipReaders holds pooledReaders between requests.
	gzipReaders sync.Pool
)

// noTimestamp is the gzip header's "no modification time". klauspost
// writes the zero time.Time as a date in 2042; compress/gzip writes 0.
var noTimestamp = time.Unix(0, 0)

// compress returns b gzipped at the pool's level.
func (p *gzipPool) compress(b []byte) ([]byte, error) {
	var buf bytes.Buffer
	buf.Grow(len(b)/3 + 64)
	zw, _ := p.pool.Get().(*gzip.Writer)
	if zw == nil {
		var err error
		if zw, err = gzip.NewWriterLevel(&buf, p.level); err != nil {
			return nil, err
		}
	} else {
		zw.Reset(&buf)
	}
	defer func() {
		// The pooled writer must not keep this call's output alive.
		zw.Reset(io.Discard)
		p.pool.Put(zw)
	}()
	zw.ModTime = noTimestamp // Reset clears the header, so set it each time
	if _, err := zw.Write(b); err != nil {
		return nil, err
	}
	if err := zw.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// gzipBytes compresses b for the object store.
func gzipBytes(b []byte) ([]byte, error) {
	return storeGzip.compress(b)
}

// maxDeflateRatio bounds how much deflate can expand: about 1032 output
// bytes per input byte. An honest stream never inflates past it.
const maxDeflateRatio = 1032

// inflatedSizeHint guesses how large raw inflates: the size its gzip
// trailer records (ISIZE, the last four bytes). The client writes the
// trailer, so the hint is bounded twice: by maxInflated+1, and by what
// len(raw) bytes of deflate could honestly produce, so a tiny body that
// lies cannot make the gateway reserve the whole cap. A lie that passes
// both bounds still fails the trailer's checksum when the body is read.
func inflatedSizeHint(raw []byte, maxInflated int64) int {
	if len(raw) < 18 { // a gzip header and trailer alone take 18 bytes
		return 0
	}
	isize := int64(binary.LittleEndian.Uint32(raw[len(raw)-4:]))
	return int(min(isize, maxInflated+1, int64(len(raw))*maxDeflateRatio))
}

// pooledReader is a gzip reader with the source it reads from, so the
// source can be cleared before the reader goes back to the pool.
type pooledReader struct {
	zr  *gzip.Reader
	src bytes.Reader
}

// gunzip inflates raw, refusing more than maxInflated bytes of output.
func gunzip(raw []byte, maxInflated int64) ([]byte, error) {
	pr, _ := gzipReaders.Get().(*pooledReader)
	if pr == nil {
		pr = &pooledReader{}
	}
	pr.src.Reset(raw)
	var err error
	if pr.zr == nil {
		pr.zr, err = gzip.NewReader(&pr.src)
	} else {
		err = pr.zr.Reset(&pr.src)
	}
	if err != nil {
		// A reader whose header failed to parse is dropped, never pooled.
		return nil, fmt.Errorf("%w: %w", errDecode, err)
	}
	defer func() {
		// The pooled reader must not keep this request's body alive.
		pr.src.Reset(nil)
		gzipReaders.Put(pr)
	}()
	var out bytes.Buffer
	out.Grow(inflatedSizeHint(raw, maxInflated) + bytes.MinRead)
	if _, err := out.ReadFrom(io.LimitReader(pr.zr, maxInflated+1)); err != nil {
		return nil, fmt.Errorf("%w: %w", errDecode, err)
	}
	if int64(out.Len()) > maxInflated {
		return nil, errDecompressedTooLarge
	}
	return out.Bytes(), nil
}
