//! kestrel-remote binary. Usage: kestrel-remote --version | --stdio

use kestrel_remote::{handle, VERSION};
use kestrel_remote_proto::{decode, encode, Request};
use std::io::{Read, Write};

fn main() -> std::io::Result<()> {
    let arg = std::env::args().nth(1).unwrap_or_default();
    match arg.as_str() {
        "--version" => {
            println!("kestrel-remote {VERSION}");
            Ok(())
        }
        "--stdio" => serve_stdio(),
        _ => {
            eprintln!("usage: kestrel-remote --version | --stdio");
            std::process::exit(2);
        }
    }
}

/// Serves framed requests on stdin/stdout until EOF.
fn serve_stdio() -> std::io::Result<()> {
    let mut stdin = std::io::stdin().lock();
    let mut stdout = std::io::stdout().lock();
    let mut buf = Vec::new();
    let mut chunk = [0u8; 8192];
    loop {
        let n = stdin.read(&mut chunk)?;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&chunk[..n]);
        loop {
            match decode::<Request>(&buf) {
                Ok(Some((req, used))) => {
                    buf.drain(..used);
                    for resp in handle(&req) {
                        stdout.write_all(&encode(&resp))?;
                    }
                    stdout.flush()?;
                }
                Ok(None) => break,
                Err(e) => {
                    eprintln!("kestrel-remote: {e}");
                    return Ok(());
                }
            }
        }
    }
}
