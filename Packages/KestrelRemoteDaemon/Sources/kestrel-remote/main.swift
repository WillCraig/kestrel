// kestrel-remote — macOS host daemon CLI (D1: macOS only).
// Serves framed protocol v1/v2 requests on stdin/stdout until EOF through
// DaemonServer: token/roots gates, stateful Exec/PTY/LSP/Fs/Search managers,
// capability/protocol gates, and bounded shutdown that kills every child.
import Darwin
import Foundation
import KestrelRemote
import KestrelRemoteProto

func writeStderr(_ s: String) {
    if let d = s.data(using: .utf8) { FileHandle.standardError.write(d) }
}

let args = Array(CommandLine.arguments.dropFirst())
switch parseArgs(args) {
case .failure(let err):
    writeStderr("kestrel-remote: \(err.description)\n\(cliUsage)\n")
    exit(2)
case .success(.help):
    print(cliHelp, terminator: "")
    exit(0)
case .success(.version):
    print("kestrel-remote \(remoteVersion)")
    exit(0)
case .success(.serve(let roots, let requireToken)):
    let token: String?
    switch checkRequiredToken(requireToken: requireToken, envToken: tokenFromEnv()) {
    case .failure(let err):
        writeStderr("kestrel-remote: \(err.description)\n")
        exit(2)
    case .success(let t):
        token = t
    }
    if let token = token, token.utf8.count < recommendedTokenLen {
        writeStderr(
            "kestrel-remote: warning: \(remoteTokenEnv) is \(token.utf8.count) characters; 32 or more are recommended\n"
        )
    }
    let sink = ResponseSink.stdout()
    let server: DaemonServer
    do {
        server = try DaemonServer(
            roots: roots.isEmpty ? nil : roots, requiredToken: token, sink: sink)
    } catch let error as RootError {
        writeStderr("kestrel-remote: \(error.description)\n")
        exit(2)
    } catch {
        writeStderr("kestrel-remote: \(error)\n")
        exit(1)
    }
    if let rootSet = server.rootSet {
        writeStderr(
            "kestrel-remote: serving (roots: \(rootSet.roots.joined(separator: ", ")))\n")
    } else {
        let cwd = FileManager.default.currentDirectoryPath
        writeStderr(
            "kestrel-remote: warning: no --root configured; Exec/Pty/LSP cwds are unrestricted, Fs/Search confined to \(cwd)\n"
        )
    }
    if token != nil {
        writeStderr("kestrel-remote: daemon token required (--require-token)\n")
    }
    var decoder = FrameDecoder<Request>()
    var serve = true
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while serve {
        let n = buffer.withUnsafeMutableBytes { raw -> Int in
            Darwin.read(STDIN_FILENO, raw.baseAddress, raw.count)
        }
        if n == 0 { break }
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        decoder.append(Data(buffer[0..<n]))
        do {
            while let req = try decoder.nextFrame() {
                if !server.handle(req) {
                    serve = false
                    break
                }
            }
        } catch {
            writeStderr("kestrel-remote: framing error: \(error)\n")
            exit(2)
        }
    }
    server.shutdown()
    exit(0)
}
