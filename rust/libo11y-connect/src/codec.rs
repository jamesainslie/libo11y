//! Incremental base64 decoding for `application/grpc-web-text` bodies and
//! bounded decompression of compressed terminal frames.

use std::io::Read as _;

use http::HeaderMap;

/// Maximum size a compressed terminal frame may decompress to. A larger
/// frame is treated as unreadable, so a hostile peer cannot use a small
/// compressed frame to make the inspector allocate without bound.
pub(crate) const MAX_DECOMPRESSED_BYTES: usize = 64 * 1024;

/// How a response body's bytes encode its envelope frames.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Framing {
    /// Frames are sent as raw bytes.
    Binary,
    /// Frames are base64-encoded, as in `application/grpc-web-text`.
    Base64,
}

/// Compression applied to envelope frames or a unary body, from the
/// response's encoding header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Compression {
    /// No encoding header, or `identity`.
    Identity,
    /// `gzip`.
    Gzip,
    /// Any other codec, such as `zstd` or `br`. Its frames cannot be read.
    Unsupported,
}

impl Compression {
    /// Reads the codec named by the `name` header of `headers`.
    pub(crate) fn from_header(headers: &HeaderMap, name: &str) -> Self {
        let Some(value) = headers.get(name) else {
            return Self::Identity;
        };
        let Ok(value) = value.to_str() else {
            return Self::Unsupported;
        };
        let value = value.trim();
        if value.is_empty() || value.eq_ignore_ascii_case("identity") {
            Self::Identity
        } else if value.eq_ignore_ascii_case("gzip") {
            Self::Gzip
        } else {
            Self::Unsupported
        }
    }

    /// Decompresses `data`, returning `None` when the codec is unsupported,
    /// the data is corrupt, or the output exceeds [`MAX_DECOMPRESSED_BYTES`].
    pub(crate) fn decompress(self, data: &[u8]) -> Option<Vec<u8>> {
        match self {
            Self::Identity => (data.len() <= MAX_DECOMPRESSED_BYTES).then(|| data.to_vec()),
            Self::Gzip => {
                let limit = u64::try_from(MAX_DECOMPRESSED_BYTES)
                    .ok()?
                    .saturating_add(1);
                let mut out = Vec::new();
                flate2::read::GzDecoder::new(data)
                    .take(limit)
                    .read_to_end(&mut out)
                    .ok()?;
                (out.len() <= MAX_DECOMPRESSED_BYTES).then_some(out)
            }
            Self::Unsupported => None,
        }
    }
}

/// Incremental standard-alphabet base64 decoder for
/// `application/grpc-web-text` bodies.
///
/// Input may be split at any byte across calls. ASCII whitespace is
/// ignored, and `=` padding may appear mid-stream, because a gRPC-Web-Text
/// server may encode each frame separately. A padded quantum emits its
/// bytes only once its padding is complete, so the byte a `==` quantum
/// carries is held back until the second `=` arrives, and a padded quantum
/// whose unused bits are not zero is rejected. Any byte outside the
/// alphabet, or padding in the wrong place, marks the decoder failed, after
/// which it decodes nothing.
#[derive(Debug, Default)]
pub(crate) struct Base64Decoder {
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
    pub(crate) fn decode(&mut self, input: &[u8], out: &mut Vec<u8>) -> bool {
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
    pub(crate) fn finish(&mut self) -> bool {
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
pub(crate) mod tests {
    use std::io::Write as _;

    use http::HeaderValue;

    use super::*;

    /// Standard base64 with padding, for building test inputs.
    pub(crate) fn encode(data: &[u8]) -> String {
        const ALPHABET: &[u8; 64] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut out = String::new();
        for chunk in data.chunks(3) {
            let b = [
                chunk[0],
                chunk.get(1).copied().unwrap_or(0),
                chunk.get(2).copied().unwrap_or(0),
            ];
            let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
            for (i, shift) in [18, 12, 6, 0].into_iter().enumerate() {
                if i <= chunk.len() {
                    let idx = usize::try_from((n >> shift) & 0x3f).expect("index");
                    out.push(char::from(ALPHABET[idx]));
                } else {
                    out.push('=');
                }
            }
        }
        out
    }

    fn decode_in_chunks(input: &[u8], size: usize) -> Option<Vec<u8>> {
        let mut dec = Base64Decoder::default();
        let mut out = Vec::new();
        for chunk in input.chunks(size) {
            if !dec.decode(chunk, &mut out) {
                return None;
            }
        }
        Some(out)
    }

    #[test]
    fn decodes_across_every_chunk_boundary() {
        let data: Vec<u8> = (0..=255u8).cycle().take(1000).collect();
        let encoded = encode(&data);
        for size in 1..=9 {
            assert_eq!(
                decode_in_chunks(encoded.as_bytes(), size).as_deref(),
                Some(data.as_slice()),
                "chunk size {size}"
            );
        }
    }

    #[test]
    fn handles_padding_mid_stream_and_whitespace() {
        for (a, b) in [(&b"a"[..], &b"bc"[..]), (b"ab", b"c"), (b"abc", b"de")] {
            let joined = format!("{}\r\n {}", encode(a), encode(b));
            let mut want = a.to_vec();
            want.extend_from_slice(b);
            assert_eq!(
                decode_in_chunks(joined.as_bytes(), 3).as_deref(),
                Some(want.as_slice())
            );
        }
    }

    #[test]
    fn rejects_bytes_outside_the_alphabet_without_panicking() {
        assert_eq!(decode_in_chunks(b"QUJD*", 2), None);
        assert_eq!(decode_in_chunks(b"Q===", 4), None);
        assert_eq!(decode_in_chunks(b"=", 1), None);
        assert_eq!(decode_in_chunks(b"\xff\xfe", 1), None);
    }

    /// Decodes `chunks` in order, returning what was emitted after each
    /// one, or `None` once a chunk is rejected.
    fn emitted_per_chunk(chunks: &[&[u8]]) -> Option<Vec<Vec<u8>>> {
        let mut dec = Base64Decoder::default();
        let mut steps = Vec::new();
        for chunk in chunks {
            let mut out = Vec::new();
            if !dec.decode(chunk, &mut out) {
                return None;
            }
            steps.push(out);
        }
        Some(steps)
    }

    #[test]
    fn a_double_pad_quantum_emits_only_after_its_second_pad() {
        // "QQ==" is "A": nothing is emitted until the second `=`.
        assert_eq!(
            emitted_per_chunk(&[b"QQ", b"=", b"="]),
            Some(vec![vec![], vec![], b"A".to_vec()])
        );
        let mut dec = Base64Decoder::default();
        let mut out = Vec::new();
        assert!(dec.decode(b"QQ=", &mut out));
        assert!(out.is_empty());
        assert!(!dec.finish(), "a missing second pad is truncation");
        assert!(!dec.decode(b"=", &mut out), "failed for good");
        assert!(out.is_empty());
    }

    #[test]
    fn padding_followed_by_data_or_a_third_pad_is_rejected() {
        assert_eq!(emitted_per_chunk(&[b"QQ=", b"Q"]), None);
        assert_eq!(emitted_per_chunk(&[b"QQ=", b"*"]), None);
        assert_eq!(emitted_per_chunk(&[b"QQ==", b"="]), None);
        assert_eq!(emitted_per_chunk(&[b"QUI=", b"="]), None);
    }

    #[test]
    fn padded_quanta_emit_exactly_their_bytes_and_reject_stray_bits() {
        assert_eq!(decode_in_chunks(b"QUI=", 1).as_deref(), Some(&b"AB"[..]));
        assert_eq!(decode_in_chunks(b"QQ==", 1).as_deref(), Some(&b"A"[..]));
        // Non-zero unused bits mean the text is no canonical encoding.
        assert_eq!(decode_in_chunks(b"QR==", 4), None);
        assert_eq!(decode_in_chunks(b"QUJ=", 4), None);
    }

    #[test]
    fn finish_requires_a_quantum_boundary() {
        for (input, complete) in [
            (&b""[..], true),
            (b"QUJD", true),
            (b"QUI=", true),
            (b"QQ==", true),
            (b"QQ=", false),
            (b"QUJDQQ", false),
            (b"Q", false),
            (b"QUJD*", false),
        ] {
            let mut dec = Base64Decoder::default();
            let _ = dec.decode(input, &mut Vec::new());
            assert_eq!(dec.finish(), complete, "{input:?}");
        }
    }

    fn gzip(data: &[u8]) -> Vec<u8> {
        let mut enc = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        enc.write_all(data).expect("write");
        enc.finish().expect("finish")
    }

    #[test]
    fn gzip_decompression_is_bounded() {
        let small = b"{\"error\":{\"code\":\"internal\"}}";
        assert_eq!(
            Compression::Gzip.decompress(&gzip(small)).as_deref(),
            Some(&small[..])
        );
        let bomb = gzip(&vec![b'a'; MAX_DECOMPRESSED_BYTES + 1]);
        assert!(bomb.len() < 1024, "compresses well");
        assert_eq!(Compression::Gzip.decompress(&bomb), None);
        assert_eq!(Compression::Gzip.decompress(b"not gzip"), None);
        assert_eq!(Compression::Unsupported.decompress(small), None);
    }

    #[test]
    fn reads_the_codec_from_the_header() {
        let mut headers = HeaderMap::new();
        assert_eq!(
            Compression::from_header(&headers, "grpc-encoding"),
            Compression::Identity
        );
        for (value, want) in [
            ("identity", Compression::Identity),
            ("GZIP", Compression::Gzip),
            ("zstd", Compression::Unsupported),
            ("br", Compression::Unsupported),
        ] {
            headers.insert("grpc-encoding", HeaderValue::from_static(value));
            assert_eq!(
                Compression::from_header(&headers, "grpc-encoding"),
                want,
                "{value}"
            );
        }
    }
}
