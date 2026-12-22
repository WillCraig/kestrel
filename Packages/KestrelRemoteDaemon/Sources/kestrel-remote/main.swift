// kestrel-remote — macOS host daemon CLI (D1: macOS only).
// Stateless protocol surface is wired here (CLI/version/help/stdio framing,
// Hello/token/root gate, Cancel). Stateful Exec/PTY/LSP/Fs/Search managers
// are pending S8 completion and answer `notImplemented` honestly.
import Foundation
import KestrelRemote
import KestrelRemoteProto

func writeStderr(_ s: String) {
    if let d = s.data(using: .utf8) { FileHandle.standardError.write(d) }
}
func writeOut(_ bytes: [UInt8]) {
    FileHandle.standardOutput.write(Data(bytes))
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
    var rootSet: RootSet?
    if !roots.isEmpty {
        do { rootSet = try RootSet(roots: roots) } catch let e as RootError {
            writeStderr("kestrel-remote: \(e.description)\n")
            exit(2)
        } catch {
            writeStderr("kestrel-remote: invalid --root: \(error)\n")
            exit(2)
        }
    } else {
        writeStderr("kestrel-remote: warning: no --root given; process cwds are unrestricted\n")
    }
    if let token = token, token.utf8.count < recommendedTokenLen {
        writeStderr("kestrel-remote: warning: token shorter than \(recommendedTokenLen) characters\n")
    }
    var decoder = FrameDecoder<Request>()
    var authenticated = token == nil
    let stdin = FileHandle.standardInput
    while true {
        let data = stdin.readData(ofLength: 64 * 1024)
        if data.isEmpty { break }
        decoder.append(data)
        do {
            while let req = try decoder.nextFrame() {
                var responses: [Response]
                if case let .hello(id, _, _, _, authToken) = req {
                    if let expected = token {
                        if tokenMatches(provided: authToken, expected: expected) {
                            authenticated = true
                        } else {
                            writeOut(try tryEncode(Response.error(id: id, code: .forbidden, message: "authentication required")))
                            exit(0)
                        }
                    }
                }
                if !authenticated {
                    writeOut(try tryEncode(Response.error(id: req.id, code: .forbidden, message: "authentication required")))
                    continue
                }
                responses = handleWithRoots(req, roots: rootSet)
                for response in responses {
                    writeOut(try tryEncode(response))
                }
            }
        } catch {
            writeStderr("kestrel-remote: framing error: \(error)\n")
            exit(2)
        }
    }
    exit(0)
}
