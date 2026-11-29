//! OpenTelemetry RPC semantic conventions (v1.41.0), Connect/gRPC protocol
//! helpers, incremental envelope parsing, and W3C header propagation adapters
//! for `libo11y-connect`.

use connectrpc::{ErrorCode, Protocol};
use http::header::{CONTENT_TYPE, HOST, HeaderName, HeaderValue};
use http::{HeaderMap, StatusCode, Uri};
use opentelemetry::propagation::{Extractor, Injector};

use crate::codec::{Base64Decoder, Compression, Framing};

/// Scope name stamped on the tracer and meter obtained from [`libo11y::Sdk`].
pub(crate) const SCOPE_NAME: &str = "libo11y-connect";

/// Semconv `rpc.system.name` attribute key.
pub(crate) const RPC_SYSTEM_NAME: &str = "rpc.system.name";
/// Semconv `rpc.system.name` value for the Connect protocol.
pub(crate) const RPC_SYSTEM_CONNECTRPC: &str = "connectrpc";
/// Semconv `rpc.system.name` value for gRPC and gRPC-Web protocols.
pub(crate) const RPC_SYSTEM_GRPC: &str = "grpc";
/// Semconv `rpc.method` attribute key.
pub(crate) const RPC_METHOD: &str = "rpc.method";
/// Semconv `rpc.method_original` attribute key: the method the client named
/// when `rpc.method` reads `_OTHER`. Recorded on spans only, never on
/// metrics, so it cannot mint series.
pub(crate) const RPC_METHOD_ORIGINAL: &str = "rpc.method_original";
/// Semconv `rpc.response.status_code` attribute key.
pub(crate) const RPC_RESPONSE_STATUS_CODE: &str = "rpc.response.status_code";
/// Semconv `http.request.method` attribute key.
pub(crate) const HTTP_REQUEST_METHOD: &str = "http.request.method";
/// Semconv `http.response.status_code` attribute key.
pub(crate) const HTTP_RESPONSE_STATUS_CODE: &str = "http.response.status_code";
/// Semconv `server.address` attribute key.
pub(crate) const SERVER_ADDRESS: &str = "server.address";
/// Semconv `server.port` attribute key.
pub(crate) const SERVER_PORT: &str = "server.port";
/// Semconv `error.type` attribute key.
pub(crate) const ERROR_TYPE: &str = "error.type";

/// Semconv server RPC duration histogram name.
pub(crate) const SERVER_CALL_DURATION: &str = "rpc.server.call.duration";
/// Semconv client RPC duration histogram name.
pub(crate) const CLIENT_CALL_DURATION: &str = "rpc.client.call.duration";

/// Recommended explicit bucket boundaries (in seconds) for RPC call duration
/// histograms in OpenTelemetry semantic conventions v1.41.0.
pub(crate) const DURATION_BUCKETS: &[f64] = &[
    0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0,
];

/// Procedure prefix of the standard gRPC health checking service.
pub(crate) const HEALTH_PROCEDURE_PREFIX: &str = "/grpc.health.v1.Health/";

/// Canonical `rpc.response.status_code` spelling for a successful RPC.
pub(crate) const STATUS_CODE_OK: &str = "OK";

/// Maximum payload size buffered for a Connect unary error body or a single
/// terminal envelope frame (`0x02` Connect end-of-stream or `0x80` gRPC-Web
/// trailers), before any decompression. Non-terminal message frames are
/// skipped without buffering.
pub(crate) const MAX_INSPECT_BYTES: usize = 16 * 1024;

/// Header naming the codec of Connect streaming envelope frames.
pub(crate) const CONNECT_CONTENT_ENCODING: &str = "connect-content-encoding";
/// Header naming the codec of gRPC and gRPC-Web envelope frames.
pub(crate) const GRPC_ENCODING: &str = "grpc-encoding";
/// Content type prefix of base64-encoded gRPC-Web bodies.
const GRPC_WEB_TEXT_CONTENT_TYPE: &str = "application/grpc-web-text";

/// Returns the body framing `headers` declare: [`Framing::Base64`] for an
/// `application/grpc-web-text` content type, compared case-insensitively,
/// [`Framing::Binary`] for any other, or `None` when they carry none.
pub(crate) fn body_framing(headers: &HeaderMap) -> Option<Framing> {
    let value = headers.get(CONTENT_TYPE)?.to_str().ok()?;
    let media = value.split(';').next().unwrap_or(value).trim();
    let text = media
        .get(..GRPC_WEB_TEXT_CONTENT_TYPE.len())
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(GRPC_WEB_TEXT_CONTENT_TYPE))
        && matches!(
            media.as_bytes().get(GRPC_WEB_TEXT_CONTENT_TYPE.len()),
            None | Some(b'+')
        );
    Some(if text {
        Framing::Base64
    } else {
        Framing::Binary
    })
}

/// Header/trailer carrying the numeric gRPC status code.
const GRPC_STATUS_HEADER: &str = "grpc-status";
/// Header/trailer carrying the percent-encoded gRPC status message.
const GRPC_MESSAGE_HEADER: &str = "grpc-message";

/// Connect streaming end-of-stream envelope flag bit.
const CONNECT_END_STREAM_FLAG: u8 = 0x02;
/// Envelope compression flag bit.
const ENVELOPE_COMPRESSED_FLAG: u8 = 0x01;
/// gRPC-Web trailer envelope flag bit.
const GRPC_WEB_TRAILER_FLAG: u8 = 0x80;
/// Size of a Connect/gRPC envelope header (1 flag byte + 4-byte BE length).
const ENVELOPE_HEADER_LEN: usize = 5;

/// Parsed status outcome from a terminal Connect / gRPC / gRPC-Web signal:
/// `Ok(())` for success, `Err((code, message))` for an RPC error.
pub(crate) type RpcStatusOutcome = Result<(), (ErrorCode, Option<String>)>;

/// Returns the `rpc.system.name` attribute value for a wire protocol, matching
/// Go's `o11yconnect` and `otelconnect`.
pub(crate) const fn rpc_system(protocol: Option<Protocol>) -> &'static str {
    match protocol {
        Some(Protocol::Grpc | Protocol::GrpcWeb) => RPC_SYSTEM_GRPC,
        _ => RPC_SYSTEM_CONNECTRPC,
    }
}

/// Returns the canonical uppercase `rpc.response.status_code` spelling for a
/// Connect [`ErrorCode`], matching Go's `strings.ToUpper(code.String())` and
/// `otelconnect`.
pub(crate) const fn canonical_code(code: ErrorCode) -> &'static str {
    match code {
        ErrorCode::Canceled => "CANCELED",
        ErrorCode::InvalidArgument => "INVALID_ARGUMENT",
        ErrorCode::DeadlineExceeded => "DEADLINE_EXCEEDED",
        ErrorCode::NotFound => "NOT_FOUND",
        ErrorCode::AlreadyExists => "ALREADY_EXISTS",
        ErrorCode::PermissionDenied => "PERMISSION_DENIED",
        ErrorCode::ResourceExhausted => "RESOURCE_EXHAUSTED",
        ErrorCode::FailedPrecondition => "FAILED_PRECONDITION",
        ErrorCode::Aborted => "ABORTED",
        ErrorCode::OutOfRange => "OUT_OF_RANGE",
        ErrorCode::Unimplemented => "UNIMPLEMENTED",
        ErrorCode::Internal => "INTERNAL",
        ErrorCode::Unavailable => "UNAVAILABLE",
        ErrorCode::DataLoss => "DATA_LOSS",
        ErrorCode::Unauthenticated => "UNAUTHENTICATED",
        _ => "UNKNOWN",
    }
}

/// Reports whether `code` indicates a server fault (matching Go's
/// `o11yconnect.serverFault` and `otelconnect`).
pub(crate) const fn is_server_fault(code: ErrorCode) -> bool {
    matches!(
        code,
        ErrorCode::Unknown
            | ErrorCode::DeadlineExceeded
            | ErrorCode::Unimplemented
            | ErrorCode::Internal
            | ErrorCode::Unavailable
            | ErrorCode::DataLoss
    )
}

/// Maps a Connect [`ErrorCode`] to its Connect unary HTTP status code.
pub(crate) fn http_status_for_code(code: ErrorCode) -> u16 {
    code.http_status().as_u16()
}

/// Maps an HTTP status code from a Connect unary error response to a fallback
/// [`ErrorCode`] when the JSON body does not specify one, per the Connect
/// protocol's HTTP-to-error-code table: every status it does not list, such
/// as 409, 499 or 501, reads `Unknown`.
pub(crate) const fn error_code_from_http_status(status: StatusCode) -> Option<ErrorCode> {
    match status.as_u16() {
        200 | 304 => None,
        400 => Some(ErrorCode::Internal),
        401 => Some(ErrorCode::Unauthenticated),
        403 => Some(ErrorCode::PermissionDenied),
        404 => Some(ErrorCode::Unimplemented),
        429 | 502 | 503 | 504 => Some(ErrorCode::Unavailable),
        _ => Some(ErrorCode::Unknown),
    }
}

/// The value for `rpc.method`, and the server span name, of a procedure the
/// server does not implement, so unrouted paths cannot create unbounded
/// series.
pub(crate) const RPC_METHOD_OTHER: &str = "_OTHER";

/// HTTP methods the semantic conventions name; any other reads `_OTHER`.
const KNOWN_HTTP_METHODS: &[&str] = &[
    "CONNECT", "DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT", "TRACE",
];

/// Normalizes an HTTP request method for `http.request.method`: a known
/// method in any case reads in uppercase, and any other reads `_OTHER`.
pub(crate) fn normalize_http_method(method: &str) -> &'static str {
    KNOWN_HTTP_METHODS
        .iter()
        .find(|known| method.eq_ignore_ascii_case(known))
        .copied()
        .unwrap_or("_OTHER")
}

/// Trims leading and trailing HTTP optional whitespace (SP and HTAB, RFC 9110),
/// preserving control bytes such as form feed (`0x0c`) and CR so they fail
/// [`visible_ascii`] validation just like HTTP headers.
fn trim_ows(mut bytes: &[u8]) -> &[u8] {
    while let Some((&first, rest)) = bytes.split_first() {
        if matches!(first, b' ' | b'\t') {
            bytes = rest;
        } else {
            break;
        }
    }
    while let Some((&last, rest)) = bytes.split_last() {
        if matches!(last, b' ' | b'\t') {
            bytes = rest;
        } else {
            break;
        }
    }
    bytes
}

/// Decodes an HTTP header value when every byte is visible ASCII or HTAB,
/// matching `http::HeaderValue::to_str` and the gRPC ASCII `grpc-message` spec.
fn visible_ascii(raw: &[u8]) -> Option<&str> {
    raw.iter()
        .all(|&b| b == b'\t' || (0x20..0x7f).contains(&b))
        .then(|| std::str::from_utf8(raw).ok())
        .flatten()
}

/// Parses a raw `grpc-status` value and optional ASCII `grpc-message`.
///
/// Requires plain ASCII digits (`1*DIGIT` per the gRPC wire ABNF), rejecting
/// signs such as `"+0"` or `"-0"`, while accepting leading-zero decimal strings
/// like `"05"` to match `connectrpc` and Go `strconv.ParseUint`. Any present
/// but malformed `grpc-status` value returns `Err((ErrorCode::Unknown, ...))`
/// (preserving any percent-decoded ASCII `grpc-message`, or falling back to
/// `"invalid grpc-status"`).
fn parse_grpc_status_raw(raw_status: &str, raw_message: Option<&str>) -> RpcStatusOutcome {
    let message = raw_message.map(percent_decode);
    let trimmed = raw_status.trim_matches([' ', '\t']);
    let numeric = if !trimmed.is_empty() && trimmed.bytes().all(|b| b.is_ascii_digit()) {
        trimmed.parse::<u32>().ok()
    } else {
        None
    };
    let Some(num) = numeric else {
        return Err((
            ErrorCode::Unknown,
            message.or_else(|| Some("invalid grpc-status".to_owned())),
        ));
    };
    if num == 0 {
        return Ok(());
    }
    let code = ErrorCode::from_grpc_code(num).unwrap_or(ErrorCode::Unknown);
    Err((code, message))
}

/// Parses a gRPC status code and percent-decoded `grpc-message` from HTTP
/// headers or trailers.
///
/// Returns `None` only when `grpc-status` is absent. A present but malformed
/// `grpc-status` value returns `Some(Err((ErrorCode::Unknown, ...)))` (matching
/// `connectrpc`) so a malformed final trailer never falls back to an earlier
/// response header.
pub(crate) fn parse_grpc_status_headers(headers: &HeaderMap) -> Option<RpcStatusOutcome> {
    let val = headers.get(GRPC_STATUS_HEADER)?;
    let message = headers
        .get(GRPC_MESSAGE_HEADER)
        .and_then(|v| v.to_str().ok());
    Some(parse_grpc_status_raw(val.to_str().unwrap_or(""), message))
}

/// Attempts to parse `{"code": "..."}` from a Connect unary JSON error body.
pub(crate) fn parse_connect_error_json(bytes: &[u8]) -> Option<(ErrorCode, Option<String>)> {
    let val: serde_json::Value = serde_json::from_slice(bytes).ok()?;
    let obj = val.as_object()?;
    let code_str = obj.get("code")?.as_str()?;
    let code = code_str.parse::<ErrorCode>().ok()?;
    let message = obj
        .get("message")
        .and_then(serde_json::Value::as_str)
        .map(str::to_owned);
    Some((code, message))
}

/// Parses the JSON payload of a Connect streaming `END_STREAM` (`0x02`) frame.
///
/// Returns `Some(Ok(()))` for a valid JSON object without an `"error"` object
/// (for example `{}` or `{"metadata": {...}}`), `Some(Err((code, msg)))` when
/// `"error"` is present, or `None` if the payload is not a valid JSON object.
pub(crate) fn parse_connect_end_stream_payload(payload: &[u8]) -> Option<RpcStatusOutcome> {
    let val: serde_json::Value = serde_json::from_slice(payload).ok()?;
    let obj = val.as_object()?;
    let Some(err_val) = obj.get("error").filter(|v| !v.is_null()) else {
        return Some(Ok(()));
    };
    let err_obj = err_val.as_object()?;
    let code = err_obj
        .get("code")
        .and_then(serde_json::Value::as_str)
        .and_then(|s| s.parse::<ErrorCode>().ok())
        .unwrap_or(ErrorCode::Unknown);
    let message = err_obj
        .get("message")
        .and_then(serde_json::Value::as_str)
        .map(str::to_owned);
    Some(Err((code, message)))
}

/// Parses the HTTP/1-style header-block payload of a gRPC-Web trailer (`0x80`)
/// frame from raw bytes.
///
/// Scanning lines on bytes rather than decoding the whole block as UTF-8
/// ensures a present non-UTF-8 `grpc-status` still yields `Some(Err(Unknown))`
/// (preserving any readable `grpc-message` and overriding later `grpc-status`
/// lines, HTTP fallbacks, or pre-EOF drop cancellation), and that non-UTF-8
/// bytes in unrelated headers or `grpc-message` do not hide a valid status.
pub(crate) fn parse_grpc_web_trailer_payload(payload: &[u8]) -> Option<RpcStatusOutcome> {
    let mut status: Option<&[u8]> = None;
    let mut message: Option<&[u8]> = None;
    for line in payload.split_inclusive(|&b| b == b'\n') {
        let line = match line.strip_suffix(b"\n") {
            Some(rest) => rest.strip_suffix(b"\r").unwrap_or(rest),
            None => line,
        };
        let Some(colon) = line.iter().position(|&b| b == b':') else {
            continue;
        };
        let key = trim_ows(&line[..colon]);
        let val = trim_ows(&line[colon + 1..]);
        if key.eq_ignore_ascii_case(GRPC_STATUS_HEADER.as_bytes()) {
            if status.is_none() {
                status = Some(val);
            }
        } else if key.eq_ignore_ascii_case(GRPC_MESSAGE_HEADER.as_bytes()) && message.is_none() {
            message = Some(val);
        }
    }
    let status = status?;
    let message = message.and_then(visible_ascii);
    Some(parse_grpc_status_raw(
        visible_ascii(status).unwrap_or(""),
        message,
    ))
}

/// Which envelope framing protocol [`EnvelopeInspector`] scans.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum EnvelopeKind {
    /// Connect streaming (`application/connect+*`): terminal frame flag `0x02`.
    ConnectStream,
    /// gRPC-Web (`application/grpc-web*`): terminal trailer frame flag `0x80`.
    GrpcWeb,
}

impl EnvelopeKind {
    const fn is_terminal(self, flags: u8) -> bool {
        match self {
            Self::ConnectStream => flags & CONNECT_END_STREAM_FLAG != 0,
            Self::GrpcWeb => flags & GRPC_WEB_TRAILER_FLAG != 0,
        }
    }
}

enum EnvelopeState {
    Header {
        buf: [u8; ENVELOPE_HEADER_LEN],
        filled: usize,
    },
    Skip {
        remaining: usize,
    },
    Capture {
        remaining: usize,
        compressed: bool,
        buf: Vec<u8>,
    },
    Done,
}

/// Incremental 5-byte envelope frame state machine for Connect streaming and
/// gRPC-Web responses.
///
/// Non-terminal message frames (of any size) are skipped by decrementing a
/// remaining-bytes counter without allocating or buffering payload bytes.
/// Only the single terminal frame (`0x02` or `0x80`, up to
/// [`MAX_INSPECT_BYTES`] on the wire) is buffered and parsed. A compressed
/// terminal frame is decompressed with the response's codec, bounded by
/// [`MAX_DECOMPRESSED_BYTES`](crate::codec::MAX_DECOMPRESSED_BYTES). In
/// `application/grpc-web-text` mode the body is base64-decoded first.
///
/// A terminal frame that is oversized, corrupt, followed by extra decoded
/// bytes, or compressed with a codec the inspector cannot read leaves
/// [`Self::outcome`] empty, so callers fail closed rather than report
/// success. So does a text body that holds a byte outside the base64 alphabet
/// anywhere, even after the terminal frame, or that [`Self::on_eof`] finds
/// ending mid-quantum.
pub(crate) struct EnvelopeInspector {
    kind: EnvelopeKind,
    compression: Compression,
    text: Option<Base64Decoder>,
    state: EnvelopeState,
    outcome: Option<RpcStatusOutcome>,
    saw_body_bytes: bool,
}

impl EnvelopeInspector {
    pub(crate) fn new(kind: EnvelopeKind, compression: Compression, framing: Framing) -> Self {
        Self {
            kind,
            compression,
            text: (framing == Framing::Base64).then(Base64Decoder::default),
            state: EnvelopeState::Header {
                buf: [0; ENVELOPE_HEADER_LEN],
                filled: 0,
            },
            outcome: None,
            saw_body_bytes: false,
        }
    }

    /// Feeds the next slice of response body bytes into the state machine,
    /// base64-decoding it first in `application/grpc-web-text` mode.
    pub(crate) fn feed(&mut self, bytes: &[u8]) {
        if !bytes.is_empty() {
            self.saw_body_bytes = true;
        }
        // Once a terminal frame is read, keep validating later bytes so that
        // extra frames or malformed base64 after it fail closed.
        if matches!(self.state, EnvelopeState::Done) && self.outcome.is_none() {
            return;
        }
        let Some(base64) = self.text.as_mut() else {
            self.feed_frames(bytes);
            return;
        };
        let mut decoded = Vec::with_capacity(bytes.len() / 4 * 3 + 3);
        if base64.decode(bytes, &mut decoded) {
            self.feed_frames(&decoded);
        } else {
            // Not base64: nothing in this body can be trusted.
            self.invalidate();
        }
    }

    /// Records that the body ended. An `application/grpc-web-text` body
    /// that ends mid-quantum, or with a `==` quantum missing its second
    /// `=`, is truncated, so no outcome it seemed to carry counts.
    pub(crate) fn on_eof(&mut self) {
        if let Some(base64) = self.text.as_mut()
            && !base64.finish()
        {
            self.invalidate();
        }
    }

    /// Whether the response body carried at least one byte.
    pub(crate) const fn saw_body(&self) -> bool {
        self.saw_body_bytes
    }

    /// Whether the inspector sits cleanly at a frame boundary with no
    /// invalidation or terminal trailer frame, so HTTP/2 trailers carrying
    /// `grpc-status` (as `connectrpc` accepts on gRPC-Web streams) can settle
    /// the call.
    pub(crate) const fn can_accept_http_trailers(&self) -> bool {
        matches!(self.state, EnvelopeState::Header { filled: 0, .. })
    }

    /// Discards any outcome read, so the stream fails closed.
    pub(crate) fn invalidate(&mut self) {
        self.saw_body_bytes = true;
        self.outcome = None;
        self.state = EnvelopeState::Done;
    }

    fn feed_frames(&mut self, mut bytes: &[u8]) {
        while !bytes.is_empty() {
            match &mut self.state {
                EnvelopeState::Done => {
                    // A terminal frame must end the stream; any decoded bytes
                    // after it invalidate the outcome.
                    self.invalidate();
                    return;
                }
                EnvelopeState::Header { buf, filled } => {
                    let need = ENVELOPE_HEADER_LEN - *filled;
                    let take = bytes.len().min(need);
                    buf[*filled..*filled + take].copy_from_slice(&bytes[..take]);
                    *filled += take;
                    bytes = &bytes[take..];

                    if *filled == ENVELOPE_HEADER_LEN {
                        let flags = buf[0];
                        let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as usize;
                        let is_terminal = self.kind.is_terminal(flags);
                        let compressed = flags & ENVELOPE_COMPRESSED_FLAG != 0;

                        if is_terminal {
                            if len > MAX_INSPECT_BYTES {
                                self.state = EnvelopeState::Done;
                            } else if len == 0 {
                                self.finish_terminal(&[], compressed);
                            } else {
                                self.state = EnvelopeState::Capture {
                                    remaining: len,
                                    compressed,
                                    buf: Vec::with_capacity(len.min(1024)),
                                };
                            }
                        } else if len == 0 {
                            *filled = 0;
                        } else {
                            self.state = EnvelopeState::Skip { remaining: len };
                        }
                    }
                }
                EnvelopeState::Skip { remaining } => {
                    let take = bytes.len().min(*remaining);
                    *remaining -= take;
                    bytes = &bytes[take..];
                    if *remaining == 0 {
                        self.state = EnvelopeState::Header {
                            buf: [0; ENVELOPE_HEADER_LEN],
                            filled: 0,
                        };
                    }
                }
                EnvelopeState::Capture {
                    remaining,
                    compressed,
                    buf,
                } => {
                    let take = bytes.len().min(*remaining);
                    buf.extend_from_slice(&bytes[..take]);
                    *remaining -= take;
                    bytes = &bytes[take..];
                    if *remaining == 0 {
                        let compressed = *compressed;
                        let payload = std::mem::take(buf);
                        self.finish_terminal(&payload, compressed);
                    }
                }
            }
        }
    }

    fn finish_terminal(&mut self, payload: &[u8], compressed: bool) {
        let decompressed;
        let payload = if compressed {
            // A compressed frame with no codec negotiated is a protocol
            // error, and an unreadable codec leaves the status unknown.
            if self.compression == Compression::Identity {
                None
            } else {
                decompressed = self.compression.decompress(payload);
                decompressed.as_deref()
            }
        } else {
            Some(payload)
        };
        self.outcome = payload.and_then(|payload| match self.kind {
            EnvelopeKind::ConnectStream => parse_connect_end_stream_payload(payload),
            EnvelopeKind::GrpcWeb => parse_grpc_web_trailer_payload(payload),
        });
        self.state = EnvelopeState::Done;
    }

    /// Returns the parsed terminal status outcome once a terminal frame has
    /// been decoded.
    pub(crate) fn outcome(&self) -> Option<&RpcStatusOutcome> {
        self.outcome.as_ref()
    }
}

/// Percent-decodes a `grpc-message` header or trailer value without panicking
/// on malformed escape sequences.
pub(crate) fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    if !bytes.contains(&b'%') {
        return input.to_owned();
    }
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned())
}

const fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Strips a leading `/` from a procedure path (`"/pkg.Svc/Method"` ->
/// `"pkg.Svc/Method"`).
pub(crate) fn parse_procedure(procedure: &str) -> (&str, Option<&str>) {
    match procedure.strip_prefix('/') {
        Some(trimmed) if !trimmed.is_empty() => (trimmed, Some(trimmed)),
        Some(trimmed) => (trimmed, None),
        None => (procedure, None),
    }
}

/// Extracts `(server.address, server.port)` from an optional [`Uri`] authority
/// or the `Host` header.
pub(crate) fn parse_server_address(
    uri: Option<&Uri>,
    headers: &HeaderMap,
) -> (Option<String>, Option<i64>) {
    if let Some(authority) = uri.and_then(Uri::authority) {
        let host = authority
            .host()
            .strip_prefix('[')
            .and_then(|s| s.strip_suffix(']'))
            .unwrap_or_else(|| authority.host());
        let addr = (!host.is_empty()).then(|| host.to_owned());
        let port = authority.port_u16().map(i64::from);
        if addr.is_some() {
            return (addr, port);
        }
    }
    if let Some(host_val) = headers.get(HOST).and_then(|v| v.to_str().ok()) {
        return split_host_port(host_val.trim());
    }
    (None, None)
}

fn split_host_port(raw: &str) -> (Option<String>, Option<i64>) {
    if raw.is_empty() {
        return (None, None);
    }
    if let Some(rest) = raw.strip_prefix('[') {
        if let Some(end) = rest.find(']') {
            let host = &rest[..end];
            let port = rest[end + 1..]
                .strip_prefix(':')
                .and_then(|p| p.parse::<u16>().ok())
                .map(i64::from);
            return ((!host.is_empty()).then(|| host.to_owned()), port);
        }
        return (Some(raw.to_owned()), None);
    }
    if let Some((host, port_str)) = raw.rsplit_once(':')
        && !host.contains(':')
        && let Ok(port) = port_str.parse::<u16>()
    {
        return (
            (!host.is_empty()).then(|| host.to_owned()),
            Some(i64::from(port)),
        );
    }
    (Some(raw.to_owned()), None)
}

/// Adapter reading W3C propagation headers from an [`http::HeaderMap`].
pub(crate) struct HeaderExtractor<'a>(pub(crate) &'a HeaderMap);

impl Extractor for HeaderExtractor<'_> {
    fn get(&self, key: &str) -> Option<&str> {
        self.0.get(key).and_then(|v| v.to_str().ok())
    }

    fn keys(&self) -> Vec<&str> {
        self.0.keys().map(HeaderName::as_str).collect()
    }
}

/// Adapter writing W3C propagation headers into an [`http::HeaderMap`].
pub(crate) struct HeaderInjector<'a>(pub(crate) &'a mut HeaderMap);

impl Injector for HeaderInjector<'_> {
    fn set(&mut self, key: &str, value: String) {
        if let (Ok(name), Ok(val)) = (
            HeaderName::from_bytes(key.as_bytes()),
            HeaderValue::from_str(&value),
        ) {
            self.0.insert(name, val);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn push_frame(out: &mut Vec<u8>, flags: u8, payload: &[u8]) {
        out.push(flags);
        out.extend_from_slice(&(u32::try_from(payload.len()).expect("len")).to_be_bytes());
        out.extend_from_slice(payload);
    }

    #[test]
    fn http_status_and_server_fault_match_go_o11yconnect() {
        let cases = [
            (ErrorCode::Canceled, 499, "CANCELED", false),
            (ErrorCode::Unknown, 500, "UNKNOWN", true),
            (ErrorCode::InvalidArgument, 400, "INVALID_ARGUMENT", false),
            (ErrorCode::DeadlineExceeded, 504, "DEADLINE_EXCEEDED", true),
            (ErrorCode::NotFound, 404, "NOT_FOUND", false),
            (ErrorCode::AlreadyExists, 409, "ALREADY_EXISTS", false),
            (ErrorCode::PermissionDenied, 403, "PERMISSION_DENIED", false),
            (
                ErrorCode::ResourceExhausted,
                429,
                "RESOURCE_EXHAUSTED",
                false,
            ),
            (
                ErrorCode::FailedPrecondition,
                400,
                "FAILED_PRECONDITION",
                false,
            ),
            (ErrorCode::Aborted, 409, "ABORTED", false),
            (ErrorCode::OutOfRange, 400, "OUT_OF_RANGE", false),
            (ErrorCode::Unimplemented, 501, "UNIMPLEMENTED", true),
            (ErrorCode::Internal, 500, "INTERNAL", true),
            (ErrorCode::Unavailable, 503, "UNAVAILABLE", true),
            (ErrorCode::DataLoss, 500, "DATA_LOSS", true),
            (ErrorCode::Unauthenticated, 401, "UNAUTHENTICATED", false),
        ];
        for (code, status, name, fault) in cases {
            assert_eq!(http_status_for_code(code), status, "{code:?}");
            assert_eq!(canonical_code(code), name, "{code:?}");
            assert_eq!(is_server_fault(code), fault, "{code:?}");
        }
    }

    #[test]
    fn http_status_fallback_follows_the_connect_protocol_table() {
        let cases = [
            (200, None),
            (304, None),
            (400, Some(ErrorCode::Internal)),
            (401, Some(ErrorCode::Unauthenticated)),
            (403, Some(ErrorCode::PermissionDenied)),
            (404, Some(ErrorCode::Unimplemented)),
            (409, Some(ErrorCode::Unknown)),
            (429, Some(ErrorCode::Unavailable)),
            (499, Some(ErrorCode::Unknown)),
            (500, Some(ErrorCode::Unknown)),
            (501, Some(ErrorCode::Unknown)),
            (502, Some(ErrorCode::Unavailable)),
            (503, Some(ErrorCode::Unavailable)),
            (504, Some(ErrorCode::Unavailable)),
            (418, Some(ErrorCode::Unknown)),
        ];
        for (status, want) in cases {
            let status = StatusCode::from_u16(status).expect("status");
            assert_eq!(error_code_from_http_status(status), want, "{status}");
        }
    }

    #[test]
    fn http_methods_normalize_to_the_bounded_set() {
        for (raw, want) in [
            ("GET", "GET"),
            ("post", "POST"),
            ("Patch", "PATCH"),
            ("PURGE", "_OTHER"),
            ("", "_OTHER"),
            ("x-random-1", "_OTHER"),
        ] {
            assert_eq!(normalize_http_method(raw), want, "{raw:?}");
        }
    }

    #[test]
    fn rpc_system_maps_protocols() {
        assert_eq!(rpc_system(Some(Protocol::Connect)), "connectrpc");
        assert_eq!(rpc_system(Some(Protocol::Grpc)), "grpc");
        assert_eq!(rpc_system(Some(Protocol::GrpcWeb)), "grpc");
        assert_eq!(rpc_system(None), "connectrpc");
    }

    #[test]
    fn envelope_inspector_skips_large_payloads_and_parses_terminal_frames() {
        // Connect streaming: 32 KiB payload frame + terminal 0x02 error frame, fed in tiny 7-byte chunks.
        let big_payload = vec![b'a'; 32 * 1024];
        let mut wire = Vec::new();
        push_frame(&mut wire, 0x00, &big_payload);
        push_frame(
            &mut wire,
            CONNECT_END_STREAM_FLAG,
            br#"{"error":{"code":"internal","message":"boom"}}"#,
        );
        let mut inspector = EnvelopeInspector::new(
            EnvelopeKind::ConnectStream,
            Compression::Identity,
            Framing::Binary,
        );
        for chunk in wire.chunks(7) {
            inspector.feed(chunk);
        }
        assert_eq!(
            inspector.outcome(),
            Some(&Err((ErrorCode::Internal, Some("boom".to_owned()))))
        );

        // Connect streaming: successful 0x02 {} frame yields Some(Ok(())).
        let mut ok_wire = Vec::new();
        push_frame(&mut ok_wire, 0x00, b"msg");
        push_frame(&mut ok_wire, CONNECT_END_STREAM_FLAG, b"{}");
        let mut ok_insp = EnvelopeInspector::new(
            EnvelopeKind::ConnectStream,
            Compression::Identity,
            Framing::Binary,
        );
        ok_insp.feed(&ok_wire);
        assert_eq!(ok_insp.outcome(), Some(&Ok(())));

        // gRPC-Web: 32 KiB payload frame + 0x80 trailer frame with percent-encoded grpc-message.
        let mut gw_wire = Vec::new();
        push_frame(&mut gw_wire, 0x00, &big_payload);
        push_frame(
            &mut gw_wire,
            GRPC_WEB_TRAILER_FLAG,
            b"grpc-status: 5\r\ngrpc-message: item%20not%20found\r\n",
        );
        let mut gw_insp = EnvelopeInspector::new(
            EnvelopeKind::GrpcWeb,
            Compression::Identity,
            Framing::Binary,
        );
        for chunk in gw_wire.chunks(13) {
            gw_insp.feed(chunk);
        }
        assert_eq!(
            gw_insp.outcome(),
            Some(&Err((
                ErrorCode::NotFound,
                Some("item not found".to_owned())
            )))
        );
    }

    fn scan(kind: EnvelopeKind, compression: Compression, wire: &[u8]) -> Option<RpcStatusOutcome> {
        let mut inspector = EnvelopeInspector::new(kind, compression, Framing::Binary);
        for chunk in wire.chunks(3) {
            inspector.feed(chunk);
        }
        inspector.outcome().cloned()
    }

    #[test]
    fn envelope_inspector_decompresses_and_fails_closed_on_unreadable_frames() {
        use std::io::Write as _;

        let gzip = |data: &[u8]| {
            let mut enc = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
            enc.write_all(data).expect("write");
            enc.finish().expect("finish")
        };
        let end_flags = CONNECT_END_STREAM_FLAG | ENVELOPE_COMPRESSED_FLAG;
        let mut wire = Vec::new();
        push_frame(&mut wire, 0x00, b"msg");
        push_frame(
            &mut wire,
            end_flags,
            &gzip(br#"{"error":{"code":"not_found"}}"#),
        );
        assert_eq!(
            scan(EnvelopeKind::ConnectStream, Compression::Gzip, &wire),
            Some(Err((ErrorCode::NotFound, None)))
        );
        // A compressed frame with no codec negotiated, or an unreadable one.
        assert_eq!(
            scan(EnvelopeKind::ConnectStream, Compression::Identity, &wire),
            None
        );
        assert_eq!(
            scan(EnvelopeKind::ConnectStream, Compression::Unsupported, &wire),
            None
        );
        // A gRPC-Web trailer frame compressed with gzip.
        let mut web = Vec::new();
        push_frame(
            &mut web,
            GRPC_WEB_TRAILER_FLAG | ENVELOPE_COMPRESSED_FLAG,
            &gzip(b"grpc-status: 0\r\n"),
        );
        assert_eq!(
            scan(EnvelopeKind::GrpcWeb, Compression::Gzip, &web),
            Some(Ok(()))
        );
        // A terminal frame over the inspection cap is skipped unread.
        let mut big = Vec::new();
        push_frame(
            &mut big,
            CONNECT_END_STREAM_FLAG,
            &vec![b' '; MAX_INSPECT_BYTES + 1],
        );
        assert_eq!(
            scan(EnvelopeKind::ConnectStream, Compression::Identity, &big),
            None
        );
    }

    /// Scans a `grpc-web-text` body fed as `chunks`, then ends it.
    fn scan_text(chunks: &[&[u8]]) -> Option<RpcStatusOutcome> {
        let mut inspector = EnvelopeInspector::new(
            EnvelopeKind::GrpcWeb,
            Compression::Identity,
            Framing::Base64,
        );
        for chunk in chunks {
            inspector.feed(chunk);
        }
        inspector.on_eof();
        inspector.outcome().cloned()
    }

    #[test]
    fn grpc_web_text_outcome_waits_for_complete_padding_and_fails_closed() {
        let mut trailer = Vec::new();
        // A 19-byte frame, so its base64 text ends in `==`.
        push_frame(&mut trailer, GRPC_WEB_TRAILER_FLAG, b"grpc-status: 0");
        let text = crate::codec::tests::encode(&trailer);
        assert!(text.ends_with("=="), "{text}");
        let text = text.as_bytes();
        let (head, last) = text.split_at(text.len() - 1);

        // Split `==`: the frame completes only with the second `=`.
        let mut inspector = EnvelopeInspector::new(
            EnvelopeKind::GrpcWeb,
            Compression::Identity,
            Framing::Base64,
        );
        inspector.feed(head);
        assert_eq!(inspector.outcome(), None);
        inspector.feed(last);
        assert_eq!(inspector.outcome(), Some(&Ok(())));
        inspector.on_eof();
        assert_eq!(inspector.outcome(), Some(&Ok(())));

        assert_eq!(scan_text(&[text]), Some(Ok(())));
        assert_eq!(scan_text(&[text, b"\r\n"]), Some(Ok(())));
        // Truncated right after the first `=`.
        assert_eq!(scan_text(&[head]), None);
        // An invalid byte after the first `=`.
        assert_eq!(scan_text(&[head, b"Q"]), None);
        assert_eq!(scan_text(&[head, b"!"]), None);
        // An incomplete quantum, a byte outside the alphabet, or another
        // decoded frame after a complete terminal frame all fail closed.
        assert_eq!(scan_text(&[text, b"QQ"]), None);
        assert_eq!(scan_text(&[text, b"!"]), None);
        let mut extra_msg = Vec::new();
        push_frame(&mut extra_msg, 0x00, b"after");
        let extra_text = crate::codec::tests::encode(&extra_msg);
        assert_eq!(scan_text(&[text, extra_text.as_bytes()]), None);

        // Trailing binary frame after an OK trailer also fails closed.
        let mut bin_trailing = trailer.clone();
        bin_trailing.extend_from_slice(&extra_msg);
        assert_eq!(
            scan(EnvelopeKind::GrpcWeb, Compression::Identity, &bin_trailing),
            None
        );
    }

    #[test]
    fn body_framing_reads_grpc_web_text() {
        let mut headers = HeaderMap::new();
        assert_eq!(body_framing(&headers), None);
        for (value, want) in [
            ("application/grpc-web-text", Framing::Base64),
            ("Application/GRPC-Web-Text+proto; x=y", Framing::Base64),
            ("application/grpc-web+proto", Framing::Binary),
            ("application/connect+json", Framing::Binary),
        ] {
            headers.insert(CONTENT_TYPE, HeaderValue::from_static(value));
            assert_eq!(body_framing(&headers), Some(want), "{value}");
        }
    }

    #[test]
    fn parse_grpc_status_headers_percent_decodes_message() {
        let mut headers = HeaderMap::new();
        assert_eq!(parse_grpc_status_headers(&headers), None);

        headers.insert("grpc-status", HeaderValue::from_static("5"));
        headers.insert("grpc-message", HeaderValue::from_static("missing%20id%3D7"));
        assert_eq!(
            parse_grpc_status_headers(&headers),
            Some(Err((ErrorCode::NotFound, Some("missing id=7".to_owned()))))
        );

        let mut malformed = HeaderMap::new();
        malformed.insert("grpc-status", HeaderValue::from_static("banana"));
        assert_eq!(
            parse_grpc_status_headers(&malformed),
            Some(Err((
                ErrorCode::Unknown,
                Some("invalid grpc-status".to_owned())
            )))
        );

        // First `grpc-status` and `grpc-message` win in in-body gRPC-Web
        // trailers (matching `HeaderMap::get` and `connectrpc`).
        assert_eq!(
            parse_grpc_web_trailer_payload(b"grpc-status: banana\r\ngrpc-status: 0\r\n"),
            Some(Err((
                ErrorCode::Unknown,
                Some("invalid grpc-status".to_owned())
            )))
        );
        assert_eq!(
            parse_grpc_web_trailer_payload(
                b"grpc-status: 7\r\ngrpc-message: first%20err\r\ngrpc-status: 0\r\ngrpc-message: second%20err\r\n"
            ),
            Some(Err((
                ErrorCode::PermissionDenied,
                Some("first err".to_owned())
            )))
        );

        // Leading signs are rejected (`1*DIGIT` wire ABNF).
        for signed in ["+0", "+5", "-0"] {
            let mut hdrs = HeaderMap::new();
            hdrs.insert("grpc-status", HeaderValue::from_static(signed));
            assert_eq!(
                parse_grpc_status_headers(&hdrs),
                Some(Err((
                    ErrorCode::Unknown,
                    Some("invalid grpc-status".to_owned())
                ))),
                "{signed}"
            );
        }

        // Non-UTF-8 `grpc-status` in a `0x80` trailer still yields `UNKNOWN`,
        // preserves readable `grpc-message`, and beats a later `grpc-status: 0`.
        assert_eq!(
            parse_grpc_web_trailer_payload(
                b"grpc-status: \xff\r\ngrpc-message: bad%20val\r\ngrpc-status: 0\r\n"
            ),
            Some(Err((ErrorCode::Unknown, Some("bad val".to_owned()))))
        );
        assert_eq!(
            parse_grpc_web_trailer_payload(b"grpc-status: \xff\r\n"),
            Some(Err((
                ErrorCode::Unknown,
                Some("invalid grpc-status".to_owned())
            )))
        );
        assert_eq!(
            parse_grpc_web_trailer_payload(
                b"x-junk: \xff\r\ngrpc-status: 0\r\ngrpc-message: caf\xe9\r\n"
            ),
            Some(Ok(()))
        );

        // Raw non-ASCII UTF-8 `grpc-message` bytes are discarded (matching
        // `HeaderValue::to_str`, `connectrpc`, and `libo11y-tonic`), whereas
        // percent-encoded UTF-8 is preserved.
        let mut raw_utf8 = HeaderMap::new();
        raw_utf8.insert("grpc-status", HeaderValue::from_static("13"));
        raw_utf8.insert(
            "grpc-message",
            HeaderValue::from_bytes("café".as_bytes()).expect("hdr"),
        );
        assert_eq!(
            parse_grpc_status_headers(&raw_utf8),
            Some(Err((ErrorCode::Internal, None)))
        );
        assert_eq!(
            parse_grpc_web_trailer_payload(b"grpc-status: 13\r\ngrpc-message: caf\xc3\xa9\r\n"),
            Some(Err((ErrorCode::Internal, None)))
        );
        assert_eq!(
            parse_grpc_web_trailer_payload(b"grpc-status: 13\r\ngrpc-message: caf%C3%A9\r\n"),
            Some(Err((ErrorCode::Internal, Some("café".to_owned()))))
        );
    }

    #[test]
    fn grpc_web_trailer_trims_only_http_ows() {
        // Only HTTP OWS (SP and HTAB) is trimmed in `0x80` trailer lines; a
        // control byte such as form feed (`0x0c`) makes `grpc-status` malformed
        // (`UNKNOWN`) and discards `grpc-message` (`None`).
        assert_eq!(
            parse_grpc_web_trailer_payload(b"grpc-status: \t0 \r\n"),
            Some(Ok(()))
        );
        for bad_status in [
            b"grpc-status: \x0c0\r\n".as_slice(),
            b"grpc-status: 0\x0c\r\n",
            b"grpc-status: 0\r",
            b"grpc-status: 0\r\r\n",
        ] {
            assert_eq!(
                parse_grpc_web_trailer_payload(bad_status),
                Some(Err((
                    ErrorCode::Unknown,
                    Some("invalid grpc-status".to_owned())
                )))
            );
        }
        for bad_msg in [
            b"grpc-status: 13\r\ngrpc-message: \x0cboom\r\n".as_slice(),
            b"grpc-status: 13\r\ngrpc-message: boom\x0c\r\n",
            b"grpc-status: 13\r\ngrpc-message: boom\r",
        ] {
            assert_eq!(
                parse_grpc_web_trailer_payload(bad_msg),
                Some(Err((ErrorCode::Internal, None)))
            );
        }
    }

    #[test]
    fn parses_connect_unary_error_json() {
        let json = br#"{"code":"not_found","message":"no such item"}"#;
        assert_eq!(
            parse_connect_error_json(json),
            Some((ErrorCode::NotFound, Some("no such item".to_owned())))
        );
    }
}
