//! C ABI consumed by the Swift shell. See include/kestrel.h and the FFI
//! contract in ARCHITECTURE.md. Every pointer-taking function is unsafe and
//! documents its contract.

use kestrel_buffer::Buffer;
use std::ffi::{c_char, CStr};

/// Opaque buffer handle.
pub struct KestrelBuffer(Buffer);

/// Returns the core version as a static NUL-terminated string.
#[no_mangle]
pub extern "C" fn kestrel_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr().cast()
}

/// Creates an empty buffer. Free it with kestrel_buffer_free.
#[no_mangle]
pub extern "C" fn kestrel_buffer_new() -> *mut KestrelBuffer {
    Box::into_raw(Box::new(KestrelBuffer(Buffer::new())))
}

/// Frees a buffer.
///
/// # Safety
/// "buf" must come from kestrel_buffer_new and not be used afterwards. Null is a no-op.
#[no_mangle]
pub unsafe extern "C" fn kestrel_buffer_free(buf: *mut KestrelBuffer) {
    if !buf.is_null() {
        drop(unsafe { Box::from_raw(buf) });
    }
}

/// Inserts NUL-terminated UTF-8 "text" at "char_idx". Returns false on a
/// null pointer, invalid UTF-8 or an out-of-range index.
///
/// # Safety
/// "buf" must be a live handle and "text" a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn kestrel_buffer_insert(
    buf: *mut KestrelBuffer,
    char_idx: usize,
    text: *const c_char,
) -> bool {
    if buf.is_null() || text.is_null() {
        return false;
    }
    let buf = unsafe { &mut (*buf).0 };
    let Ok(text) = unsafe { CStr::from_ptr(text) }.to_str() else {
        return false;
    };
    if char_idx > buf.len_chars() {
        return false;
    }
    buf.insert(char_idx, text);
    true
}

/// Number of chars in the buffer, or 0 for null.
///
/// # Safety
/// "buf" must be a live handle or null.
#[no_mangle]
pub unsafe extern "C" fn kestrel_buffer_len_chars(buf: *const KestrelBuffer) -> usize {
    if buf.is_null() {
        0
    } else {
        unsafe { (*buf).0.len_chars() }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn c_abi_roundtrip() {
        let v = unsafe { CStr::from_ptr(kestrel_version()) };
        assert_eq!(v.to_str().unwrap(), env!("CARGO_PKG_VERSION"));
        let b = kestrel_buffer_new();
        unsafe {
            assert!(kestrel_buffer_insert(b, 0, c"héllo".as_ptr()));
            assert!(!kestrel_buffer_insert(b, 99, c"x".as_ptr()));
            assert_eq!(kestrel_buffer_len_chars(b), 5);
            kestrel_buffer_free(b);
        }
    }
}
