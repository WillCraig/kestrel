// KestrelEngineBench — release benchmark harness (architecture §8 / §12.4).
// Measures hot engine workloads with deterministic fixtures and reports
// mean/min/p50/p95/p99/max in nanoseconds, optionally as JSON.
import Foundation
import KestrelBuffer
import KestrelEditor
import KestrelSearch
import KestrelRender
import KestrelText

struct Options {
    var filter: String = ""
    var iterations: Int = 25
    var warmup: Int = 5
    var jsonPath: String?
}

func parseOptions() -> Options {
    var o = Options()
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--filter":
            if i + 1 < args.count { o.filter = args[i + 1]; i += 1 }
        case "--iterations":
            if i + 1 < args.count { o.iterations = max(1, Int(args[i + 1]) ?? o.iterations); i += 1 }
        case "--warmup":
            if i + 1 < args.count { o.warmup = max(0, Int(args[i + 1]) ?? o.warmup); i += 1 }
        case "--json":
            if i + 1 < args.count { o.jsonPath = args[i + 1]; i += 1 }
        default:
            break
        }
        i += 1
    }
    return o
}

struct Sample {
    let name: String
    let iterations: Int
    let meanNs: Double
    let minNs: Double
    let p50Ns: Double
    let p95Ns: Double
    let p99Ns: Double
    let maxNs: Double
    let notes: [String: String]
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    if sorted.isEmpty { return 0 }
    let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
    return sorted[idx]
}

func measure(_ name: String, iterations: Int, warmup: Int,
             notes: [String: String] = [:], _ body: () -> Void) -> Sample {
    for _ in 0..<warmup { body() }
    var times: [Double] = []
    times.reserveCapacity(iterations)
    for _ in 0..<iterations {
        let clock = ContinuousClock()
        let elapsed = clock.measure { body() }
        let ns = Double(elapsed.components.seconds) * 1e9
            + Double(elapsed.components.attoseconds) / 1e9
        times.append(ns)
    }
    let sorted = times.sorted()
    let mean = times.reduce(0, +) / Double(max(1, times.count))
    return Sample(name: name, iterations: iterations, meanNs: mean,
                  minNs: sorted.first ?? 0, p50Ns: percentile(sorted, 0.50),
                  p95Ns: percentile(sorted, 0.95), p99Ns: percentile(sorted, 0.99),
                  maxNs: sorted.last ?? 0, notes: notes)
}

func fixtureLines(_ count: Int, prefix: String = "let value = compute(input, 42);\n") -> String {
    var s = ""
    s.reserveCapacity(count * prefix.utf8.count)
    for _ in 0..<count { s += prefix }
    return s
}

func fmtMs(_ ns: Double) -> String { String(format: "%.3f ms", ns / 1e6) }

let opts = parseOptions()
var samples: [Sample] = []
var seeds: [String: () -> Void] = [:]

let hundredK = fixtureLines(100_000)
seeds["buffer_load_100k_lines"] = {
    _ = try? Buffer.load(bytes: Array(hundredK.utf8))
}
seeds["buffer_insert_middle_100k_lines"] = {
    var b = Buffer.fromText(hundredK)
    let mid = b.lenChars / 2
    b.insert(at: mid, "x")
}
seeds["buffer_index_conversions_1m"] = {
    let b = Buffer.fromText("abc\ndef\n")
    var acc = 0
    for i in 0..<1_000_000 {
        let c = i % (b.lenChars + 1)
        acc &+= b.charToPoint(c).line &+ b.byteToChar(b.charToByte(c)) &+ b.utf16ToChar(b.charToUTF16(c))
    }
    if acc == -1 { print("") }
}
seeds["typing_replay_1000_keystrokes_100k_lines"] = {
    let editor = Editor.fromText(hundredK)
    for i in 0..<1000 {
        _ = try? editor.handle(.setSelections(SelectionSet([.cursor(min(i, editor.buffer.lenChars))])))
        _ = try? editor.handle(.insertText("a"))
    }
}
seeds["multi_cursor_edit_1000_cursors_100k_lines"] = {
    var b = Buffer.fromText(hundredK)
    var set = SelectionSet()
    let stride = max(1, b.lenChars / 1000)
    for i in 0..<1000 { set.add(.cursor(min(i * stride, b.lenChars))) }
    _ = try? EditEngine.insertText(&b, selections: set, text: "x")
}
seeds["scroll_sweep_100k_lines"] = {
    let editor = Editor.fromText(hundredK)
    for first in stride(from: 0, to: 100_000, by: 48) {
        _ = editor.frame(Viewport(first, 48, 800))
    }
}
seeds["frame_encode_60_rows"] = {
    let editor = Editor.fromText(fixtureLines(60))
    let frame = editor.frame(Viewport(0, 60, 800))
    _ = try? encode(frame)
}
seeds["fuzzy_top_k_100k_paths"] = {
    let candidates = (0..<100_000).map { "src/module_\($0)/file_\($0).rs" }
    _ = fuzzyTopK("mrs", candidates, 10)
}
seeds["find_all_literal_10mb"] = {
    let text = String(repeating: "let value = compute(input, 42);\n", count: 320_000)
    let buffer = Buffer.fromText(text)
    _ = try? findAll(buffer, "compute")
}

for name in seeds.keys.sorted() where opts.filter.isEmpty || name.contains(opts.filter) {
    let body = seeds[name]!
    let sample = measure(name, iterations: opts.iterations, warmup: opts.warmup, body)
    samples.append(sample)
    print(String(format: "%-48@ mean %@ p50 %@ p95 %@ p99 %@ max %@",
                 name as NSString, fmtMs(sample.meanNs) as NSString, fmtMs(sample.p50Ns) as NSString,
                 fmtMs(sample.p95Ns) as NSString, fmtMs(sample.p99Ns) as NSString, fmtMs(sample.maxNs) as NSString))
}

if let path = opts.jsonPath {
    struct Out: Encodable {
        let hardware: String
        let date: String
        let samples: [OutSample]
    }
    struct OutSample: Encodable {
        let name: String
        let iterations: Int
        let meanNs: Double
        let minNs: Double
        let p50Ns: Double
        let p95Ns: Double
        let p99Ns: Double
        let maxNs: Double
    }
    #if os(macOS)
    let hw = ProcessInfo.processInfo.processorCount.description + " cores"
    #else
    let hw = "\(ProcessInfo.processInfo.processorCount) cores"
    #endif
    let out = Out(hardware: hw, date: ISO8601DateFormatter().string(from: Date()),
                  samples: samples.map {
        OutSample(name: $0.name, iterations: $0.iterations, meanNs: $0.meanNs,
                  minNs: $0.minNs, p50Ns: $0.p50Ns, p95Ns: $0.p95Ns,
                  p99Ns: $0.p99Ns, maxNs: $0.maxNs)
    })
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try? enc.encode(out).write(to: URL(fileURLWithPath: path))
}
