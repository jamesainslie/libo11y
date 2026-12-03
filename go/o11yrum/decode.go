package o11yrum

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"mime"
	"strings"

	"go.opentelemetry.io/collector/pdata/plog"
	"go.opentelemetry.io/collector/pdata/plog/plogotlp"
	"go.opentelemetry.io/collector/pdata/pmetric"
	"go.opentelemetry.io/collector/pdata/pmetric/pmetricotlp"
	"go.opentelemetry.io/collector/pdata/ptrace"
	"go.opentelemetry.io/collector/pdata/ptrace/ptraceotlp"
)

// decoded is one OTLP request body. Only the field of the request's signal
// is set.
type decoded struct {
	json    bool // the request was OTLP/JSON, so the response is too
	size    int  // bytes of the body after decompression
	traces  ptrace.Traces
	logs    plog.Logs
	metrics pmetric.Metrics
}

var (
	errContentType          = errors.New("unsupported content type")
	errEncoding             = errors.New("unsupported content encoding")
	errTooLarge             = errors.New("request body too large")
	errDecompressedTooLarge = errors.New("decompressed body too large")
	errDecode               = errors.New("malformed OTLP payload")
)

// decodeBody reads one OTLP/HTTP request body. The compressed cap is
// enforced while reading, and the decompressed cap while inflating, so a
// gzip bomb stops at maxInflated bytes. The ingest path runs its steps one
// by one, to time each.
func decodeBody(sig Signal, contentType, encoding string, body io.Reader, maxBody, maxInflated int64) (decoded, error) {
	isJSON, err := otlpContentType(contentType)
	if err != nil {
		return decoded{}, err
	}
	raw, err := readCapped(body, encoding, maxBody, maxInflated)
	if err != nil {
		return decoded{}, err
	}
	return unmarshalBatch(sig, isJSON, raw)
}

// otlpContentType reports whether an OTLP/HTTP Content-Type is JSON, or
// errContentType when it is neither JSON nor protobuf.
func otlpContentType(contentType string) (isJSON bool, err error) {
	mt, _, err := mime.ParseMediaType(contentType)
	if err != nil {
		return false, errContentType
	}
	switch mt {
	case "application/json":
		return true, nil
	case "application/x-protobuf", "application/protobuf":
		return false, nil
	}
	return false, errContentType
}

// unmarshalBatch decodes an inflated OTLP request body of signal sig.
func unmarshalBatch(sig Signal, isJSON bool, raw []byte) (decoded, error) {
	d := decoded{json: isJSON, size: len(raw)}
	var err error
	switch sig {
	case SignalTraces:
		req := ptraceotlp.NewExportRequest()
		err = unmarshal(req.UnmarshalJSON, req.UnmarshalProto, isJSON, raw)
		d.traces = req.Traces()
	case SignalLogs:
		req := plogotlp.NewExportRequest()
		err = unmarshal(req.UnmarshalJSON, req.UnmarshalProto, isJSON, raw)
		d.logs = req.Logs()
	case SignalMetrics:
		req := pmetricotlp.NewExportRequest()
		err = unmarshal(req.UnmarshalJSON, req.UnmarshalProto, isJSON, raw)
		d.metrics = req.Metrics()
	default:
		return decoded{}, fmt.Errorf("%w: unknown signal %q", errDecode, sig)
	}
	if err != nil {
		return decoded{}, fmt.Errorf("%w: %w", errDecode, err)
	}
	return d, nil
}

// readCapped reads a request body with an optional gzip encoding. The
// body as sent may hold at most maxBody bytes, and at most maxInflated
// once inflated, so a gzip bomb stops at maxInflated bytes.
func readCapped(body io.Reader, encoding string, maxBody, maxInflated int64) ([]byte, error) {
	raw, inflate, err := readRaw(body, encoding, maxBody, -1)
	if err != nil {
		return nil, err
	}
	return inflateCapped(raw, inflate, maxInflated)
}

// maxBodyPresize bounds how much readRaw reserves from a declared
// Content-Length before any body arrives. The client declares it, so a
// larger body grows the buffer as its bytes actually arrive.
const maxBodyPresize = 64 << 10

// readRaw reads a request body as sent, at most maxBody bytes, and
// reports whether its encoding is gzip. sizeHint is the declared length
// (Content-Length, or -1 when unknown). A declared length over maxBody is
// refused before reading. Otherwise the buffer starts at the declared
// length, up to maxBodyPresize, so a beacon is read without regrowing and
// a client that declares much and sends little reserves little.
func readRaw(body io.Reader, encoding string, maxBody, sizeHint int64) ([]byte, bool, error) {
	var inflate bool
	switch strings.ToLower(strings.TrimSpace(encoding)) {
	case "", "identity":
	case "gzip", "x-gzip":
		inflate = true
	default:
		return nil, false, errEncoding
	}
	if sizeHint > maxBody {
		return nil, false, errTooLarge
	}
	var buf bytes.Buffer
	if sizeHint > 0 {
		// ReadFrom keeps bytes.MinRead free before each read, so the hint
		// plus that much reads the body and its EOF without a regrow.
		buf.Grow(int(min(sizeHint, maxBodyPresize)) + bytes.MinRead)
	}
	if _, err := buf.ReadFrom(io.LimitReader(body, maxBody+1)); err != nil {
		return nil, false, fmt.Errorf("%w: %w", errDecode, err)
	}
	if int64(buf.Len()) > maxBody {
		return nil, false, errTooLarge
	}
	return buf.Bytes(), inflate, nil
}

// inflateCapped gunzips raw when inflate is set, refusing more than
// maxInflated bytes either way.
func inflateCapped(raw []byte, inflate bool, maxInflated int64) ([]byte, error) {
	if inflate {
		return gunzip(raw, maxInflated)
	}
	if int64(len(raw)) > maxInflated {
		return nil, errDecompressedTooLarge
	}
	return raw, nil
}

func unmarshal(fromJSON, fromProto func([]byte) error, isJSON bool, raw []byte) error {
	if isJSON {
		return fromJSON(raw)
	}
	return fromProto(raw)
}
