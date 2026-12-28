# KestrelBufferBlood

Blood port of the KestrelBuffer rope/index/load byte-scan core:
chunk scalar info, char/byte/UTF-16 index conversions, line-start index,
anchor transforms, encoding/BOM detection, UTF-8/UTF-16/UTF-32 decoding,
line-ending counting, chunk boundary selection, and UTF-16/32 write-back
encoding. Package name `kestrel.buffer`, FFI prefix `kestrel_buffer_*`,
xcframework `KestrelBufferBlood.xcframework` (build with
`Packages/KestrelBufferBlood/build-xcframework.sh`). The modulemap and
generated header ship under a `KestrelBufferBlood/` subdirectory of each
slice's Headers: a flat `module.modulemap` collides with the one in
`KestrelEngineBlood.xcframework` in SwiftPM's shared include directory
("Multiple commands produce .../include/module.modulemap").

## Ownership / FFI contract (explicit)

Blood 0.0.24 external packages cannot mint opaque heap handles: there is
no public address-of for `Box`/`Vec` storage, `std.rt` raw-pointer helpers
are unbound outside the std package, and mutable globals are rejected.
`Shared<T>` exists but is linear and fork-scoped. A stateful
Blood-owned rope handle is therefore not implementable against this
toolchain, so the contract is stateless:

- **Swift owns storage lifetime.** `RopeStorage` (final class) keeps the
  chunk directory `[(bytes, charCount, utf16Count)]`; copy-on-write
  snapshots (`isKnownUniquelyReferenced` + directory copy) behave exactly
  as the original Swift implementation, with no chunk-byte copies on
  snapshot.
- **Blood owns every byte scan.** All exports are pure functions over
  caller-owned `[u8]`/`[u64]` slices passed as (ptr, len) — zero-copy.
  Within-chunk conversions receive the single relevant chunk (≤16 KiB) by
  pointer; directory location receives cached per-chunk metadata arrays.
- **No state between calls.** Decoder carries (incomplete UTF-8 tail, odd
  UTF-16 byte, pending high surrogate, partial UTF-32 unit) are explicit
  values threaded by the Swift adapter structs, mirroring the original
  decoder fields one-to-one.
- **Threading.** Blood exports keep no state and take no locks, so they
  are reentrant and safe on any thread; the Swift wrapper holds no lock
  across FFI (it holds none at all). Thread ownership of a `Buffer`
  value itself is unchanged from the Swift original (value semantics via
  CoW storage; concurrent mutation of one buffer from multiple threads
  was never supported).
- **Output buffers.** Decode/line-start exports return the full needed
  length; Swift retries once with a larger slice when truncated (same
  pattern as `KestrelRegex` compile). Encode exports write at most the
  passed capacity and never split a scalar, preserving the 8 KiB
  write-back scratch flush semantics.

What remains Swift: chunk-directory surgery (insert/delete split +
coalesce in `RopeStorage.insert/delete`), which is pure container
manipulation over the Blood scan primitives. Moving it behind a handle
waits on opaque-handle support in Blood.
