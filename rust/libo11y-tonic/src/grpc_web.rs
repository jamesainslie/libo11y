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
/// oversized trailer frame, or a `grpc-web-text` body that is not base64,
/// leaves [`Self::status`] empty, so the call reads as missing its status
/// rather than as a success.
pub(crate) struct GrpcWebInspector {
    text: Option<Base64Decoder>,
    state: FrameState,
    status: Option<GrpcStatus>,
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
        }
    }

    /// Feeds the next slice of response body bytes.
    pub(crate) fn feed(&mut self, bytes: &[u8]) {
        if matches!(self.state, FrameState::Done) {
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
            self.state = FrameState::Done;
        }
    }

    /// Returns the status parsed from the trailer frame, once one was read.
    pub(crate) fn status(&self) -> Option<&GrpcStatus> {
        self.status.as_ref()
    }

    fn feed_frames(&mut self, mut bytes: &[u8]) {
        while !bytes.is_empty() {
            match &mut self.state {
                FrameState::Done => return,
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

/// Parses the HTTP/1-style header block of a trailer frame.
fn parse_trailer_block(payload: &[u8]) -> Option<GrpcStatus> {
    let text = std::str::from_utf8(payload).ok()?;
    let mut status = None;
    let mut message = None;
    for line in text.split('\n') {
        let Some((key, value)) = line.trim_end_matches('\r').split_once(':') else {
            continue;
        };
        let key = key.trim();
        if key.eq_ignore_ascii_case("grpc-status") {
            status = Some(value.trim());
        } else if key.eq_ignore_ascii_case("grpc-message") {
            message = Some(value.trim());
        }
    }
    GrpcStatus::from_raw(status?, message)
}

/// Incremental standard-alphabet base64 decoder for
/// `application/grpc-web-text` bodies.
///
/// Input may be split at any byte across calls. ASCII whitespace is
/// ignored, and `=` padding may appear mid-stream, because a server may
/// encode each frame separately. Any other byte outside the alphabet marks
/// the decoder failed, after which it decodes nothing.
#[derive(Debug, Default)]
struct Base64Decoder {
    quantum: u32,
    filled: u8,
    expect_pad: u8,
    failed: bool,
}

impl Base64Decoder {
    /// Decodes `input`, appending to `out`. Returns `false` once the input
    /// has held a byte that is not base64.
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
            if self.expect_pad > 0 {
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

    /// Handles one `=`, flushing a partial quantum.
    fn pad(&mut self, out: &mut Vec<u8>) -> bool {
        match self.filled {
            0 => {
                if self.expect_pad > 0 {
                    self.expect_pad -= 1;
                    return true;
                }
                return false;
            }
            2 => {
                let [_, a, _, _] = (self.quantum << 12).to_be_bytes();
                out.push(a);
                self.expect_pad = 1;
            }
            3 => {
                let [_, a, b, _] = (self.quantum << 6).to_be_bytes();
                out.extend_from_slice(&[a, b]);
                self.expect_pad = 0;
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
        let mut wire = base64(&frame(0x00, b"\x0a\x02hi"));
        wire.extend(base64(&frame(TRAILER_FLAG, b"Grpc-Status: 0\r\n")));
        for chunk in [1, 2, 5, 64] {
            assert_eq!(
                scan(GrpcWebFraming::Text, &wire, chunk),
                Some(GrpcStatus::new(CODE_OK)),
                "chunk {chunk}"
            );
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
