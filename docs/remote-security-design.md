# Remote security design: SSH carrier + interim token floor

> **Superseded (2026-12-30).** This document describes the pre-rescope Rust
> `kestrel-core` era (SSH carrier + plaintext TCP + interim token floor). The
> **shipped** office-appliance model is pure Swift: **TCP + daemon token only**
> (no SSH transport, no in-app Git). Read [README.md](../README.md) ("Remote
> workspaces", security posture) and
> [office-appliance-plan.md](office-appliance-plan.md) (P3C) for what is on
> `main` today. Token-handshake ideas in §3.1 informed the Swift daemon, but
> file paths, crates, and SSH-carrier plans below are historical — do not
> implement from this doc without re-verifying against the Swift tree.

Design only — no implementation in this change. Wave 2 implements from this
document slice by slice (§5).

- Shell: WillCraig/kestrel at `0fa6e47` ("Bump core pin to d2a4c06 … (#55)")
- Core: WillCraig/kestrel-core, shell pin `d2a4c0634412f33352f2bc081a52d2e4e078422e`
  (`shell/scripts/build-core-xcframework.sh`, `CORE_REF`)
- Grounded in: shell `Sources/Kestrel/Remote/*`, `Sources/Kestrel/Tasks/RemoteFrameChannel.swift`,
  `Sources/Kestrel/Bridge/CoreRemoteWorkspace.swift`; core `crates/remote`
  (`src/client/*`, `src/main.rs`, `src/cli.rs`), `crates/remote-proto`
  (`src/lib.rs`, `src/v1/{mod,handshake}.rs`), `crates/capi/src/{remote,git}.rs`,
  `crates/git/src/transport.rs`. Every load-bearing claim below cites the file
  that backs it; re-verify against the pin before implementing a slice.

## 1. Problem (verified in code)

| # | Finding | Evidence |
|---|---------|----------|
| F1 | The live carrier is plaintext `NWConnection` TCP to `host:effectiveDaemonPort` (default 7899). No TLS, no auth: `Hello` is the first bytes sent. | `Remote/TCPRemoteFrameChannel.swift` (`NWConnection(host:port:using:.tcp)`, 15 s connect timeout, pre-ready frames buffered Swift-side); `RemoteDaemonClient.defaultPort = 7899` |
| F2 | The app's own recovery copy tells users to expose the daemon on all interfaces: `socat TCP-LISTEN:<port>,fork EXEC:"kestrel-remote --stdio --root <folder>"` (no `bind=`). Same command in `README.md` "Remote workspaces". | `Remote/RemoteConnectionTester.swift` (`LiveRemoteConnectionTester`, unreachable detail); `README.md` |
| F3 | Anyone who can reach that port gets the daemon's full surface inside its `--root`s: `FsRead`/`FsWrite`/`FsList`/… and `Exec`/`PtyOpen`/`LspSpawn` with the daemon user's privileges. Root confinement (`crates/remote/src/roots.rs`, `DaemonFs`) limits *where*, not *who*. With no `--root`, `Exec`/PTY/LSP cwds are unrestricted (startup warning only). | `crates/remote/src/main.rs` (`serve_stdio`, capability gate), `src/cli.rs` (HELP) |
| F4 | Host settings look like SSH credentials but are unused on the wire. `RemoteHost` carries SSH `port` (22), `username`, `keyID`, and a separate `daemonPort`; the form *requires* a key (`RemoteHostValidation.errors(for:)` appends "Choose an SSH key for this host."), yet `LiveRemoteConnectionTester.test` discards the key (`_ = key`) and dials `host:effectiveDaemonPort`. The daemon-port field is the only setting the TCP path reads. | `Remote/RemoteHost.swift`, `Remote/AddRemoteHostView.swift`, `Remote/RemoteConnectionTester.swift` |
| F5 | Ed25519 identities are generated/imported competently and then never used. CryptoKit generation + strict OpenSSH import (`Ed25519OpenSSH.swift`), Keychain-only private keys (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, non-synchronizable, `Remote/SSHIdentity.swift`), metadata in `UserDefaults` (`Remote/RemoteHostStore.swift`). `loadPrivateKeyPEM(for:)` has **no production caller** — only tests (`Tests/KestrelTests/RemoteTests.swift`). | `Remote/{Ed25519OpenSSH,SSHIdentity,RemoteHostStore}.swift` |
| F6 | The core already contains a complete russh SSH *client* — connect + public-key auth, host-key verifiers, framed `DaemonChannel`, daemon bootstrap/upload — but the C ABI does not expose it. `crates/capi/src/remote.rs` is a pure frame bridge ("the engine performs no I/O": builders → frame bytes, `feed_frame` → events). `kestrel-capi` does not even depend on `kestrel-remote` at runtime (dev-dependency only, for shuttle tests). | `crates/remote/src/client/{mod,config,transport,channel,bootstrap,known_hosts}.rs`; `crates/capi/Cargo.toml`; `crates/capi/src/remote.rs` module docs |
| F7 | The git ABI *does* expose SSH callbacks (`kestrel_git_set_ssh_callback` → `SshAuthProvider::{private_key, check_host_key}` in `crates/capi/src/git.rs` / `crates/git/src/transport.rs`), and git's transport already runs a russh worker thread (current-thread tokio, bounded mpsc bridges) on iOS. But the shell installs neither git callback — it never calls `kestrel_git_*` at all (Source Control is a Swift mirror). So there is no existing Swift-side callback plumbing to reuse; the precedent is core-side shape only. | `crates/capi/include/kestrel.h` (`KestrelGitSshKeyCallback`, `KestrelGitSshHostKeyCallback`); `crates/git/src/transport.rs` (`ssh_connect`); `rg kestrel_git shell/Sources` → no hits |
| F8 | Protocol is **not** v1-only any more, and the shell is split-brain about it. Core `PROTOCOL_VERSION = 2`, accepting majors `1..=2` (`negotiate_protocol` returns the client's major as-is in range). The workspace path negotiates 2 (core `kestrel_remote_hello` asks for 2). The task path hand-rolls `Hello` at protocol **1**, id 0 (`RemoteHelloFrame`). `RemoteProto.protocolVersion = 1` claims to mirror `PROTOCOL_VERSION` — it doesn't. | `crates/remote-proto/src/lib.rs`; `crates/capi/src/remote.rs` (`kestrel_remote_hello` docs); `Tasks/RemoteFrameChannel.swift`; `Remote/RemoteProto.swift` |
| F9 | The daemon binary has **no TCP listener**. `kestrel-remote --stdio` serves framed requests on stdin/stdout until EOF (`crates/remote/src/main.rs`). TCP exposure exists only because socat bridges a socket to that stdio. The same binary is what an SSH `exec` channel launches — the carrier changes the byte pipe, never the daemon. | `crates/remote/src/main.rs`, `src/cli.rs` (`--stdio` mode) |
| F10 | `ensure_daemon` (bootstrap: `uname -sm` → optional binary upload via `cat >` → `exec <bin> --stdio [--root …]` → `Hello` id 1) expects caller-supplied `DaemonBinary` bytes (`include_bytes!` in the crate example). The shell bundle ships **no** daemon binaries (XCFramework only; `project.yml` links `Frameworks/KestrelCore.xcframework`). Any carrier design must decide how the daemon gets on the host. | `crates/remote/src/client/{bootstrap,mod}.rs`; `shell/project.yml`, `shell/scripts/build-core-xcframework.sh` |

Threat model in one sentence: today, network reachability of one TCP port is
equivalent to shell access as the daemon user, in plaintext, and the app
instructs users to create exactly that exposure while displaying SSH settings
that imply authentication is happening.

## 2. Target architecture

### 2.1 Principle: carrier below the frame layer, behind the existing seam

Everything above the bytes stays put. `RemoteDaemonClient` (actor) drives
`CoreRemoteWorkspace`; `CapiExecTransport` drives `CoreTaskRunner`; both speak
`RemoteFrameChannel` (`sendFrame` / `onData` / `onClose`). That seam was built
for this swap — its own docs say an SSH-carried channel "drops in behind this
same seam … without changing the handshake"
(`Tasks/RemoteFrameChannel.swift`, `Remote/RemoteConnectionTester.swift`).

```
SwiftUI / RemoteWorkspaceSession / CapiExecTransport
        │  RemoteFrameChannel (unchanged protocol)
        ▼
SSHRemoteFrameChannel          ◄── NEW (shell): pending-buffer, prompt state
        │  C ABI callbacks      ◄── NEW (core capi): kestrel_remote_ssh_*
        ▼
capI carrier runtime thread    ◄── NEW (core capi): tokio current-thread,
        │  russh session channel      SshConnection + raw byte pump
        ▼
sshd exec: kestrel-remote --stdio --root …   (unchanged daemon, F9)
```

Consequences:

- `CoreRemoteWorkspace`, `CoreTaskRunner`, `FrameSplitter`, capability gating,
  and both `Hello` flows are untouched. The carrier is a **byte pipe**: framed
  bytes in, framed bytes out, arbitrary chunking both ways (consumers already
  re-split with `FrameSplitter` / core `FrameStream`).
- The typed core `DaemonChannel::send(&Request)` / `recv() -> Response`
  (`crates/remote/src/client/channel.rs`) is *not* reused as-is: it is typed,
  and the shell's frame layer owns encoding. The carrier owns a raw
  `russh::Channel` and pumps bytes, reusing `DaemonChannel`'s hard-won details
  (stderr tail bound, exit-status handling, close timeout) by pattern, not by
  wrapping the type. `ensure_daemon`'s `Hello` (id 1, protocol must equal 2,
  `bootstrap.rs`) likewise stays unused by the carrier — Hello ids belong to
  the workspace (core-allocated) and task (0) surfaces.
- One SSH connection per `RemoteFrameChannel`, reconnecting per channel (task
  runs already open a fresh channel + `Hello` per run,
  `CapiExecTransport`). SSH handshake cost on a LAN is small; host-key pinning
  (§2.5) makes reconnects prompt-free. A shared-connection pool is a later
  optimization (§2.9), explicitly out of wave 2: it would need an owner for
  the connection when the workspace disconnects mid-task-run, which is a
  lifecycle design of its own.

Rejected alternative: make `kestrel_remote_workspace_*` do I/O directly
("Option B"). It would fork the two consumers (workspace vs task runner own
separate core handles and Hellos), break `FakeDaemonChannel` /
`ScriptedDaemonChannel` testability, and invert the tested "core performs no
I/O, shell owns the connection" split (`crates/capi/src/remote.rs` docs,
`crates/capi/src/tasks.rs`). No.

### 2.2 How frames ride russh

- Transport: one russh *session channel* per carrier handle, `exec`'ing the
  daemon start command (§2.7). Framed protocol bytes travel as SSH
  `ChannelMsg::Data`; daemon stderr as `ExtendedData` (diagnostics only,
  bounded tail — see below); `ExitStatus`/`Close` end the channel.
- Inbound pump (carrier runtime thread): `channel.wait()` loop; each `Data`
  chunk is copied and handed to the Swift `on_data` callback (§2.3). Chunk
  boundaries are meaningless downstream (`FrameSplitter` re-splits), exactly
  as with TCP today. `ExtendedData` is not forwarded as data: the pump keeps
  a bounded tail (most recent 16 KiB, mirroring `DaemonChannel`'s
  `MAX_DIAGNOSTIC_STDERR`) and folds it into the terminal close reason, so
  "daemon exited at startup with a bad `--root`" is diagnosable instead of a
  bare close. `ExitStatus` is captured the same way.
- Outbound: Swift `send` (§2.3) enqueues whole frames onto a bounded mpsc
  (following the git transport's 64-deep bridges in
  `crates/git/src/transport.rs`); the pump task `channel.data(Cursor)`s them
  one by one. russh window/flow-control backpressure therefore propagates to
  the queue instead of buffering unboundedly in memory (iPad jetsam budget —
  cf. shell `Perf/MemoryWatchdog`).
- Lifecycle per handle: connecting (TCP + SSH handshake + host-key check +
  public-key auth + session-channel exec) → ready (callback fired; buffered
  pre-ready frames flushed by the Swift shim) → streaming → closed (clean
  EOF, carrier error, or Swift `close`). Exactly one terminal close callback
  per handle, mirroring `TCPRemoteFrameChannel`'s `didReportClose` guard and
  `RemoteFrameChannel.onClose` (`nil` reason = clean EOF).

### 2.3 New C ABI surface (core `capi`)

New module `crates/capi/src/remote_ssh.rs` (or a section of `remote.rs` —
implementer's choice; header is cbindgen-generated, CI fails if stale, so
regenerate `crates/capi/include/kestrel.h` in the same core PR). Naming and
shape follow existing capi precedent: opaque handle + `new`/`close`,
`KestrelStatus` returns, `KestrelString` outs freed once with
`kestrel_string_free`, callbacks with caller-owned `user_data`, byte slices
as `(ptr, len)` (`crates/capi/src/lib.rs` contract, `crates/capi/src/remote.rs`).

```c
typedef struct KestrelRemoteSsh KestrelRemoteSsh;

typedef void (*KestrelRemoteSshDataCallback)(void *user_data, const uint8_t *data, size_t len);
typedef void (*KestrelRemoteSshReadyCallback)(void *user_data);
typedef void (*KestrelRemoteSshCloseCallback)(void *user_data, const char *reason); // valid only during call
typedef void (*KestrelRemoteSshHostKeyCallback)(void *user_data, uint64_t request_id,
                                                const char *host, uint16_t port,
                                                const char *fingerprint_sha256_b64,
                                                const char *key_type); // unknown hosts only

struct KestrelRemoteSsh *kestrel_remote_ssh_open(
    const char *host, uint16_t port,                 // SSH endpoint (RemoteHost.host/.port)
    const char *username,
    const uint8_t *identity_pem, size_t identity_len,
    const char *identity_passphrase,                 // nullable; null for wave-2 keys
    const char *daemon_path,                         // nullable → default (§2.7)
    const char *roots_json,                          // JSON array of strings, nullable/empty
    int64_t connect_timeout_secs,                    // 0 → core default (15)
    KestrelRemoteSshHostKeyCallback host_key_cb, void *host_key_user_data,
    KestrelRemoteSshDataCallback data_cb, void *data_user_data,
    KestrelRemoteSshReadyCallback ready_cb, void *ready_user_data,
    KestrelRemoteSshCloseCallback close_cb, void *close_user_data);

enum KestrelStatus kestrel_remote_ssh_send(struct KestrelRemoteSsh *ssh, const uint8_t *data, size_t len);
enum KestrelStatus kestrel_remote_ssh_host_key_decide(struct KestrelRemoteSsh *ssh, uint64_t request_id, int32_t trusted);
enum KestrelStatus kestrel_remote_ssh_close(struct KestrelRemoteSsh *ssh);
enum KestrelStatus kestrel_remote_ssh_last_error(const struct KestrelRemoteSsh *ssh, struct KestrelString *out);
```

Ownership / threading rules (documented in the header, tested in capi):

| Rule | Detail |
|------|--------|
| Handle lifetime | `open` returns immediately (no blocking connect; the runtime thread does TCP/handshake/auth). `close` releases it; null close is a no-op `Ok` (`free(NULL)` convention, as `kestrel_remote_workspace_close`). Use-after-close is a contract violation, as everywhere in capi. Swift `deinit` closes exactly once. |
| Callbacks | Invoked on the carrier runtime thread. Byte/string args are valid **only for the call** — Swift copies before returning (same contract as `KestrelRemoteEventCallback`). Callbacks must not block, must not call back into the same handle (no re-entrant `send`/`close` from inside `data`/`close`), and must never be invoked after `close` returns. `close` from a callback thread is forbidden and documented as such. |
| `…_send` | Thread-safe (the one multi-threaded entry point, via the bounded mpsc). Callable from any queue. Full queue → `InvalidArgument`… no: queue-full is backpressure, not a bug — return the new appended status `WouldBlock` (§2.3.1) and let the Swift shim buffer. Closed handle → `InvalidArgument`. |
| `…_host_key_decide` | Thread-safe by design (interior `Mutex<HashMap<request_id, oneshot>>`, §2.5). The single cross-thread exception to "callbacks don't re-enter": `decide` never runs user code, it only completes a oneshot. |
| `…_close` | Callable from any thread **except** a carrier callback. Idempotent from Swift's perspective (shim guards once; second core call returns `InvalidArgument`, not UB). Joins/retires the runtime thread with the 5 s bound precedent (`DaemonChannel::close_timeout`); never hangs Swift teardown forever. |
| Identity PEM | Copied at `open`, parsed once into `Identity` (`Identity::from_openssh`), then the PEM buffer is dropped. Never retained, never logged, never written to disk. `Debug` of `Identity` already prints kind+fingerprint only (`client/config.rs`) — keep it that way. |
| Errors | `KestrelStatus` for call-shape errors; the human reason travels in the close callback + `…_last_error` (sticky, like `kestrel_remote_workspace_last_error`). Typed failure *kinds* needed by Swift UI (auth failed / host-key changed / timeout / unreachable / daemon-exited) are encoded in a machine-readable prefix the shim parses, e.g. `host_key_changed:SHA256:…` — or, cleaner, a `kestrel_remote_ssh_failure_kind(handle) -> int32` getter appended in the same PR if the reviewer prefers no string parsing. Decide in slice C4; do not ship string-parsing if avoidable. |

#### 2.3.1 One new status code

`KestrelStatus` discriminants are frozen, appended only (currently `0..=13`
through `InvalidPattern`). Append `WouldBlock = 14` for the bounded send
queue. Swift must map it (the `ALL` table in `lib.rs` grows to 15; shell
status mapping is exhaustive — workspace rule — so a missed case is a compile
error, which is what we want). Alternative considered: block in `send` until
space frees. Rejected: `send` is called from the `RemoteDaemonClient` actor
and the exec session queue; blocking either stalls the session that must
consume inbound frames to unblock the peer.

### 2.4 Swift shim: `SSHRemoteFrameChannel`

New file `Remote/SSHRemoteFrameChannel.swift`, conforming to the existing
`RemoteFrameChannel` protocol (`Tasks/RemoteFrameChannel.swift`):

- `init(host: RemoteHost, identityPEM: String, knownHosts:…, promptCoordinator:…,
  timeout:)` — or better, a factory closure type mirroring the existing
  `ChannelFactory` injection points so tests substitute a fake carrier
  (§6). Opens the capi handle in `init`; copies the PEM to bytes for the call.
- Pre-ready buffering: identical to `TCPRemoteFrameChannel` — frames sent
  before `ready` accumulate in `pendingFrames` and flush in order. On
  `WouldBlock` post-ready, the shim buffers and flushes on the next
  successful send attempt (single-threaded confinement on its own
  `DispatchQueue`, like the TCP channel); it never drops a frame silently.
- `onData`: copy `Data`, hop to the consumer exactly as today
  (`RemoteDaemonClient` already hops via `Task { await … }`; the exec
  transport hops to its session queue). The callback itself does no work
  beyond the copy.
- `onClose(reason)`: map carrier failure kinds to the existing user strings
  where they exist (timeout, unreachable); host-key-changed and
  auth-failed get dedicated copy (§2.5). `nil` reason only for local `close()`.
- `close()`: calls `kestrel_remote_ssh_close`, cancels any pending prompt
  (§2.5), drops buffered frames. Safe to call repeatedly and from `deinit`.
- Owns no `NWConnection`, no `RemoteHost.daemonPort`, no roots logic beyond
  passing `host.roots` JSON through at open.

### 2.5 Host-key verification UX on iPad

Core side already has the right model; the carrier bridges it to SwiftUI
asynchronously. russh `check_server_key` (in `ClientHandler`,
`client/transport.rs`, and the git twin `SshClientHandler` in
`crates/git/src/transport.rs`) delegates to a verifier *during* the
handshake, before authentication. The file-based `KnownHostsVerifier`
(`client/known_hosts.rs`: OpenSSH `known_hosts`, `HostKeyCallback` for
first-use, hard `HostKeyChanged` error) assumes a POSIX home directory —
unusable as-is in the iOS sandbox. So the *decision* lives Swift-side and
the carrier supplies an async verifier:

1. **Pinned match → accept silently.** Swift shim checks its known-hosts
   store (§2.6) *before* `open`: if a pin exists for `host:port`, the
   carrier verifier compares fingerprints in-core (`FixedHostKeyVerifier`
   precedent) and never invokes the prompt callback. Changed pin →
   `host_key_changed` failure, no prompt, no auto-trust, ever.
2. **Unknown host → prompt.** Verifier invokes `host_key_cb` with a fresh
   `request_id` and *awaits* a oneshot (tokio timeout, §below). Swift
   presents a sheet on the main actor: host, port, key type, SHA256
   fingerprint in `ssh-keygen -lf` form, buttons **Trust** / **Cancel**.
   Trust → `kestrel_remote_ssh_host_key_decide(handle, id, 1)` + persist
   pin (§2.6) *only on accept*; Cancel → `decide(…, 0)` → carrier fails
   the connect with `HostKeyRejected { fingerprint }` (typed error already
   exists, `client/error.rs`) → shim surfaces "host key not trusted".
3. **Timeout → reject.** Prompt wait bounded in core (propose 120 s;
   constant documented in header). Expiry = rejection. This covers the
   app-backgrounded/killed-mid-prompt case: iOS suspends the process,
   the runtime thread freezes with it, and on resume the deadline has
   passed — fail closed rather than hanging the connect.
4. **No re-prompt storms.** One `open` = one handshake = at most one
   prompt. The carrier does **not** use `connect_with_backoff` internally
   (its permanent-failure fast-fail list — `HostKeyChanged` /
   `HostKeyRejected` / `AuthFailed` in `client/transport.rs` — is the
   right policy, but retrying inside the carrier would re-invoke
   `check_server_key` and double-prompt). Swift may retry a *fresh*
   `open` once on transient network failure; the pin check in step 1
   makes a re-prompt impossible for the same key within one user action.
   Simultaneous connects (workspace + task run) each get their own
   handle; if two prompts for the same `host:port` race, first decision
   wins and the second handle's prompt is answered from the just-written
   pin (shim re-checks the store when presenting).
5. **Changed key UX.** Dedicated failure state, distinct copy and icon:
   "This host's key has changed (`SHA256:…` presented, `SHA256:…`
   recorded). Kestrel refused to connect. If you reinstalled the host or
   rotated its key, forget the pinned key in Remote Hosts and reconnect."
   Wave-2 ships **no** "trust anyway" button on this sheet. Recovery is
   the explicit Forget action (§2.6), which removes the pin and lets the
   next connect take the first-use path. This matches the core contract
   ("a changed key must return `false` (hard failure, never
   auto-trusted)", `crates/git/src/transport.rs`, `SshAuthProvider` docs).

Presentation plumbing: a `@MainActor` prompt coordinator owned by the
shim factory (one per window, like `RemoteWorkspaceSession`), holding at
most one pending sheet per host. `RemoteHostsView`'s Test button and the
workspace picker are the two entry points; both already funnel through
channel factories, so prompting needs no new entry-point code paths —
only the factory gains the coordinator + store dependencies.

### 2.6 Known-hosts storage (Swift-side)

New `RemoteKnownHostsStore` (or a section of `RemoteHostStore`), separate
from `RemoteHost` Codable:

- **Do not add fields to `RemoteHost` in wave 2.** Hosts persist as
  synthesized-Codable JSON in `UserDefaults`
  (`kestrel.remote.hosts.v1`, `RemoteHostStore.load()`); a new non-optional
  field breaks decoding of every existing install (the store's
  `loadError` path would fire and reads would come back empty). A separate
  key — `kestrel.remote.knownHosts.v1` mapping `"host:port"` →
  `{fingerprint, keyType, firstSeenAt}` — decodes independently; absent
  key = empty store = first-use prompting, which is the safe default.
  (If a future slice folds pins into `RemoteHost`, it must ship a custom
  `init(from:)` with `decodeIfPresent` + a legacy-JSON fixture test.)
- Fingerprints are public values; the store's job is integrity against
  casual tampering, for which the app sandbox suffices. Honest limit,
  documented in code: anyone with unlocked-device + container access
  already owns the Keychain identities, so `UserDefaults` pin storage
  does not weaken the model. Keychain storage for pins is possible
  (generic-password items beside the identities) but buys little here
  and complicates Forget; `UserDefaults` wins on simplicity. Revisit
  only if the threat model grows a shared-container adversary.
- `forgetPin(host:port:)` exposed in `RemoteHostsView` per-host row
  (with the fingerprint shown), needed by the changed-key recovery path
  in §2.5.5. Forgetting never touches the host's identity key.

### 2.7 Daemon launch over SSH

The carrier execs, per channel: `kestrel-remote --stdio [--root <dir>]…`.

- **Binary path (wave-2 decision).** No embedded binaries in wave 2 (§2.9).
  Default (null `daemon_path`): `"$HOME/.kestrel/bin/kestrel-remote"` —
  the same location `ensure_daemon` installs to (`bootstrap.rs`,
  `daemon_path`) — with `$HOME` expanded by the *remote* shell, so the
  path must be double-quoted, not single-quoted (`shell_quote` would
  defeat expansion; core's `daemon_start_command` shell-quotes an
  already-resolved absolute path). The carrier therefore resolves
  `$HOME` itself (one probe exec `printf %s "$HOME"` on a throwaway
  channel, reusing `SshConnection::exec_checked` + `remote_home`
  validation from `bootstrap.rs`) and then shell-quotes the absolute
  result via the existing `daemon_start_command`. Cost: one extra
  channel per connect (~one RTT). Benefit: one code path for default
  and explicit paths, no quoting bugs. If the exec channel closes with
  exit 127 / stderr mentioning the path, the close reason names the
  expected install location (§3.3 copy for humans; core reason carries
  the path + stderr tail). Explicit `daemon_path` must be absolute
  (core validates, `InvalidArgument` otherwise) — no PATH searching.
- **Roots.** `host.roots` (each shell-quoted by `daemon_start_command`)
  become `--root` flags, i.e. the daemon now enforces confinement on
  `Exec`/PTY/LSP cwds too, not just `Fs`/`Search` (`main.rs` doc). Leading
  `~/` expands host-side (`RootSet`). Empty roots → no `--root` → daemon
  warns (stderr, captured into diagnostics) and cwds are unrestricted:
  the shim should surface that warning once (connect detail / host row
  caption) rather than silently inheriting today's permissive default.
  Whether SSH connects with empty roots are *refused* is an open
  question (§7); default proposal: allow, warn loudly.
- **Install story (user-facing).** Host setup becomes: install the
  daemon binary to `~/.kestrel/bin/kestrel-remote` (copy + `chmod +x`),
  add the iPad's public key to `~/.ssh/authorized_keys`, done. Compare
  socat (§3.3). Auto-upload via `ensure_daemon` remains available in
  core for a later slice (§5, stretch) once binary embedding is decided.

### 2.8 How Keychain identities finally get used

End-to-end, first SSH connect to a host:

1. User picks the host (picker / Test). Shim factory loads
   `RemoteHostStore.loadPrivateKeyPEM(for: host)` — Keychain read on the
   calling (main-actor-isolated but non-blocking, single item) path,
   at connect time only. Never cached on `RemoteHost`, never logged
   (`RemoteHostStore` doc already mandates this).
2. PEM bytes → `kestrel_remote_ssh_open(host.host, host.port (SSH 22),
   host.username, pem_bytes, …)`. Note `host.port` — the SSH port field
   that TCP ignores today (F4) — becomes load-bearing; `daemonPort`
   plays no part.
3. Core: `Identity::from_openssh(pem, passphrase)` (Ed25519 today;
   RSA/ECDSA supported core-side for future import broadening),
   `SshConnection::connect` semantics (15 s setup deadline covering
   auth — `client/transport.rs` issue-#403 fix — 15 s russh keepalive),
   `authenticate_publickey`. RSA hash-alg selection
   (`best_supported_rsa_hash`) comes free from the core client.
4. `ready` → shim flushes buffered frames → the existing core-built
   `Hello` (workspace id from `CoreRemoteWorkspace`, or task id 0) flows
   over the encrypted, authenticated channel. Daemon `Pong` negotiation
   is unchanged.

Revocation story finally matches the UI's promises: delete the key's
public half from the host's `authorized_keys` (or delete the identity
in-app, which the store already guards with key-in-use checks) and this
iPad can no longer authenticate. Per-device, non-synced keys
(`SSHIdentity.swift`) mean one lost iPad never compromised the host
beyond that one `authorized_keys` line.

### 2.9 Explicit non-goals for wave 2

- **No daemon-binary auto-upload.** `ensure_daemon`'s upload path needs
  four target binaries inside the app (macOS/Linux × x86_64/aarch64,
  ~tens of MB in the IPA) or a download channel — a product decision,
  not a carrier detail. Manual install to `~/.kestrel/bin/` (§2.7) is
  the wave-2 path; upload is a stretch slice (§5) gated on that decision.
- **No shared/pooled SSH connection** across channels (§2.1).
- **No password/keyboard-interactive auth, no agent forwarding, no
  port-forwarding API.** Public-key only, matching core client and
  `SshAuthProvider`. (⇒ no `ssh` subprocess anywhere: impossible in the
  iOS sandbox and unnecessary — russh is in-process, F6/F7.)
- **No reconnect framework.** Carrier close already fails sessions
  loudly through existing paths (`RemoteDaemonClient.failAllSessions`,
  exec `handleClose`). iOS suspension will drop connections; reconnect
  on foreground is a follow-up design, not wave-2 scope. Parity with TCP
  behavior today is the bar.
- **No new daemon TCP mode.** The daemon stays stdio-only (F9). Interim
  TCP exposure remains socat's doing, governed by §3 guidance.
- **No protocol major bump** (§4.2).

## 3. Interim safety floor (shippable before the carrier)

Goal: within one core PR + one shell PR, the TCP path stops being
unauthenticated-by-default and the app stops lying about credentials —
*before* any russh carrier work lands. The carrier (§2) then replaces
the transport; §3 is the floor under everything that remains reachable
in plaintext during migration, and the token field stays useful as
defense-in-depth over SSH (§3.1).

### 3.1 Auth token in the daemon handshake

Protocol change (additive, §4.2): `Request::Hello` gains
`auth_token: Option<String>` with `#[serde(default, skip_serializing_if = "Option::is_none")]`
— same pattern as `Exec.stdin`/`timeout_ms` in `crates/remote-proto/src/v1/mod.rs`.
Old daemons ignore the unknown field; old clients simply never send it.

Daemon (`crates/remote`):

- New flag `--require-token` (`cli.rs` `CliMode::Serve` gains
  `require_token: bool`) + token from environment
  `KESTREL_REMOTE_TOKEN` (env, not argv — argv is world-visible in `ps`).
  Startup errors (exit 2) if the flag is set but the env var is missing,
  empty, or < 16 chars; warns on stderr if < 32 chars.
- Gate placement in `main.rs::serve_stdio`: token check happens on the
  `Hello` request, *before* `handle_with_roots` negotiates anything.
  Mismatch or absent token → terminal `Response::Error { code:
  ErrorCode::Forbidden, message: "authentication required…" }` (existing
  code — **no new `ErrorCode` variant**: a new variant is a closed-set
  change an older client cannot decode, §4.2) and the session closes
  (break the read loop; do not serve further frames). Comparison is
  constant-time over the token bytes (hand-rolled XOR-accumulate loop;
  no new `subtle` dependency for ~10 lines — or add `subtle` if the
  reviewer prefers; either way, no `==` on secrets).
- Pre-`Hello` non-Hello requests keep today's behavior (refused
  `Forbidden` via the empty negotiated-capability gate). A token is
  never accepted late: `Hello` first, token checked then, or refused.
- Without `--require-token`, behavior is byte-identical to today
  (token field ignored). This is what makes the interim shippable
  without stranding existing socat setups (§4.1).

Shell:

- Per-host token: 32 random bytes (CryptoKit `SymmetricKey` /
  `SecureRandom` equivalent), base64, stored in the Keychain as a new
  generic-password item class — service
  `com.willcraig.kestrel.remote-token`, account = host UUID, same
  `WhenUnlockedThisDeviceOnly` attributes as `KeychainSSHKeyStore`
  (factor the item plumbing or add a sibling store; **never**
  `UserDefaults`, unlike public metadata).
- UX (smallest honest surface): per-host **Copy Daemon Token** /
  **Regenerate** actions next to the existing Copy Key button in
  `RemoteHostsView`; generating copies to the pasteboard with the same
  transient "Copied" feedback. The user pastes it into the daemon's
  environment on the host. No token field in the Add/Edit form itself
  (secrets don't belong in a form that round-trips through Codable).
- Plumbing: workspace path — new additive export
  `kestrel_remote_hello_with_options` (precedent:
  `kestrel_lsp_launch_plan_with_settings` as a separate export rather
  than a signature change) taking `auth_token` (nullable); existing
  `kestrel_remote_hello` stays for ABI compat. Task path —
  `RemoteHelloFrame.make(authToken:)` gains the field Swift-side.
  `LiveRemoteConnectionTester` passes the host's token (it currently
  discards the key; it must stop discarding *credentials* generally).
- Honest limit, stated in UI copy near the token actions: over the
  interim TCP path the token is a bearer secret crossing the LAN in
  plaintext — it stops *unauthenticated* access (the actual F3 hole:
  random/compromised LAN peers, other apps, port scanners) but does not
  stop a passive observer who then replays it. Encryption arrives with
  §2; the token is the floor, not the fix.

### 3.2 Loopback-by-default daemon guidance

The daemon has no listener (F9), so "bind" guidance targets socat:

```sh
# Still exposes the daemon. Only with a token (§3.1) and a private path in:
socat TCP-LISTEN:7899,bind=127.0.0.1,fork,reuseaddr \
  EXEC:"KESTREL_REMOTE_TOKEN=… kestrel-remote --stdio --root /path/to/project"
```

`bind=127.0.0.1` is the default recommendation: the iPad then reaches it
only via an SSH forward terminated on another machine the user controls
(e.g. `ssh -L 7899:127.0.0.1:7899 host` from their Mac — the iPad itself
cannot run `ssh`, a fact current copy obscures). Direct LAN exposure
must be presented as the explicit opt-in it is: bind the tailnet/VPN
interface address specifically (never `0.0.0.0` without a token), token
required, firewall note ("only reachable by devices already on your
private network"). Docs must say plainly: **without SSH, traffic —
including file contents and command output — is readable by anyone on
the path.** Token ≠ encryption (§3.1).

### 3.3 Exactly what shell copy/instructions must change

Interim slice (shell-only, no behavior change beyond wording; each item
is greppable in code today):

| File | Current | Change to |
|------|---------|-----------|
| `README.md` ("Remote workspaces") | Unbound `socat TCP-LISTEN:7899,…`; "(intended setup: `ssh -L …`)" presented as iPad-viable | Loopback-bind socat block (§3.2) + token env + plaintext warning; `ssh -L` reworded as "from another Mac you control"; note that SSH-carried connections are the target (§2) |
| `Remote/RemoteConnectionTester.swift` | Unreachable detail suggests unbound socat | Same loopback + token wording; detail includes the exact bind address it dialed |
| `Remote/TCPRemoteFrameChannel.swift` (doc comment) | "the intended setup — an SSH-forwarded stdio endpoint the host side terminates (`ssh -L …`)" | Clarify the forward must be run by another machine; iPad cannot self-forward |
| `Remote/AddRemoteHostView.swift` | One "Host" section (name/host/SSH port/daemon port/username) + "SSH Key" section reads as one credential set for one connection; footer implies the key is used | Split labeling: "Daemon endpoint (used today)" vs "SSH connection (username, port, key — used once SSH support lands; required now so hosts migrate without re-editing)". Daemon-port field gains the plaintext/token footer. Key-required validation stays (migration-ready), honesty replaces implication |
| `Remote/RemoteHostsView.swift` | Footer: "Test dials the host's daemon endpoint…"; row shows `sshTarget` + key fingerprint as if live credentials | Footer adds: "The Test button checks the daemon endpoint only; it does not use the SSH key yet." Row stays (settings are real, just not yet wired) |
| `Remote/RemoteWorkspacePickerView.swift` | "Daemon" row + Daemon Port field, neutral footer | Footer: plaintext warning + pointer to Remote Hosts for token/loopback setup |
| `Remote/RemoteConnectionTester.swift` (`PlaceholderRemoteConnectionTester`, `.validPendingWire`) | "live test coming with core" / "once the engine is linked" — engine *is* linked; carrier is what's missing | Update stale copy (or delete the placeholder if unreachable in production paths — verify call sites first; tests reference it) |
| `Remote/RemoteDaemonClient.swift` (`defaultPort` doc) | "the host-side forwarder the picker documents" | Name socat explicitly as interim-only, link §3.2 guidance |

Nothing in §3.3 changes validation semantics, defaults, or wire
behavior — deliberately. Copy first, behavior in §3.1/§2 slices, so each
PR is reviewable against one claim.

## 4. Migration, deprecation, and protocol versioning

### 4.1 Order of operations

| Phase | Ships | User-visible effect |
|-------|-------|---------------------|
| 0. Interim floor (§3) | core: `Hello.auth_token` + daemon `--require-token`; shell: token store/UX, `hello_with_options`, copy fixes, loopback guidance | Existing socat setups keep working (daemon token off by default; shell sends token only if the host has one). New guidance never again suggests unbound, unauthenticated exposure |
| 1. Carrier (§2) | core: `kestrel_remote_ssh_*` ABI; shell: `SSHRemoteFrameChannel`, known-hosts + prompt UX, factory wiring | Per-host opt-in: hosts with a `keyID` connect over SSH (first-connect prompt). TCP remains for hosts without a key / explicit legacy choice. **No silent downgrade**: SSH auth/host-key failure never falls back to TCP (§4.3) — the user sees the SSH error |
| 2. Deprecate TCP UX | shell: daemon-port fields move behind an "Advanced (legacy)" disclosure with warning; tester defaults to SSH; README socat block replaced by daemon-install instructions (§2.7) | New hosts are SSH-first; TCP visibly legacy |
| 3. Remove TCP | shell: delete `TCPRemoteFrameChannel`, drop `daemonPort` reads (field ignored on decode — synthesized Codable ignores unknown keys, so removal is forward-compatible); core: nothing (daemon unchanged) | Plaintext path gone. Token field remains available over SSH as defense-in-depth |

Sunset criteria for Phase 3 (decide by measurement, not vibes): carrier
shipped ≥ 1 release as default for keyed hosts; no remaining in-tree
docs/tests referencing socat except the migration note; support burden
of dual paths called out in the Phase-3 PR description. Until then TCP
stays, token-gated by guidance, because removing it before the carrier
is proven would strand the only working remote path — the failure mode
this whole exercise exists to avoid repeating in reverse.

Per-host transport selection (Phase 1): default derived from settings,
not a new stored enum: `keyID != nil` → SSH factory; else TCP factory
with the existing honest `unavailable` behavior where applicable. The
picker's daemon-port override (today: 
`RemoteWorkspaceSession.connect(host:daemonPort:)`,
`RemoteWorkspacePickerView`) becomes TCP-only (meaningless over SSH)
and is labeled as such in Phase 2. Adding a stored `transport` field to
`RemoteHost` hits the §2.6 Codable trap — wave 2 avoids it by derivation;
revisit only with a custom decoder + fixture.

### 4.2 Protocol versioning: no protocol 3

The v1→v2 transition is the cautionary tale and the template. Core
shipped v2 (`FsCopy`/`FsRename`/`FsCreateDir`/`FsRemove`) **inside** the
v1 message-set types, gated by `minimum_protocol()` + the `FsMutate`
capability, with negotiation accepting `1..=2` and a v1-negotiated
session never carrying v2 frames (`crates/remote-proto/src/lib.rs`
crate docs, `src/v1/mod.rs`). It worked because the daemon refuses
what the negotiated major can't carry, loudly (`UnsupportedProtocol`).

Rules this design binds itself to:

1. **Transport is not protocol.** The SSH carrier changes bytes-on-wire
   *below* framing; `u32 BE len || JSON`, `MAX_FRAME`, ids, streaming,
   `Cancel` — all unchanged. No `PROTOCOL_VERSION` bump, no new
   capability for "ssh" (capabilities gate daemon features, not client
   transports; a v1 daemon behind SSH is still just a v1 daemon).
2. **Additive fields only, within the current major.** `auth_token`
   follows the `Exec.stdin` precedent: optional on decode, omitted on
   encode when absent, old peers ignore it. Breaking changes (removed
   fields, changed semantics, new variants) wait for a real major bump
   with the v2-style double gate — none is proposed here.
3. **Closed sets stay closed.** No new `ErrorCode` (§3.1), no new
   `Request`/`Response` variants for auth. Auth failure over the wire
   is `Forbidden` + close; auth failure *before* the wire (SSH reject
   modes) is a carrier-local error that never reaches the daemon
   protocol.
4. **Fix the split-brain comment, not the wire.** `RemoteProto.protocolVersion`
   (1) and the task path's `Hello` at 1 vs workspace at 2 (F8): wave 2
   corrects the misleading comment and documents the deliberate split
   (workspace negotiates 2 for `fs_mutate`; task `Exec` needs no v2
   feature and keeps negotiating 1 — which the current daemon accepts,
   and which keeps task runs working against v1-only daemon binaries in
   the wild). Unifying Hellos (e.g. task path adopting the core builder
   with id 0) is worthwhile hygiene but orthogonal; it must not be
   smuggled into a security slice where a negotiation regression would
   strand users. If unified later: ask for 2 knowing v1-only daemons
   then fail `UnsupportedProtocol` loudly — that consequence must be an
   explicit decision in that PR.
5. **Negotiation failures stay loud.** Token-required daemon + tokenless
   old client → `Forbidden` (Phase 0, documented upgrade: update shell
   or unset `--require-token`). Nothing fails over silently, downgrades,
   or retries the other transport.

### 4.3 Downgrade protection (explicit)

An active network attacker who can break SSH (block port 22, RST the
handshake) must not be able to steer the client onto plaintext TCP.
Therefore: transport is chosen *before* connecting (§4.1 derivation),
never renegotiated on failure. `LiveRemoteConnectionTester` reports the
transport it tested. The only TCP→SSH direction change is a user
settings edit. (SSH port blocked → visible SSH error → user fixes
network/sshd. Annoying, correct.)

## 5. Work breakdown for wave 2

Ordered; each slice ≈ one agent thread / one PR. "Pin" = shell
`CORE_REF` bump PR with additive-header-diff check (precedent in
`build-core-xcframework.sh` comments: bump deliberately, own commit,
with required Swift bridge changes).

| # | Slice | Repo | Depends | Risk note |
|---|-------|------|---------|-----------|
| C1 | `remote-proto`: `Hello.auth_token` additive field + compat fixtures (v1 JSON without field decodes; round-trip with field) | core | — | **Low.** Pure serde; risk is fixture gaps. Add to `crates/remote-proto/tests/fixtures/` both directions |
| C2 | daemon: `--require-token` + `KESTREL_REMOTE_TOKEN` env, startup validation, pre-negotiation gate in `main.rs`, constant-time compare, `cli.rs` HELP/tests | core | C1 | **Medium.** Gate ordering vs negotiated-protocol logic is the trap (Hello exempt from major gate; token gate must not break `Cancel`/pre-Hello refusals). Host-side manual test with socat required in PR evidence |
| C3 | capi: `kestrel_remote_hello_with_options` (+ `WouldBlock` status if taken here), regenerate `kestrel.h`, capi tests | core | C1 | **Low–Med.** Additive ABI; header-diff must stay append-only. Swift bridge param lands in S2's pin PR |
| C4a | capi carrier pump v0: `remote_ssh` module, runtime thread, `SshConnection` + raw byte pump, verifier = reject-unknown (no prompt yet), bounded queue, stderr-tail/exit-status close reasons; tests vs in-process russh fake server | core | — (promote `kestrel-remote` to capi runtime dep) | **High.** New runtime dep edge (tokio features on iOS targets — proven via git transport, F7, but link size must be checked via XCFramework build); russh channel ownership/backpressure; fake-server fixture currently lives private in `crates/remote/src/client/tests.rs` (1234 lines) — duplicating vs extracting a test util is a real decision inside this slice |
| C4b | capi host-key prompt bridge: async verifier, `request_id`+oneshot map, `…_host_key_decide`, 120 s timeout, pinned-match short-circuit | core | C4a | **High.** Deadlock surface: callback thread × oneshot × `close` racing a pending prompt (close must cancel pending waits). Needs a wedged-prompt test |
| S1 | Interim copy sweep (§3.3 table) + stale-comment fix (F8) | shell | — | **Low.** Docs/strings only; keep pins untouched so it can ship ahead of C1–C3 |
| S2 | Token UX + plumbing: Keychain token store, Copy/Regenerate UI, `hello_with_options` bridge (pin ≥ C3), `RemoteHelloFrame` token, tester sends token | shell | C1–C3 (pin bump in this PR) | **Medium.** New Keychain item class (no migration — new service string); pasteboard hygiene on generate; XCFramework rebuild must pass shell CI simulator build |
| S3 | Known-hosts store (§2.6, separate defaults key) + Forget UI in `RemoteHostsView` | shell | — | **Medium.** Legacy-decode fixture test mandatory (hosts JSON from current release must still load); store races between simultaneous connects (§2.5.4) |
| S4 | `SSHRemoteFrameChannel` shim + `@MainActor` prompt coordinator/sheet (§2.4–2.5), fake-carrier factory for tests | shell | C4a/C4b (pin), S3 | **High.** Async prompt × actor isolation is the design's center of gravity; present/dismiss/cancel races, backgrounding mid-prompt, double-prompt coalescing. UI tests for prompt→trust/reject/changed paths with fake carrier |
| S5 | Factory wiring: `RemoteWorkspaceSession.defaultChannelFactory`, `EditorWindowView.remoteFrameChannel(for:)`, `LiveRemoteConnectionTester.channelFactory` → SSH when keyed, TCP only explicit/legacy; delete `_ = key` dishonesty; typed failure copy | shell | S2–S4 | **Med–High.** Three call sites must agree; task-run path (`CapiExecTransport`) shares the factory — a regression breaks builds *and* browsing. Keep `channelFactory` injection so `ScriptedDaemonChannel` tests stay green untouched |
| S6 | Deprecation UX (§4.1 Phase 2): picker/Add-Host legacy labeling, README socat → install instructions, `daemonPort` deprecation comments | shell | S5 | **Low.** Copy + disclosure UI; do not remove TCP here |
| S7 | *(stretch, gated on §7-Q1)* Bootstrap upload: embed/select `DaemonBinary` set, carrier-side `ensure_daemon` flow or explicit install-assist UI | core+shell | C4a, S4 | **High.** IPA size, binary provenance/signing, partial-upload recovery. Not on critical path; §2.7 manual install ships wave 2 |

Shell CI note for every shell slice touching the bridge: CI rebuilds the
XCFramework from the pin and builds for simulator
(`shell/.github/workflows/ci.yml`) — a pin bump without regenerating
expectations fails loudly, which is the desired forcing function.

## 6. Testing strategy (per slice, evidence required in PR)

- **C1/C2 (core):** fixture round-trips both directions (field absent /
  present / wrong token / token-required-but-absent); daemon integration
  test driving a real `kestrel-remote --stdio` subprocess over a pipe
  (precedent: `crates/remote/tests/`, capi shuttle tests) asserting
  `Forbidden` + EOF on bad token and normal `Pong` flow on good token;
  `--require-token` without env → exit 2.
- **C4a/C4b (core):** reuse the in-process russh fake-server pattern
  from `crates/remote/src/client/tests.rs` (`FakeServer`/`FakeHandler`:
  public-key accept/reject, hang-auth, hang-exec fixtures already
  exist there — carrier tests need accept+`--stdio`-echo and
  prompt-timeout variants). Cases: connect+auth ok → ready → framed
  round-trip; auth reject → typed close, no ready; unknown host key +
  decide(accept) → connects; decide(reject) → `HostKeyRejected` with
  fingerprint; prompt timeout → reject; `close` during pending prompt →
  no hang, no post-close callback (run under a test timeout);
  oversize/queue-full → `WouldBlock`, no frame loss in shim buffer
  contract; daemon stderr tail appears in close reason; 200 connect/
  close cycles without thread leak (thread count assertion is flaky —
  assert handle close returns within bound instead).
- **S2–S5 (shell):** existing seams do the heavy lifting —
  `FakeDaemonChannel` (`Tasks/RemoteFrameChannel.swift`) and
  `ScriptedDaemonChannel` (`Tests/KestrelTests/RemoteWorkspaceTests.swift`)
  keep workspace/task tests identical; new tests target the *shim* via
  an injected fake carrier factory: pre-ready buffering order,
  `WouldBlock` buffering, prompt accept/reject/timeout state machine,
  changed-key sheet copy/state, no-downgrade assertion (SSH failure ⇒
  TCP factory never invoked), legacy `hosts.v1` JSON fixture still
  decodes, token Keychain round-trip with in-memory `SSHKeyStoring`
  double (existing test pattern in `RemoteTests.swift`).
- **End-to-end (one manual gate before S5 merges):** real iPad/simulator
  + real Mac host: generate key on device → copy to `authorized_keys`
  → install daemon to `~/.kestrel/bin` → Test (TOFU prompt) → trust →
  open remote folder → edit/save → run task → kill sshd mid-session →
  honest failure. Record in PR; automated e2e with a real sshd is
  welcome but not a wave-2 gate (core fake-server tests cover protocol;
  the manual gate covers sandbox/process realities).

## 7. Open questions for the reviewer

- **Q1 (blocks S7 only):** daemon binary distribution — embed 4 targets
  in the IPA, download on demand (from where? signed how?), or manual
  install forever? Wave 2 (manual, §2.7) is designed to not care.
- **Q2:** empty `roots` over SSH — allow-with-warning (proposed) or
  refuse to connect until ≥1 root is set? Refusing is safer; allowing
  matches today's socat flexibility. Product call.
- **Q3:** prompt timeout 120 s (§2.5.3) and `WouldBlock` status (§2.3.1) — confirm both constants/codes before C4 freezes the header;
  header changes after shell bridges land are the expensive kind.
- **Q4:** should the interim token gate also ship in the *daemon*
  release before the shell can send it (daemon-first rollout), given
  §4.1 Phase 0 already assumes it? Proposal: yes — C1+C2 can merge and
  release independently; shell S2 follows. Confirm release mechanics
  for daemon binaries on hosts (manual copy today, same as §2.7).
- **Q5:** `PlaceholderRemoteConnectionTester` — still reachable from
  production UI? If dead, delete in S1 rather than rewording (§3.3).

## Appendix: grounding inventory

Shell (WillCraig/kestrel @ `0fa6e47`): `Sources/Kestrel/Remote/{TCPRemoteFrameChannel,RemoteDaemonClient,RemoteConnectionTester,RemoteHost,RemoteHostStore,SSHIdentity,Ed25519OpenSSH,RemoteProto,AddRemoteHostView,RemoteHostsView,SSHKeysView,RemoteWorkspacePickerView,RemoteWorkspaceSession}.swift`;
`Sources/Kestrel/Tasks/{RemoteFrameChannel,CapiExecTransport}.swift`;
`Sources/Kestrel/Bridge/CoreRemoteWorkspace.swift`;
`Sources/Kestrel/Scenes/EditorWindowView.swift` (`remoteFrameChannel(for:)`);
`README.md` (Remote workspaces); `scripts/build-core-xcframework.sh`
(pin `d2a4c06…`); `.github/workflows/ci.yml`.

Core (WillCraig/kestrel-core, pin `d2a4c06…`; HEAD `2951209` at design time):
`crates/remote/src/{main,cli,lib,roots}.rs`;
`crates/remote/src/client/{mod,config,transport,channel,bootstrap,host,known_hosts,error,backoff,tests}.rs`;
`crates/remote-proto/src/{lib.rs,v1/{mod,handshake,error,fs,search}.rs}`;
`crates/capi/src/{lib,remote,git}.rs`, `crates/capi/include/kestrel.h`,
`crates/capi/Cargo.toml`;
`crates/git/src/transport.rs` (`SshAuthProvider`, `ssh_connect`);
`Cargo.toml` workspace (russh 0.66 in `crates/remote/Cargo.toml` +
`crates/git/Cargo.toml`).




