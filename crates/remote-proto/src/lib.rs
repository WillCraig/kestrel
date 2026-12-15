//! Wire protocol for kestrel-remote: length-prefixed JSON frames.
//!
//! Frame = 4-byte big-endian length + UTF-8 JSON. See ARCHITECTURE.md.

use serde::{de::DeserializeOwned, Deserialize, Serialize};

pub const PROTOCOL_VERSION: u32 = 0;
/// Frames larger than this are rejected.
pub const MAX_FRAME: usize = 16 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Request {
    Ping {
        id: u64,
    },
    Exec {
        id: u64,
        program: String,
        args: Vec<String>,
        cwd: Option<String>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Stream {
    Stdout,
    Stderr,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Response {
    Pong {
        id: u64,
        protocol: u32,
        version: String,
    },
    Output {
        id: u64,
        stream: Stream,
        data: String,
    },
    Exit {
        id: u64,
        code: i32,
    },
    Error {
        id: u64,
        message: String,
    },
}

#[derive(Debug)]
pub enum DecodeError {
    TooLarge(usize),
    Json(serde_json::Error),
}

impl std::fmt::Display for DecodeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DecodeError::TooLarge(n) => write!(f, "frame of {n} bytes exceeds limit"),
            DecodeError::Json(e) => write!(f, "invalid frame json: {e}"),
        }
    }
}

impl std::error::Error for DecodeError {}

/// Encodes a message as one frame.
pub fn encode<T: Serialize>(msg: &T) -> Vec<u8> {
    let json = serde_json::to_vec(msg).expect("protocol types always serialize");
    let mut out = Vec::with_capacity(4 + json.len());
    out.extend_from_slice(&(json.len() as u32).to_be_bytes());
    out.extend_from_slice(&json);
    out
}

/// Decodes one frame from the start of "buf". Ok(None) means more bytes are needed.
pub fn decode<T: DeserializeOwned>(buf: &[u8]) -> Result<Option<(T, usize)>, DecodeError> {
    if buf.len() < 4 {
        return Ok(None);
    }
    let len = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
    if len > MAX_FRAME {
        return Err(DecodeError::TooLarge(len));
    }
    if buf.len() < 4 + len {
        return Ok(None);
    }
    let msg = serde_json::from_slice(&buf[4..4 + len]).map_err(DecodeError::Json)?;
    Ok(Some((msg, 4 + len)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_roundtrip() {
        let req = Request::Exec {
            id: 7,
            program: "cargo".into(),
            args: vec!["build".into()],
            cwd: None,
        };
        let bytes = encode(&req);
        assert!(decode::<Request>(&bytes[..3]).unwrap().is_none());
        let (back, used): (Request, usize) = decode(&bytes).unwrap().unwrap();
        assert_eq!(back, req);
        assert_eq!(used, bytes.len());
    }
}
