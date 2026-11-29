//! Reads the `grpc-status` of a gRPC-Web response from its `0x80` trailer
//! frame, so [`ServerLayer`](crate::ServerLayer) and
//! [`ClientLayer`](crate::ClientLayer) work on either side of
//! `tonic_web::GrpcWebLayer`.

use http::HeaderMap;
use http::header::CONTENT_TYPE;

use crate::semconv::GrpcStatus;

/// Content type prefix of every gRPC-Web body.
const GRPC_WEB: &str = "application/grpc-web";
/// Content type prefix of base64-encoded gRPC-Web bodies.
const GRPC_WEB_TEXT: &str = "application/grpc-web-text";
/// Size of an envelope header (1 flag byte and a 4-byte big-endian length).
const ENVELOPE_HEADER_LEN: usize = 5;
/// Envelope flag bit marking a gRPC-Web trailer frame.
const TRAILER_FLAG: u8 = 0x80;
/// Envelope flag bit marking a compressed frame.
const COMPRESSED_FLAG: u8 = 0x01;
/// Largest trailer frame buffered and parsed. Message frames of any size are
/// skipped without buffering.
const MAX_TRAILER_BYTES: usize = 16 * 1024;

/// The gRPC-Web framing a response declares in its `Content-Type`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum GrpcWebFraming {
    /// `application/grpc-web` and `application/grpc-web+...`.
    Binary,
    /// `application/grpc-web-text` and `application/grpc-web-text+...`,
    /// base64-encoded.
    Text,
}

impl GrpcWebFraming {
    /// Returns the gRPC-Web framing `headers` declare, or `None` for any
    /// other content type, compared case-insensitively.
    pub(crate) fn from_headers(headers: &HeaderMap) -> Option<Self> {
        let value = headers.get(CONTENT_TYPE)?.to_str().ok()?;
        let media = value.split(';').next().unwrap_or(value).trim();
        if starts_with_ignore_case(media, GRPC_WEB_TEXT) {
            Some(Self::Text)
        } else if starts_with_ignore_case(media, GRPC_WEB) {
            Some(Self::Binary)
        } else {
            None
        }
    }
}

fn starts_with_ignore_case(value: &str, prefix: &str) -> bool {
    value
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix))
        && matches!(value.as_bytes().get(prefix.len()), None | Some(b'+'))
}

enum FrameState {
    Header {
        buf: [u8; ENVELOPE_HEADER_LEN],
        filled: usize,
    },
    Skip {
        remaining: usize,
    },
    Capture {
        remaining: usize,
        buf: Vec<u8>,
    },
    Done,
}

/// Incremental scanner for the `0x80` trailer frame of a gRPC-Web body.
///
/// Body bytes may be split at any point across calls. A compressed or
/// oversized trailer frame, extra decoded bytes after the trailer frame, or a
/// `grpc-web-text` body that is not base64 leaves [`Self::status`] empty, so
/// the call reads as missing its status rather than as a success. Bytes after
/// a trailer frame are still checked, and any extra decoded frame bytes, any
/// byte outside the base64 alphabet, or a truncated quantum at
/// [`Self::on_eof`] clears a status already read.
pub(crate) struct GrpcWebInspector {
    text: Option<Base64Decoder>,
    state: FrameState,
    status: Option<GrpcStatus>,
    saw_body_bytes: bool,
}

impl GrpcWebInspector {
    pub(crate) fn new(framing: GrpcWebFraming) -> Self {
        Self {
            text: (framing == GrpcWebFraming::Text).then(Base64Decoder::default),
            state: FrameState::Header {
                buf: [0; ENVELOPE_HEADER_LEN],
                filled: 0,
            },
            status: None,
            saw_body_bytes: false,
        }
    }

    /// Feeds the next slice of response body bytes.
    pub(crate) fn feed(&mut self, bytes: &[u8]) {
        if !bytes.is_empty() {
            self.saw_body_bytes = true;
        }
        // Once a trailer frame is read, keep validating later bytes so that
        // extra frames or malformed base64 after it fail closed.
        if matches!(self.state, FrameState::Done) && self.status.is_none() {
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
            self.invalidate();
        }
    }

    /// Records that the body ended. A `grpc-web-text` body that ends
    /// mid-quantum, or with a `==` quantum missing its second `=`, is
    /// truncated, so no status it seemed to carry counts.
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
    /// `grpc-status` can settle the call.
    pub(crate) const fn can_accept_http_trailers(&self) -> bool {
        matches!(self.state, FrameState::Header { filled: 0, .. })
    }

    /// Returns the status parsed from the trailer frame, once one was read.
    pub(crate) fn status(&self) -> Option<&GrpcStatus> {
        self.status.as_ref()
    }

    /// Discards any status read: nothing in the body can be trusted.
    pub(crate) fn invalidate(&mut self) {
        self.saw_body_bytes = true;
        self.status = None;
        self.state = FrameState::Done;
    }

    fn feed_frames(&mut self, mut bytes: &[u8]) {
        while !bytes.is_empty() {
            match &mut self.state {
                FrameState::Done => {
                    // A trailer frame must end the stream; any decoded bytes
                    // after it invalidate the status.
                    self.invalidate();
                    return;
                }
                FrameState::Header { buf, filled } => {
                    let take = bytes.len().min(ENVELOPE_HEADER_LEN - *filled);
                    buf[*filled..*filled + take].copy_from_slice(&bytes[..take]);
                    *filled += take;
                    bytes = &bytes[take..];
                    if *filled < ENVELOPE_HEADER_LEN {
                        continue;
                    }
                    let flags = buf[0];
                    let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]);
                    let len = usize::try_from(len).unwrap_or(usize::MAX);
                    if flags & TRAILER_FLAG != 0 {
                        if flags & COMPRESSED_FLAG != 0 || len > MAX_TRAILER_BYTES {
                            // Unreadable: the status stays unknown.
                            self.state = FrameState::Done;
                        } else if len == 0 {
                            self.finish(&[]);
                        } else {
                            self.state = FrameState::Capture {
                                remaining: len,
                                buf: Vec::with_capacity(len.min(1024)),
                            };
                        }
                    } else if len == 0 {
                        *filled = 0;
                    } else {
                        self.state = FrameState::Skip { remaining: len };
                    }
                }
                FrameState::Skip { remaining } => {
                    let take = bytes.len().min(*remaining);
                    *remaining -= take;
                    bytes = &bytes[take..];
                    if *remaining == 0 {
                        self.state = FrameState::Header {
                            buf: [0; ENVELOPE_HEADER_LEN],
                            filled: 0,
                        };
                    }
                }
                FrameState::Capture { remaining, buf } => {
                    let take = bytes.len().min(*remaining);
                    buf.extend_from_slice(&bytes[..take]);
                    *remaining -= take;
                    bytes = &bytes[take..];
                    if *remaining == 0 {
                        let payload = std::mem::take(buf);
                        self.finish(&payload);
                    }
                }
            }
        }
    }

    fn finish(&mut self, payload: &[u8]) {
        self.status = parse_trailer_block(payload);
        self.state = FrameState::Done;
    }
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

/// Parses the HTTP/1-style header block of a trailer frame from raw bytes.
///
/// Scanning lines on bytes rather than decoding the whole block as UTF-8
/// ensures a present non-UTF-8 `grpc-status` still yields `Some(UNKNOWN)`
/// (preserving any readable ASCII `grpc-message` and overriding later
/// `grpc-status` lines, HTTP fallbacks, or pre-EOF drop cancellation), and
/// that non-UTF-8 bytes in unrelated headers or `grpc-message` do not hide a
/// valid status.
fn parse_trailer_block(payload: &[u8]) -> Option<GrpcStatus> {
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
        let value = trim_ows(&line[colon + 1..]);
        if key.eq_ignore_ascii_case(b"grpc-status") {
            if status.is_none() {
                status = Some(value);
            }
        } else if key.eq_ignore_ascii_case(b"grpc-message") && message.is_none() {
            message = Some(value);
        }
    }
    let status = status?;
    let message = message.and_then(visible_ascii);
    Some(GrpcStatus::from_raw(
        visible_ascii(status).unwrap_or(""),
        message,
    ))
}

/// Incremental standard-alphabet base64 decoder for
/// `application/grpc-web-text` bodies.
///
/// Input may be split at any byte across calls. ASCII whitespace is
/// ignored, and `=` padding may appear mid-stream, because a server may
/// encode each frame separately. A padded quantum emits its
/// bytes only once its padding is complete, so the byte a `==` quantum
/// carries is held back until the second `=` arrives, and a padded quantum
/// whose unused bits are not zero is rejected. Any byte outside the
/// alphabet, or padding in the wrong place, marks the decoder failed, after
/// which it decodes nothing.
#[derive(Debug, Default)]
struct Base64Decoder {
    quantum: u32,
    filled: u8,
    /// The byte of a two-sextet quantum whose first `=` has arrived,
    /// emitted only when the second `=` completes it.
    pending: Option<u8>,
    failed: bool,
}

impl Base64Decoder {
    /// Decodes `input`, appending the decoded bytes to `out`. Returns
    /// `false` once the input has held a byte that is not base64.
    fn decode(&mut self, input: &[u8], out: &mut Vec<u8>) -> bool {
        if self.failed {
            return false;
        }
        for &byte in input {
            if matches!(byte, b' ' | b'\t' | b'\r' | b'\n' | 0x0c) {
                continue;
            }
            if byte == b'=' {
                if !self.pad(out) {
                    self.failed = true;
                    return false;
                }
                continue;
            }
            if self.pending.is_some() {
                self.failed = true;
                return false;
            }
            let Some(value) = sextet(byte) else {
                self.failed = true;
                return false;
            };
            self.quantum = (self.quantum << 6) | u32::from(value);
            self.filled += 1;
            if self.filled == 4 {
                let [_, a, b, c] = self.quantum.to_be_bytes();
                out.extend_from_slice(&[a, b, c]);
                self.quantum = 0;
                self.filled = 0;
            }
        }
        true
    }

    /// Reports whether the input ended on a quantum boundary: not failed,
    /// with no partial quantum and no `==` quantum missing its second `=`.
    /// A body that ends any other way is truncated or malformed, so the
    /// decoder is marked failed.
    fn finish(&mut self) -> bool {
        let complete = !self.failed && self.filled == 0 && self.pending.is_none();
        if !complete {
            self.failed = true;
        }
        complete
    }

    /// Handles one `=`. Returns `false` when the padding cannot end a
    /// quantum, exceeds the required pad count, or follows unused bits that
    /// are not zero.
    fn pad(&mut self, out: &mut Vec<u8>) -> bool {
        match self.filled {
            // The second `=` of a `==` quantum completes it.
            0 => match self.pending.take() {
                Some(a) => {
                    out.push(a);
                    return true;
                }
                None => return false,
            },
            // Two sextets carry one byte and four unused bits.
            2 => {
                if self.quantum & 0x0f != 0 {
                    return false;
                }
                let [_, a, _, _] = (self.quantum << 12).to_be_bytes();
                self.pending = Some(a);
            }
            // Three sextets carry two bytes and two unused bits.
            3 => {
                if self.quantum & 0x03 != 0 {
                    return false;
                }
                let [_, a, b, _] = (self.quantum << 6).to_be_bytes();
                out.extend_from_slice(&[a, b]);
            }
            _ => return false,
        }
        self.quantum = 0;
        self.filled = 0;
        true
    }
}

/// Returns the 6-bit value of a standard base64 alphabet byte.
const fn sextet(byte: u8) -> Option<u8> {
    match byte {
        b'A'..=b'Z' => Some(byte - b'A'),
        b'a'..=b'z' => Some(byte - b'a' + 26),
        b'0'..=b'9' => Some(byte - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use http::HeaderValue;

    use super::*;
    use crate::semconv::{CODE_INTERNAL, CODE_NOT_FOUND, CODE_OK, CODE_UNKNOWN};

    fn frame(flags: u8, payload: &[u8]) -> Vec<u8> {
        let mut out = vec![flags];
        out.extend_from_slice(&u32::try_from(payload.len()).expect("len").to_be_bytes());
        out.extend_from_slice(payload);
        out
    }

    fn base64(data: &[u8]) -> Vec<u8> {
        const ALPHABET: &[u8; 64] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut out = Vec::new();
        for chunk in data.chunks(3) {
            let b = [
                chunk[0],
                chunk.get(1).copied().unwrap_or(0),
                chunk.get(2).copied().unwrap_or(0),
            ];
            let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
            for (i, shift) in [18, 12, 6, 0].into_iter().enumerate() {
                if i <= chunk.len() {
                    out.push(ALPHABET[usize::try_from((n >> shift) & 0x3f).expect("idx")]);
                } else {
                    out.push(b'=');
                }
            }
        }
        out
    }

    fn scan(framing: GrpcWebFraming, wire: &[u8], chunk: usize) -> Option<GrpcStatus> {
        let mut inspector = GrpcWebInspector::new(framing);
        for part in wire.chunks(chunk) {
            inspector.feed(part);
        }
        inspector.on_eof();
        inspector.status().cloned()
    }

    #[test]
    fn reads_binary_trailer_frames_across_chunks() {
        let mut wire = frame(0x00, &vec![b'm'; 20 * 1024]);
        wire.extend(frame(
            TRAILER_FLAG,
            b"grpc-status: 5\r\ngrpc-message: item%20gone\r\n",
        ));
        for chunk in [1, 3, 7, 4096] {
            assert_eq!(
                scan(GrpcWebFraming::Binary, &wire, chunk),
                Some(GrpcStatus::with_message(CODE_NOT_FOUND, "item gone")),
                "chunk {chunk}"
            );
        }
    }

    #[test]
    fn reads_text_trailer_frames_with_padding_between_frames() {
        // 5-byte header + 5-byte payload = 10 bytes (mod 3 == 1 -> "=="),
        // 5-byte header + 6-byte payload = 11 bytes (mod 3 == 2 -> "=").
        for (payload, want_pad) in [(&b"12345"[..], &b"=="[..]), (&b"123456"[..], &b"="[..])] {
            let first = base64(&frame(0x00, payload));
            assert!(
                first.ends_with(want_pad),
                "expected {want_pad:?} padding in {first:?}"
            );
            let mut wire = first;
            wire.extend(base64(&frame(TRAILER_FLAG, b"Grpc-Status: 0\r\n")));
            for chunk in [1, 2, 5, 64] {
                assert_eq!(
                    scan(GrpcWebFraming::Text, &wire, chunk),
                    Some(GrpcStatus::new(CODE_OK)),
                    "payload len {}, chunk {chunk}",
                    payload.len()
                );
            }
        }
    }

    #[test]
    fn unreadable_trailers_leave_the_status_unknown() {
        let compressed = frame(TRAILER_FLAG | COMPRESSED_FLAG, b"\x1f\x8b opaque");
        assert_eq!(scan(GrpcWebFraming::Binary, &compressed, 64), None);
        let oversized = frame(TRAILER_FLAG, &vec![b'a'; MAX_TRAILER_BYTES + 1]);
        assert_eq!(scan(GrpcWebFraming::Binary, &oversized, 64), None);
        assert_eq!(scan(GrpcWebFraming::Text, b"%%%not base64", 4), None);
        assert_eq!(scan(GrpcWebFraming::Binary, &frame(0x00, b"msg"), 2), None);
        let no_status = frame(TRAILER_FLAG, b"x-other: 1\r\n");
        assert_eq!(scan(GrpcWebFraming::Binary, &no_status, 64), None);
        // First `grpc-status` and `grpc-message` win (matching
        // `HeaderMap::get`), so a malformed or error status followed by `0`
        // never reads OK, and a later message does not overwrite the first.
        let bad_first = frame(TRAILER_FLAG, b"grpc-status: banana\r\ngrpc-status: 0\r\n");
        assert_eq!(
            scan(GrpcWebFraming::Binary, &bad_first, 64),
            Some(GrpcStatus::with_message(
                CODE_UNKNOWN,
                "invalid grpc-status"
            ))
        );
        let err_first = frame(
            TRAILER_FLAG,
            b"grpc-status: 5\r\ngrpc-message: first%20err\r\ngrpc-status: 0\r\ngrpc-message: second%20err\r\n",
        );
        assert_eq!(
            scan(GrpcWebFraming::Binary, &err_first, 64),
            Some(GrpcStatus::with_message(CODE_NOT_FOUND, "first err"))
        );
        let non_utf8_status = frame(
            TRAILER_FLAG,
            b"grpc-status: \xff\r\ngrpc-message: bad%20val\r\ngrpc-status: 0\r\n",
        );
        assert_eq!(
            scan(GrpcWebFraming::Binary, &non_utf8_status, 64),
            Some(GrpcStatus::with_message(CODE_UNKNOWN, "bad val"))
        );
        let non_utf8_no_msg = frame(TRAILER_FLAG, b"grpc-status: \xff\r\n");
        assert_eq!(
            scan(GrpcWebFraming::Binary, &non_utf8_no_msg, 64),
            Some(GrpcStatus::with_message(
                CODE_UNKNOWN,
                "invalid grpc-status"
            ))
        );
        let non_utf8_msg_ok = frame(
            TRAILER_FLAG,
            b"x-junk: \xff\r\ngrpc-status: 0\r\ngrpc-message: caf\xe9\r\n",
        );
        assert_eq!(
            scan(GrpcWebFraming::Binary, &non_utf8_msg_ok, 64),
            Some(GrpcStatus::new(CODE_OK))
        );
        // Raw non-ASCII UTF-8 `grpc-message` is discarded (matching
        // `HeaderValue::to_str`); percent-encoded UTF-8 is preserved.
        let raw_utf8_msg = frame(
            TRAILER_FLAG,
            b"grpc-status: 13\r\ngrpc-message: caf\xc3\xa9\r\n",
        );
        assert_eq!(
            scan(GrpcWebFraming::Binary, &raw_utf8_msg, 64),
            Some(GrpcStatus::new(CODE_INTERNAL))
        );
        let pct_utf8_msg = frame(
            TRAILER_FLAG,
            b"grpc-status: 13\r\ngrpc-message: caf%C3%A9\r\n",
        );
        assert_eq!(
            scan(GrpcWebFraming::Binary, &pct_utf8_msg, 64),
            Some(GrpcStatus::with_message(CODE_INTERNAL, "café"))
        );
        // Only HTTP OWS (SP and HTAB) is trimmed in `0x80` trailer lines; a
        // control byte such as form feed (`0x0c`) makes `grpc-status` malformed
        // (`UNKNOWN`) and discards `grpc-message` (`None`).
        let ows_ok = frame(TRAILER_FLAG, b"grpc-status: \t0 \r\n");
        assert_eq!(
            scan(GrpcWebFraming::Binary, &ows_ok, 64),
            Some(GrpcStatus::new(CODE_OK))
        );
        for bad_status in [
            b"grpc-status: \x0c0\r\n".as_slice(),
            b"grpc-status: 0\x0c\r\n",
            b"grpc-status: 0\r",
            b"grpc-status: 0\r\r\n",
        ] {
            let wire = frame(TRAILER_FLAG, bad_status);
            assert_eq!(
                scan(GrpcWebFraming::Binary, &wire, 64),
                Some(GrpcStatus::with_message(
                    CODE_UNKNOWN,
                    "invalid grpc-status"
                ))
            );
        }
        for bad_msg in [
            b"grpc-status: 13\r\ngrpc-message: \x0cboom\r\n".as_slice(),
            b"grpc-status: 13\r\ngrpc-message: boom\x0c\r\n",
            b"grpc-status: 13\r\ngrpc-message: boom\r",
        ] {
            let wire = frame(TRAILER_FLAG, bad_msg);
            assert_eq!(
                scan(GrpcWebFraming::Binary, &wire, 64),
                Some(GrpcStatus::new(CODE_INTERNAL))
            );
        }
    }

    /// Scans a `grpc-web-text` body fed as `chunks`, then ends it.
    fn scan_text(chunks: &[&[u8]]) -> Option<GrpcStatus> {
        let mut inspector = GrpcWebInspector::new(GrpcWebFraming::Text);
        for chunk in chunks {
            inspector.feed(chunk);
        }
        inspector.on_eof();
        inspector.status().cloned()
    }

    #[test]
    fn text_status_waits_for_complete_padding_and_fails_closed() {
        // A 19-byte frame, so its base64 text ends in `==`.
        let text = base64(&frame(TRAILER_FLAG, b"grpc-status: 0"));
        assert!(text.ends_with(b"=="));
        let (head, last) = text.split_at(text.len() - 1);
        let ok = Some(GrpcStatus::new(CODE_OK));

        // Split `==`: the frame completes only with the second `=`.
        let mut inspector = GrpcWebInspector::new(GrpcWebFraming::Text);
        inspector.feed(head);
        assert_eq!(inspector.status(), None);
        inspector.feed(last);
        assert_eq!(inspector.status(), ok.as_ref());
        inspector.on_eof();
        assert_eq!(inspector.status(), ok.as_ref());

        assert_eq!(scan_text(&[&text]), ok);
        assert_eq!(scan_text(&[&text, b"\r\n"]), ok);
        // Truncated right after the first `=`.
        assert_eq!(scan_text(&[head]), None);
        // An invalid byte after the first `=`.
        assert_eq!(scan_text(&[head, b"Q"]), None);
        assert_eq!(scan_text(&[head, b"!"]), None);
        // An incomplete quantum, a byte outside the alphabet, or another
        // decoded frame after a complete trailer frame all fail closed.
        assert_eq!(scan_text(&[&text, b"QQ"]), None);
        assert_eq!(scan_text(&[&text, b"!"]), None);
        let extra = frame(0x00, b"after");
        assert_eq!(scan_text(&[&text, &base64(&extra)]), None);
        let mut bin_trailing = frame(TRAILER_FLAG, b"grpc-status: 0");
        bin_trailing.extend_from_slice(&extra);
        assert_eq!(scan(GrpcWebFraming::Binary, &bin_trailing, 7), None);
    }

    #[test]
    fn base64_padding_is_strict() {
        let decode = |chunks: &[&[u8]]| {
            let mut dec = Base64Decoder::default();
            let mut out = Vec::new();
            let ok = chunks.iter().all(|c| dec.decode(c, &mut out));
            (ok && dec.finish()).then_some(out)
        };
        assert_eq!(decode(&[b"QQ", b"=", b"="]), Some(b"A".to_vec()));
        assert_eq!(decode(&[b"QUI="]), Some(b"AB".to_vec()));
        assert_eq!(decode(&[b"QQ="]), None);
        assert_eq!(decode(&[b"QQ=", b"Q"]), None);
        assert_eq!(decode(&[b"QQ==", b"="]), None);
        assert_eq!(decode(&[b"QR=="]), None, "non-zero unused bits");
        assert_eq!(decode(&[b"QUJ="]), None, "non-zero unused bits");
        assert_eq!(decode(&[b"QUJDQQ"]), None, "partial quantum");

        let mut dec = Base64Decoder::default();
        let mut out = Vec::new();
        assert!(dec.decode(b"QQ=", &mut out));
        assert!(out.is_empty(), "the byte waits for the second pad");
    }

    #[test]
    fn out_of_range_codes_read_unknown() {
        let wire = frame(TRAILER_FLAG, b"grpc-status: 99\r\n");
        assert_eq!(
            scan(GrpcWebFraming::Binary, &wire, 64).map(|s| s.code),
            Some(CODE_UNKNOWN)
        );
        let wire = frame(TRAILER_FLAG, b"grpc-status: 13\r\n");
        assert_eq!(
            scan(GrpcWebFraming::Binary, &wire, 64).map(|s| s.code),
            Some(CODE_INTERNAL)
        );
    }

    #[test]
    fn detects_grpc_web_content_types() {
        let mut headers = HeaderMap::new();
        assert_eq!(GrpcWebFraming::from_headers(&headers), None);
        for (value, want) in [
            ("application/grpc-web", Some(GrpcWebFraming::Binary)),
            ("application/grpc-web+proto", Some(GrpcWebFraming::Binary)),
            ("Application/GRPC-Web-Text", Some(GrpcWebFraming::Text)),
            (
                "application/grpc-web-text+proto; charset=utf-8",
                Some(GrpcWebFraming::Text),
            ),
            ("application/grpc", None),
            ("text/html", None),
        ] {
            headers.insert(CONTENT_TYPE, HeaderValue::from_static(value));
            assert_eq!(GrpcWebFraming::from_headers(&headers), want, "{value}");
        }
    }
}
