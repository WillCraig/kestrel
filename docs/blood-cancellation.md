# Blood cancellation contract

Kestrel's Blood kernels are synchronous C-ABI functions, so cancellation is
cooperative: the Swift caller owns a cancellation signal, the kernel observes
it between chunks/iterations, and the kernel returns its normal "cancelled"
result rather than being interrupted mid-operation.

## One token in Swift

`KestrelSupport.CancellationToken` is the single implementation used by
`KestrelSearch`, `KestrelGit`, `KestrelSyntax`, and future Blood wrappers
(the old per-module types remain as `public typealias` re-exports so
module-qualified references keep compiling).

- `cancel()` is idempotent and thread-safe.
- `clone()` and copies share one flag.
- `isCancelled` polls the flag.
- `withNativeFlag { pointer in ... }` exposes a stable, aligned
  `UnsafeMutablePointer<UInt32>` for the duration of the closure:
  `0` means running, non-zero means cancelled.

The pointer's storage is allocated separately from Swift value storage and
lives for the token's lifetime, so the address does not move. Swift must keep
the token alive while any FFI call using the pointer is in flight, and **must
not hold the token's lock across an FFI call**.

## C ABI convention for Blood kernels

Long-running or chunked kernels take an optional cancellation flag pointer.
`null` means "no cancellation requested" (callers that do not care pass null),
and kernels must tolerate the pointer being non-null everywhere.

```c
// 0 = keep running, non-zero = cancelled (single aligned 32-bit word).
// The pointer is borrowed for the duration of the call; the caller keeps the
// token alive and never holds a Swift lock while calling.
typedef const uint32_t *kestrel_cancel_flag;

int32_t kestrel_example_scan(
    const uint8_t *input,
    size_t input_len,
    kestrel_cancel_flag cancel,
    /* out parameters ... */);
```

Kernel rules:

1. Read the flag atomically (an aligned 32-bit load) at chunk boundaries and
   inside any unbounded loop. Start checking before/after expensive phases as
   well as per chunk; do not check only once at entry.
2. On cancellation, stop promptly, return a distinct "cancelled" status (or the
   partial count plus a cancelled flag in the out-parameter block) and leave
   caller-owned output buffers in a documented state. Never trap on cancel.
3. Never store the pointer beyond the call, and never read it after returning.
4. Do not call back into Swift while holding or polling the flag; the kernel
   stays free of Swift runtime interaction.
5. Prefer chunked calls (e.g. feed/step ABI) for stateful engines (Buffer,
   Terminal, streaming problem matchers). If the Swift wrapper streams chunks
   to Blood, checking the flag between chunks in Swift plus inside each call is
   enough; the pointer can be passed per call.
6. Header comments and the wrapper README must state which calls are
   cancellable and what a cancelled return means.

## Example wrapper (Swift)

```swift
func runKernel(input: [UInt8], token: CancellationToken) -> KernelResult {
    token.withNativeFlag { flag in
        input.withUnsafeBufferPointer { buf in
            kestrel_example_scan(buf.baseAddress, buf.count, flag, ...)
        }
    }
}
```

If an existing kernel uses a handle/opaque pointer ABI, keep ownership and
mutability rules from that package's README, and pass the cancel flag as a
separate per-call parameter. Cancellation is advisory: callers may pass null,
and a token is never reset once cancelled; create a fresh token for new work.
