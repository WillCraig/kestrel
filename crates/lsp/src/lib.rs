//! LSP client: JSON-RPC framing, request routing and capability handling.

use std::fmt;

/// Frames a JSON-RPC body with an LSP Content-Length header.
pub fn encode_message(body: &str) -> Vec<u8> {
    format!("Content-Length: {}\r\n\r\n{}", body.len(), body).into_bytes()
}

/// Builds a JSON-RPC request body.
pub fn request(id: u64, method: &str, params: serde_json::Value) -> String {
    serde_json::json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params })
        .to_string()
}

#[derive(Debug, PartialEq, Eq)]
pub enum FrameError {
    MissingContentLength,
    InvalidHeader,
    InvalidUtf8,
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for FrameError {}

/// Decodes one framed message from the start of "buf".
///
/// Returns Ok(None) if more bytes are needed, or the body and the number of
/// bytes consumed.
pub fn decode_message(buf: &[u8]) -> Result<Option<(String, usize)>, FrameError> {
    let Some(header_end) = buf.windows(4).position(|w| w == b"\r\n\r\n") else {
        return Ok(None);
    };
    let header = std::str::from_utf8(&buf[..header_end]).map_err(|_| FrameError::InvalidHeader)?;
    let mut len = None;
    for line in header.split("\r\n") {
        let (k, v) = line.split_once(':').ok_or(FrameError::InvalidHeader)?;
        if k.eq_ignore_ascii_case("content-length") {
            len = Some(
                v.trim()
                    .parse::<usize>()
                    .map_err(|_| FrameError::InvalidHeader)?,
            );
        }
    }
    let len = len.ok_or(FrameError::MissingContentLength)?;
    let start = header_end + 4;
    if buf.len() < start + len {
        return Ok(None);
    }
    let body =
        String::from_utf8(buf[start..start + len].to_vec()).map_err(|_| FrameError::InvalidUtf8)?;
    Ok(Some((body, start + len)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_roundtrip_and_partial() {
        let body = request(1, "initialize", serde_json::json!({}));
        let framed = encode_message(&body);
        assert_eq!(decode_message(&framed[..framed.len() - 1]), Ok(None));
        let (decoded, used) = decode_message(&framed).unwrap().unwrap();
        assert_eq!(decoded, body);
        assert_eq!(used, framed.len());
        assert_eq!(
            decode_message(b"Foo: 1\r\n\r\n{}"),
            Err(FrameError::MissingContentLength)
        );
    }
}
