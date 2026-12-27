import Foundation
import OldRegex
import KestrelRegex

typealias OldRx = OldRegex.Regex
typealias OldOpts = OldRegex.RegexOptions
typealias NewRx = KestrelRegex.Regex
typealias NewOpts = KestrelRegex.RegexOptions

func fixture(_ lines: Int) -> String {
    var s = ""
    s.reserveCapacity(lines * 70)
    for i in 0..<lines {
        s += "fn compute_\(i)(input: [Int], value: Int) -> Int { // αβγ 😀 cat 123\n"
        s += "    let result = input.reduce(value) { $0 + $1 * \(i) } // needle_function\n"
        s += "    return result + 42 // scatter cat _cat cat_ é\n"
    }
    return s
}

let text = fixture(6000) // ~1.1 MB
let textBytes = text.utf8.count
let big = fixture(24000) // ~4.4 MB

func measure(_ name: String, iterations: Int, _ body: () -> Int) {
    for _ in 0..<3 { _ = body() }
    var best = Double.infinity
    var total = 0.0
    var checksum = 0
    for _ in 0..<iterations {
        let clock = ContinuousClock()
        let elapsed = clock.measure { checksum &+= body() }
        let ns = Double(elapsed.components.seconds) * 1e9 + Double(elapsed.components.attoseconds) / 1e9
        best = min(best, ns)
        total += ns
    }
    let mean = total / Double(iterations)
    print("\(name)\tmean=\(String(format: "%.1f", mean)) ns\tbest=\(String(format: "%.1f", best)) ns\tchecksum=\(checksum)")
}

let rounds = 20

// 1. Literal find (present near end)
let oldLit = try! OldRx("needle_function")
let newLit = try! NewRx("needle_function")
measure("old literal-find present", iterations: rounds) { oldLit.find(in: big)?.start ?? -1 }
measure("new literal-find present", iterations: rounds) { newLit.find(in: big)?.start ?? -1 }
measure("old literal-find absent", iterations: rounds) { oldLit.find(in: big.replacingOccurrences(of: "needle_function", with: "needle_functioN"))?.start ?? -1 }
let oldAbsent = try! OldRx("zzzz_absent_token")
let newAbsent = try! NewRx("zzzz_absent_token")
measure("old literal-absent", iterations: rounds) { oldAbsent.find(in: big)?.start ?? -1 }
measure("new literal-absent", iterations: rounds) { newAbsent.find(in: big)?.start ?? -1 }

// 2. Regex find: word, digits, case-insensitive, line-anchored, captures
let oldWord = try! OldRx("\\w+")
let newWord = try! NewRx("\\w+")
measure("old word-find", iterations: rounds) { oldWord.find(in: text)?.start ?? -1 }
measure("new word-find", iterations: rounds) { newWord.find(in: text)?.start ?? -1 }
let oldDigits = try! OldRx("[0-9]+")
let newDigits = try! NewRx("[0-9]+")
measure("old digits-find", iterations: rounds) { oldDigits.find(in: text)?.start ?? -1 }
measure("new digits-find", iterations: rounds) { newDigits.find(in: text)?.start ?? -1 }
let oldCi = try! OldRx("needle_function", options: [.caseInsensitive, .multiLine])
let newCi = try! NewRx("needle_function", options: [.caseInsensitive, .multiLine])
measure("old literal-ci-find", iterations: rounds) { oldCi.find(in: text)?.start ?? -1 }
measure("new literal-ci-find", iterations: rounds) { newCi.find(in: text)?.start ?? -1 }
let oldLine = try! OldRx("^fn [a-z_]+\\(input:")
let newLine = try! NewRx("^fn [a-z_]+\\(input:")
measure("old line-find", iterations: rounds) { oldLine.find(in: text)?.start ?? -1 }
measure("new line-find", iterations: rounds) { newLine.find(in: text)?.start ?? -1 }
let oldCap = try! OldRx("fn (compute_[0-9]+)\\(([a-z]+):")
let newCap = try! NewRx("fn (compute_[0-9]+)\\(([a-z]+):")
measure("old captures-find", iterations: rounds) { oldCap.find(in: text)?.end ?? -1 }
measure("new captures-find", iterations: rounds) { newCap.find(in: text)?.end ?? -1 }
let oldGreek = try! OldRx("\\p{Greek}+")
let newGreek = try! NewRx("\\p{Greek}+")
measure("old greek-find", iterations: rounds) { oldGreek.find(in: text)?.start ?? -1 }
measure("new greek-find", iterations: rounds) { newGreek.find(in: text)?.start ?? -1 }

// 3. isMatch
measure("old isMatch", iterations: rounds) { oldDigits.isMatch(in: text) ? 1 : 0 }
measure("new isMatch", iterations: rounds) { newDigits.isMatch(in: text) ? 1 : 0 }

// 4. findAll counts
let oldCat = try! OldRx("\\bcat\\b")
let newCat = try! NewRx("\\bcat\\b")
measure("old findAll cat", iterations: 5) { oldCat.findAll(in: text).count }
measure("new findAll cat", iterations: 5) { newCat.findAll(in: text).count }
measure("old findAll digits", iterations: 5) { oldDigits.findAll(in: text).count }
measure("new findAll digits", iterations: 5) { newDigits.findAll(in: text).count }
measure("old findAll word", iterations: 5) { oldWord.findAll(in: text).count }
measure("new findAll word", iterations: 5) { newWord.findAll(in: text).count }

// 5. replaceAll
let oldRep = try! OldRx("([a-z])([0-9]+)")
let newRep = try! NewRx("([a-z])([0-9]+)")
measure("old replaceAll", iterations: 5) { oldRep.replaceAll(in: text, with: "$2$1").utf8.count }
measure("new replaceAll", iterations: 5) { newRep.replaceAll(in: text, with: "$2$1").utf8.count }

// 6. adversarial
let adversary = String(repeating: "a", count: 3000) + "c"
let oldAdv = try! OldRx("(a+)+b")
let newAdv = try! NewRx("(a+)+b")
measure("old adversary", iterations: 5) { oldAdv.find(in: adversary)?.start ?? -1 }
measure("new adversary", iterations: 5) { newAdv.find(in: adversary)?.start ?? -1 }

// 7. compile
measure("old compile", iterations: 50) { (try? OldRx("(?i)\\p{Greek}+\\b[a-z0-9]{2,4}(?:foo|bar)?$")) == nil ? 0 : 1 }
measure("new compile", iterations: 50) { (try? NewRx("(?i)\\p{Greek}+\\b[a-z0-9]{2,4}(?:foo|bar)?$")) == nil ? 0 : 1 }

print("textBytes=\(textBytes) bigBytes=\(big.utf8.count)")
