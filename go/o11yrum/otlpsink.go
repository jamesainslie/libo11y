package o11yrum

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"maps"
	"mime"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"go.opentelemetry.io/collector/pdata/plog/plogotlp"
	"go.opentelemetry.io/collector/pdata/ptrace/ptraceotlp"
	"google.golang.org/genproto/googleapis/rpc/errdetails"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/credentials/insecure"
	grpcgzip "google.golang.org/grpc/encoding/gzip"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
)

// OTLP sink protocols.
const (
	protocolHTTPProtobuf = "http/protobuf"
	protocolGRPC         = "grpc"
)

// OTLPSinkConfig configures the built-in OTLP sink.
type OTLPSinkConfig struct {
	// Endpoint is the collector's base URL, such as
	// http://collector:4318 for http/protobuf or http://collector:4317
	// for grpc. For http/protobuf, the sink appends /v1/traces and
	// /v1/logs. For grpc, http:// dials plaintext and https:// dials
	// TLS with the system root CAs.
	Endpoint string `yaml:"endpoint"`
	// Protocol is "http/protobuf" (the default) or "grpc".
	Protocol string `yaml:"protocol"`
	// Headers are sent with every request, such as a tenant header.
	// For grpc they are sent as outgoing metadata with lowercased keys.
	Headers map[string]string `yaml:"headers"`
	// Timeout bounds one export. Default 5s.
	Timeout time.Duration `yaml:"timeout"`
	// Compression is "gzip" (the default) or "none".
	Compression string `yaml:"compression"`
	// Batch merges concurrent requests into shared exports (group
	// commit). Off by default.
	Batch BatchConfig `yaml:"batch"`
}

// validateFields checks the fields that do not depend on Endpoint.
func (c OTLPSinkConfig) validateFields() error {
	switch c.Protocol {
	case "", protocolHTTPProtobuf, protocolGRPC:
	default:
		return fmt.Errorf("protocol %q must be %s or %s", c.Protocol, protocolHTTPProtobuf, protocolGRPC)
	}
	switch c.Compression {
	case "", "gzip", "none":
	default:
		return fmt.Errorf("compression %q must be gzip or none", c.Compression)
	}
	if c.Timeout < 0 {
		return errors.New("timeout must not be negative")
	}
	if err := c.Batch.validate(); err != nil {
		return err
	}
	return nil
}

// SinksConfig configures the built-in sinks.
type SinksConfig struct {
	// OTLP is the OTLP sink. An empty endpoint leaves it to the
	// command to decide.
	OTLP OTLPSinkConfig `yaml:"otlp"`
}

// defaultOTLPTimeout bounds one export when the config sets no timeout.
const defaultOTLPTimeout = 5 * time.Second

// maxCollectorResponse caps how much of a collector's answer is read, so
// the connection can be reused without trusting the collector's size.
const maxCollectorResponse = 64 << 10

// OTLPSink exports batches to an OTLP collector over HTTP protobuf or gRPC.
type OTLPSink struct {
	// HTTP transport fields (client is non-nil for http/protobuf).
	base    string
	headers map[string]string
	gzip    bool
	client  *http.Client

	// gRPC transport fields (conn is non-nil for grpc).
	conn    *grpc.ClientConn
	traces  ptraceotlp.GRPCClient
	logs    plogotlp.GRPCClient
	grpcMD  metadata.MD
	timeout time.Duration

	// batch is nil unless Batch.Enabled: then concurrent requests share
	// exports.
	batch *batcher

	closeOnce sync.Once
	closeErr  error
}

var _ Sink = (*OTLPSink)(nil)

// NewOTLPSink validates cfg and returns a sink for it.
func NewOTLPSink(cfg OTLPSinkConfig) (*OTLPSink, error) {
	s, err := newOTLPSink(cfg)
	if err != nil {
		return nil, err
	}
	if cfg.Batch.Enabled {
		timeout := cfg.Timeout
		if timeout == 0 {
			timeout = defaultOTLPTimeout
		}
		s.batch = newBatcher(cfg.Batch, timeout, s.sendEncoded)
	}
	return s, nil
}

// newOTLPSink builds the sink's transport.
func newOTLPSink(cfg OTLPSinkConfig) (*OTLPSink, error) {
	if cfg.Endpoint == "" {
		return nil, errors.New("o11yrum: otlp sink: endpoint is empty")
	}
	if err := cfg.validateFields(); err != nil {
		return nil, fmt.Errorf("o11yrum: otlp sink: %w", err)
	}
	timeout := cfg.Timeout
	if timeout == 0 {
		timeout = defaultOTLPTimeout
	}
	if cfg.Protocol == protocolGRPC {
		return newGRPCOTLPSink(cfg, timeout, nil)
	}
	u, err := url.Parse(cfg.Endpoint)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" {
		return nil, errors.New("o11yrum: otlp sink: endpoint must be an http or https URL")
	}
	if u.RawQuery != "" || u.Fragment != "" || strings.Contains(cfg.Endpoint, "#") || u.User != nil || u.ForceQuery || u.Opaque != "" {
		return nil, errors.New("o11yrum: otlp sink: endpoint must not carry a query, fragment or userinfo")
	}
	if port := u.Port(); port != "" {
		if err := validatePort(port); err != nil {
			return nil, err
		}
	}
	if err := validateHTTPHeaders(cfg.Headers); err != nil {
		return nil, err
	}
	return &OTLPSink{
		base:    strings.TrimRight(cfg.Endpoint, "/"),
		headers: maps.Clone(cfg.Headers),
		gzip:    cfg.Compression != "none",
		client: &http.Client{
			Timeout:       timeout,
			Transport:     newCollectorTransport(),
			CheckRedirect: refuseRedirects,
		},
	}, nil
}

// refuseRedirects stops the HTTP sink from following redirects, so a 307/308
// cannot forward telemetry or custom headers to another host and a 301/302/303
// cannot turn a POST into a GET that falsely acknowledges the batch.
func refuseRedirects(*http.Request, []*http.Request) error {
	return http.ErrUseLastResponse
}

// newGRPCOTLPSink builds an OTLP/gRPC sink. Dialing is lazy, matching the
// HTTP sink: the gateway starts even when the collector is unreachable.
// rootCAs is nil in production (using the system root CAs) and set only in
// white-box TLS tests.
func newGRPCOTLPSink(cfg OTLPSinkConfig, timeout time.Duration, rootCAs *x509.CertPool) (*OTLPSink, error) {
	target, tlsServerName, secure, err := grpcTarget(cfg.Endpoint)
	if err != nil {
		return nil, err
	}
	md, err := grpcMetadata(cfg.Headers)
	if err != nil {
		return nil, err
	}
	creds := insecure.NewCredentials()
	if secure {
		creds = credentials.NewTLS(&tls.Config{
			MinVersion: tls.VersionTLS12,
			ServerName: tlsServerName,
			RootCAs:    rootCAs,
		})
	}
	callOpts := []grpc.CallOption{grpc.MaxCallRecvMsgSize(maxCollectorResponse)}
	if cfg.Compression != "none" {
		callOpts = append(callOpts, grpc.UseCompressor(grpcgzip.Name))
	}
	conn, err := grpc.NewClient(target,
		grpc.WithTransportCredentials(creds),
		grpc.WithDisableRetry(),
		grpc.WithMaxHeaderListSize(maxCollectorResponse),
		grpc.WithDefaultCallOptions(callOpts...),
	)
	if err != nil {
		return nil, fmt.Errorf("o11yrum: otlp sink: %w", err)
	}
	return &OTLPSink{
		conn:    conn,
		traces:  ptraceotlp.NewGRPCClient(conn),
		logs:    plogotlp.NewGRPCClient(conn),
		grpcMD:  md,
		timeout: timeout,
	}, nil
}

// grpcTarget validates a gRPC endpoint URL and converts it to a
// dns:///host:port target. http:// selects plaintext (and requires an
// explicit port, avoiding ambiguity between :80, :4317 and gRPC's :443
// default) and https:// selects TLS with the system root CAs (defaulting
// to port 443). For a zoned IPv6 literal (fe80::1%eth0), tlsServerName is
// the unzoned IP so x509 IP SAN verification still matches while the dial
// target keeps the zone.
func grpcTarget(raw string) (target, tlsServerName string, secure bool, err error) {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" {
		return "", "", false, errors.New("o11yrum: otlp sink: endpoint must be an http or https URL")
	}
	if (u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" || strings.Contains(raw, "#") || u.User != nil || u.ForceQuery || u.Opaque != "" {
		return "", "", false, errors.New("o11yrum: otlp sink: grpc endpoint must not carry a path, query, fragment or userinfo")
	}
	port := u.Port()
	if port == "" {
		if u.Scheme == "http" {
			return "", "", false, errors.New("o11yrum: otlp sink: plaintext grpc endpoint must include a port (for example :4317)")
		}
		port = "443"
	} else if err := validatePort(port); err != nil {
		return "", "", false, err
	}
	host := u.Hostname()
	if u.Scheme == "https" {
		if unzoned, _, hasZone := strings.Cut(host, "%"); hasZone {
			tlsServerName = unzoned
		}
	}
	escaped := (&url.URL{Path: net.JoinHostPort(host, port)}).EscapedPath()
	return "dns:///" + escaped, tlsServerName, u.Scheme == "https", nil
}

func validatePort(port string) error {
	if n, err := strconv.Atoi(port); err != nil || n < 1 || n > 65535 {
		return fmt.Errorf("o11yrum: otlp sink: endpoint port %q must be between 1 and 65535", port)
	}
	return nil
}

// validateHTTPHeaders rejects invalid RFC 9110 header names or values and
// case-insensitive duplicate keys so misconfigured HTTP headers fail at
// startup instead of failing or racing on every export.
func validateHTTPHeaders(headers map[string]string) error {
	seen := make(map[string]bool, len(headers))
	for k, v := range headers {
		if !validHTTPHeaderName(k) {
			return fmt.Errorf("o11yrum: otlp sink: header %q is not a valid HTTP header name", k)
		}
		if !validHTTPHeaderValue(v) {
			return fmt.Errorf("o11yrum: otlp sink: header %q has an invalid HTTP header value", k)
		}
		lk := strings.ToLower(k)
		if seen[lk] {
			return fmt.Errorf("o11yrum: otlp sink: duplicate header %q (HTTP header names are case-insensitive)", lk)
		}
		seen[lk] = true
	}
	return nil
}

// validHTTPHeaderName reports whether k is a non-empty RFC 9110 token.
func validHTTPHeaderName(k string) bool {
	if k == "" {
		return false
	}
	for i := range len(k) {
		c := k[i]
		isAlphaNum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if isAlphaNum {
			continue
		}
		switch c {
		case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		default:
			return false
		}
	}
	return true
}

// validHTTPHeaderValue reports whether v holds only bytes legal in an
// HTTP header field value (HTAB, SP, VCHAR or obs-text; no CR, LF or NUL).
func validHTTPHeaderValue(v string) bool {
	for i := range len(v) {
		c := v[i]
		if c != '\t' && (c < 0x20 || c == 0x7f) {
			return false
		}
	}
	return true
}

// reservedGRPCMetadataKeys are HTTP/2 transport and connection-specific
// headers (RFC 9113 section 8.2.2) that grpc-go owns, silently drops, or
// resets streams on.
var reservedGRPCMetadataKeys = map[string]bool{
	"connection":        true,
	"content-type":      true,
	"keep-alive":        true,
	"proxy-connection":  true,
	"te":                true,
	"transfer-encoding": true,
	"upgrade":           true,
	"user-agent":        true,
}

// grpcMetadata validates and converts headers into outgoing gRPC metadata
// with lowercased keys.
func grpcMetadata(headers map[string]string) (metadata.MD, error) {
	if len(headers) == 0 {
		return nil, nil
	}
	md := make(metadata.MD, len(headers))
	for k, v := range headers {
		lk := strings.ToLower(k)
		if !validGRPCMetadataKey(lk) {
			return nil, fmt.Errorf("o11yrum: otlp sink: header %q is not a valid gRPC metadata key", k)
		}
		if reservedGRPCMetadataKeys[lk] || strings.HasPrefix(lk, "grpc-") {
			return nil, fmt.Errorf("o11yrum: otlp sink: header %q is reserved by gRPC", k)
		}
		if !strings.HasSuffix(lk, "-bin") && !validGRPCMetadataValue(v) {
			return nil, fmt.Errorf("o11yrum: otlp sink: header %q has a value gRPC metadata cannot carry", k)
		}
		if _, dup := md[lk]; dup {
			return nil, fmt.Errorf("o11yrum: otlp sink: duplicate header %q (gRPC metadata keys are case-insensitive)", lk)
		}
		md[lk] = []string{v}
	}
	return md, nil
}

// validGRPCMetadataKey reports whether k (already lowercased) matches the
// HTTP/2 custom metadata key grammar: non-empty [0-9a-z._-]+.
func validGRPCMetadataKey(k string) bool {
	if k == "" {
		return false
	}
	for i := range len(k) {
		c := k[i]
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

// validGRPCMetadataValue reports whether v contains only printable ASCII
// bytes (0x20..0x7e), as required for non-binary gRPC metadata values.
func validGRPCMetadataValue(v string) bool {
	for i := range len(v) {
		if v[i] < 0x20 || v[i] > 0x7e {
			return false
		}
	}
	return true
}

// maxIdleCollectorConns is how many idle connections the sink keeps to its
// one collector. net/http's default of two would open and close a
// connection for nearly every export under load.
const maxIdleCollectorConns = 100

func newCollectorTransport() *http.Transport {
	tr := http.DefaultTransport.(*http.Transport).Clone() //nolint:forcetypeassert // the standard library's default
	tr.MaxIdleConns = maxIdleCollectorConns
	tr.MaxIdleConnsPerHost = maxIdleCollectorConns
	// Handle response gzip explicitly so both compressed wire bytes and
	// decompressed bytes are bounded by maxCollectorResponse and corrupt gzip
	// is classified consistently as a permanent sink error.
	tr.DisableCompression = true
	return tr
}

// Close releases the sink's connections. Call it after the last export.
// It is safe to call more than once; for a gRPC sink, exports after Close
// fail.
func (s *OTLPSink) Close() error {
	if s.batch != nil {
		// Open groups export before the connections close.
		s.batch.close()
	}
	if s.client != nil {
		s.client.CloseIdleConnections()
	}
	if s.conn != nil {
		s.closeOnce.Do(func() {
			s.closeErr = s.conn.Close()
		})
	}
	return s.closeErr
}

// Name returns "otlp".
func (s *OTLPSink) Name() string { return "otlp" }

// Export sends b to the collector. Any non-200 HTTP response or non-OK
// gRPC status is returned as an error.
func (s *OTLPSink) Export(ctx context.Context, b Batch) error {
	if s.batch != nil {
		return s.exportBatched(ctx, b)
	}
	if s.conn != nil {
		return s.exportGRPC(ctx, b)
	}
	return s.exportHTTP(ctx, b)
}

// exportBatched encodes b in the caller's goroutine and hands it to group
// commit, which shares one export with the requests around it.
func (s *OTLPSink) exportBatched(ctx context.Context, b Batch) error {
	m, err := encodeBatch(b)
	if err != nil {
		return err
	}
	rejected, err := s.batch.export(ctx, b.Signal, m)
	if err != nil {
		return err
	}
	recordSinkPartial(ctx, rejected)
	return nil
}

// encodeBatch encodes b as an OTLP export request.
func encodeBatch(b Batch) (batchMember, error) {
	var (
		m   batchMember
		err error
	)
	switch b.Signal {
	case SignalTraces:
		m.records = b.Traces.SpanCount()
		m.body, err = ptraceotlp.NewExportRequestFromTraces(b.Traces).MarshalProto()
	case SignalLogs:
		m.records = b.Logs.LogRecordCount()
		m.body, err = plogotlp.NewExportRequestFromLogs(b.Logs).MarshalProto()
	default:
		return m, fmt.Errorf("signal %q is not exported", b.Signal)
	}
	if err != nil {
		return m, fmt.Errorf("encoding the batch: %w", err)
	}
	return m, nil
}

// observeBatches has rec record every group-commit export, replacing any
// earlier observer. It does nothing without batching.
func (s *OTLPSink) observeBatches(rec batchObserver) {
	if s.batch != nil {
		s.batch.observe.Store(&rec)
	}
}

// sendEncoded delivers one encoded export request over the sink's
// transport and returns the collector's partial-success rejections.
func (s *OTLPSink) sendEncoded(ctx context.Context, sig Signal, body []byte) (int64, error) {
	if s.conn != nil {
		return s.sendGRPC(ctx, sig, body)
	}
	return s.sendHTTP(ctx, sig, body)
}

// grpcContext bounds ctx by the sink's timeout and adds its metadata.
func (s *OTLPSink) grpcContext(ctx context.Context) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithTimeout(ctx, s.timeout)
	if len(s.grpcMD) > 0 {
		if existing, ok := metadata.FromOutgoingContext(ctx); ok {
			merged := existing.Copy()
			for k, v := range s.grpcMD {
				merged[k] = v
			}
			ctx = metadata.NewOutgoingContext(ctx, merged)
		} else {
			ctx = metadata.NewOutgoingContext(ctx, s.grpcMD)
		}
	}
	return ctx, cancel
}

func (s *OTLPSink) exportGRPC(ctx context.Context, b Batch) error {
	ctx, cancel := s.grpcContext(ctx)
	defer cancel()
	var (
		rejected int64
		err      error
	)
	switch b.Signal {
	case SignalTraces:
		var resp ptraceotlp.ExportResponse
		resp, err = s.traces.Export(ctx, ptraceotlp.NewExportRequestFromTraces(b.Traces))
		if err == nil {
			rejected = resp.PartialSuccess().RejectedSpans()
		}
	case SignalLogs:
		var resp plogotlp.ExportResponse
		resp, err = s.logs.Export(ctx, plogotlp.NewExportRequestFromLogs(b.Logs))
		if err == nil {
			rejected = resp.PartialSuccess().RejectedLogRecords()
		}
	default:
		return fmt.Errorf("signal %q is not exported", b.Signal)
	}
	if err != nil {
		return classifyGRPCError(err)
	}
	recordSinkPartial(ctx, rejected)
	return nil
}

func (s *OTLPSink) exportHTTP(ctx context.Context, b Batch) error {
	m, err := encodeBatch(b)
	if err != nil {
		return err
	}
	rejected, err := s.sendHTTP(ctx, b.Signal, m.body)
	if err != nil {
		return err
	}
	recordSinkPartial(ctx, rejected)
	return nil
}

// sendHTTP posts one encoded export request to the collector.
func (s *OTLPSink) sendHTTP(ctx context.Context, sig Signal, body []byte) (int64, error) {
	var path string
	switch sig {
	case SignalTraces:
		path = "/v1/traces"
	case SignalLogs:
		path = "/v1/logs"
	default:
		return 0, fmt.Errorf("signal %q is not exported", sig)
	}
	var err error
	if s.gzip {
		if body, err = sinkGzip.compress(body); err != nil {
			return 0, fmt.Errorf("compressing the batch: %w", err)
		}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.base+path, bytes.NewReader(body))
	if err != nil {
		return 0, err
	}
	for k, v := range s.headers {
		req.Header.Set(k, v)
	}
	req.Header.Set("Content-Type", "application/x-protobuf")
	if req.Header.Get("Accept-Encoding") == "" {
		req.Header.Set("Accept-Encoding", "gzip")
	}
	if s.gzip {
		req.Header.Set("Content-Encoding", "gzip")
	}
	resp, err := s.client.Do(req)
	if err != nil {
		return 0, err
	}
	defer func() { _ = resp.Body.Close() }()
	respBody, err := io.ReadAll(io.LimitReader(resp.Body, maxCollectorResponse+1))
	if resp.StatusCode != http.StatusOK {
		return 0, classifyHTTPStatus(resp, time.Now())
	}
	if err != nil {
		return 0, fmt.Errorf("reading collector response: %w", err)
	}
	if len(respBody) > maxCollectorResponse {
		return 0, &sinkRejectError{
			msg:    fmt.Sprintf("collector response exceeds %d bytes", maxCollectorResponse),
			status: http.StatusInternalServerError,
		}
	}
	enc := strings.ToLower(strings.TrimSpace(resp.Header.Get("Content-Encoding")))
	switch enc {
	case "", "identity":
	case "gzip", "x-gzip":
		if len(respBody) > 0 {
			respBody, err = gunzip(respBody, maxCollectorResponse)
			if err != nil {
				if errors.Is(err, errDecompressedTooLarge) {
					return 0, &sinkRejectError{
						msg:    fmt.Sprintf("collector gzip response exceeds %d bytes", maxCollectorResponse),
						status: http.StatusInternalServerError,
					}
				}
				return 0, &sinkRejectError{
					msg:    "collector returned invalid gzip response",
					status: http.StatusInternalServerError,
				}
			}
		}
	default:
		return 0, &sinkRejectError{
			msg:    "collector returned unsupported content encoding",
			status: http.StatusInternalServerError,
		}
	}
	rejected, err := parseHTTPPartialSuccess(sig, resp.Header.Get("Content-Type"), respBody)
	if err != nil {
		return 0, &sinkRejectError{
			msg:    "collector returned invalid OTLP response",
			status: http.StatusInternalServerError,
		}
	}
	return rejected, nil
}

// classifyHTTPStatus maps a non-200 OTLP/HTTP response: 429, 502, 503 and
// 504 (per the OTLP specification) plus 408 (gateway timeout policy) are
// retryable and honor Retry-After when present; 400/422, 413 and other
// status codes (including 3xx redirects) are permanent rejections. The
// error string uses Go's standard status text so collector-controlled
// reason phrases never enter logs.
func classifyHTTPStatus(resp *http.Response, now time.Time) error {
	msg := httpStatusSummary(resp.StatusCode)
	switch resp.StatusCode {
	case http.StatusRequestTimeout, http.StatusTooManyRequests,
		http.StatusBadGateway, http.StatusServiceUnavailable, http.StatusGatewayTimeout:
		return &sinkRejectError{
			msg:        msg,
			status:     http.StatusServiceUnavailable,
			retryable:  true,
			retryAfter: parseRetryAfter(resp.Header.Get("Retry-After"), now),
		}
	case http.StatusRequestEntityTooLarge:
		return &sinkRejectError{msg: msg, status: http.StatusRequestEntityTooLarge, content: true}
	case http.StatusBadRequest, http.StatusUnprocessableEntity:
		return &sinkRejectError{msg: msg, status: http.StatusBadRequest, content: true}
	default:
		return &sinkRejectError{msg: msg, status: http.StatusInternalServerError}
	}
}

func httpStatusSummary(code int) string {
	if text := http.StatusText(code); text != "" {
		return fmt.Sprintf("collector answered %d %s", code, text)
	}
	return fmt.Sprintf("collector answered %d", code)
}

// parseRetryAfter parses an RFC 9110 Retry-After value (delta-seconds or
// HTTP-date) relative to now and clamps positive delays to
// [1s, maxSinkRetryAfter]. Huge all-digit delta-seconds saturate at
// maxSinkRetryAfter; invalid or non-positive values return 0.
func parseRetryAfter(raw string, now time.Time) time.Duration {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0
	}
	if allDigits(raw) {
		secs, err := strconv.ParseInt(raw, 10, 64)
		if errors.Is(err, strconv.ErrRange) || secs > int64(maxSinkRetryAfter/time.Second) {
			return maxSinkRetryAfter
		}
		if err != nil || secs <= 0 {
			return 0
		}
		return time.Duration(secs) * time.Second
	}
	t, err := http.ParseTime(raw)
	if err != nil {
		return 0
	}
	d := t.Sub(now)
	if d <= 0 {
		return 0
	}
	return clampRetryDelay(d)
}

// classifyGRPCError maps a gRPC export error per the OTLP/gRPC
// specification without echoing untrusted collector status text into logs.
func classifyGRPCError(err error) error {
	st, ok := status.FromError(err)
	if !ok {
		return err
	}
	code := st.Code()
	msg := fmt.Sprintf("collector grpc: %s", code)
	switch code {
	case codes.Canceled, codes.DeadlineExceeded, codes.Aborted, codes.OutOfRange, codes.DataLoss:
		retryDelay, _ := grpcRetryInfo(st)
		return &sinkRejectError{
			msg:        msg,
			status:     http.StatusServiceUnavailable,
			retryable:  true,
			retryAfter: retryDelay,
			grpcCode:   code,
		}
	case codes.Unavailable:
		retryDelay, _ := grpcRetryInfo(st)
		if strings.Contains(st.Message(), "authentication handshake failed") {
			msg = "collector grpc: Unavailable (TLS handshake failed)"
		}
		return &sinkRejectError{
			msg:        msg,
			status:     http.StatusServiceUnavailable,
			retryable:  true,
			retryAfter: retryDelay,
			grpcCode:   code,
		}
	case codes.ResourceExhausted:
		if retryDelay, hasRetryInfo := grpcRetryInfo(st); hasRetryInfo {
			return &sinkRejectError{
				msg:        msg,
				status:     http.StatusServiceUnavailable,
				retryable:  true,
				retryAfter: retryDelay,
				grpcCode:   code,
			}
		}
		if isClientRecvLimit(st.Message()) {
			return &sinkRejectError{
				msg:      "collector grpc: ResourceExhausted (response exceeded size limit)",
				status:   http.StatusInternalServerError,
				grpcCode: code,
			}
		}
		if strings.Contains(st.Message(), "larger than max") {
			return &sinkRejectError{
				msg:      msg,
				status:   http.StatusRequestEntityTooLarge,
				grpcCode: code,
				content:  true,
			}
		}
		return &sinkRejectError{
			msg:      msg,
			status:   http.StatusInternalServerError,
			grpcCode: code,
		}
	case codes.InvalidArgument:
		return &sinkRejectError{
			msg:      msg,
			status:   http.StatusBadRequest,
			grpcCode: code,
			content:  true,
		}
	default:
		return &sinkRejectError{
			msg:      msg,
			status:   http.StatusInternalServerError,
			grpcCode: code,
		}
	}
}

// isClientRecvLimit reports whether a ResourceExhausted status message
// came from grpc-go enforcing this sink's own MaxCallRecvMsgSize cap
// (compressed or uncompressed) rather than the collector's request size
// limit.
func isClientRecvLimit(msg string) bool {
	if !strings.Contains(msg, "larger than max") {
		return false
	}
	limit := strconv.Itoa(maxCollectorResponse)
	return strings.Contains(msg, "vs. "+limit+")") || strings.HasSuffix(msg, "larger than max "+limit)
}

// grpcRetryInfo extracts google.rpc.RetryInfo from st's details. It
// reports whether RetryInfo was present and returns its clamped positive
// retry delay (0 when absent or non-positive).
func grpcRetryInfo(st *status.Status) (time.Duration, bool) {
	for _, detail := range st.Details() {
		if ri, ok := detail.(*errdetails.RetryInfo); ok {
			var d time.Duration
			if rd := ri.GetRetryDelay(); rd != nil && rd.IsValid() {
				d = clampRetryDelay(rd.AsDuration())
			}
			return d, true
		}
	}
	return 0, false
}

func clampRetryDelay(d time.Duration) time.Duration {
	if d <= 0 {
		return 0
	}
	if d < time.Second {
		return time.Second
	}
	if d > maxSinkRetryAfter {
		return maxSinkRetryAfter
	}
	return d
}

// parseHTTPPartialSuccess decodes a 200 OK OTLP/HTTP export response body
// and returns its rejected record count. An empty body is valid for protobuf
// (or an unset Content-Type); malformed payloads, empty JSON bodies, and
// unsupported Content-Types return an error.
func parseHTTPPartialSuccess(sig Signal, contentType string, body []byte) (int64, error) {
	isJSON := false
	if contentType != "" {
		mt, _, err := mime.ParseMediaType(contentType)
		if err != nil {
			return 0, err
		}
		switch mt {
		case "application/json":
			isJSON = true
		case "application/x-protobuf", "application/protobuf":
		default:
			return 0, fmt.Errorf("unsupported response content type %q", mt)
		}
	}
	if len(body) == 0 && !isJSON {
		return 0, nil
	}
	switch sig {
	case SignalTraces:
		resp := ptraceotlp.NewExportResponse()
		if err := unmarshal(resp.UnmarshalJSON, resp.UnmarshalProto, isJSON, body); err != nil {
			return 0, err
		}
		return resp.PartialSuccess().RejectedSpans(), nil
	case SignalLogs:
		resp := plogotlp.NewExportResponse()
		if err := unmarshal(resp.UnmarshalJSON, resp.UnmarshalProto, isJSON, body); err != nil {
			return 0, err
		}
		return resp.PartialSuccess().RejectedLogRecords(), nil
	default:
		return 0, fmt.Errorf("signal %q is not exported", sig)
	}
}
