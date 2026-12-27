import XCTest
@testable import KestrelSearch

final class FuzzyEngineSwitchTests: XCTestCase {
    func testEngineSwitchPreservesMatchScoreIndicesBatchAndTopK() throws {
        let previous = FuzzyEngineSelection.current
        defer { FuzzyEngineSelection.current = previous }
        XCTAssertEqual(FuzzyEngineSelection.current, .blood)

        let cases: [(String, String)] = [
            ("mrs", "src/main.rs"),
            ("main", "src/MAIN.rs"),
            ("M", "src/main.rs"),
            ("Main", "src/Main.rs"),
            ("util", "src/util.rs"),
            ("util", "util/file.rs"),
            ("ä", "ÄPFEL.rs"),
            ("σ", "ΣΣ.rs"),
            ("ς", "ΣΣ.rs"),
            ("i", "İ.rs"),
            ("mé", "src/mé.rs"),
            ("rs", "sré/main.rs"),
            ("", "src/main.rs"),
            ("xyz", "src/main.rs"),
        ]
        let candidates = [
            "src/models.rs", "murus/file.txt", "src/mouse.rs", "src/main.rs",
            "README.md", "src/lib.rs", "src/Mé.rs", "src/MAIN.rs", "",
        ]

        var bloodMatch: [(Int32, [UInt32])?] = []
        var bloodScores: [Int32?] = []
        var bloodTop: [(String, Int, Int32, [UInt32])] = []
        for (q, c) in cases {
            bloodMatch.append(fuzzyMatch(q, c).map { ($0.score, $0.indices) })
        }
        for (q, _) in cases {
            bloodScores.append(contentsOf: fuzzyBatchScores(q, candidates))
        }
        for hit in fuzzyTopK("mrs", candidates, 5) {
            bloodTop.append((hit.candidate, hit.index, hit.score, hit.indices))
        }

        FuzzyEngineSelection.current = .swift
        XCTAssertEqual(FuzzyEngineSelection.current, .swift)
        var swiftMatch: [(Int32, [UInt32])?] = []
        var swiftScores: [Int32?] = []
        var swiftTop: [(String, Int, Int32, [UInt32])] = []
        for (q, c) in cases {
            swiftMatch.append(fuzzyMatch(q, c).map { ($0.score, $0.indices) })
            XCTAssertEqual(fuzzyScore(q, c), fuzzyMatch(q, c).map { UInt32(max(0, $0.score)) })
        }
        for (q, _) in cases {
            swiftScores.append(contentsOf: fuzzyBatchScores(q, candidates))
        }
        for hit in fuzzyTopK("mrs", candidates, 5) {
            swiftTop.append((hit.candidate, hit.index, hit.score, hit.indices))
        }

        XCTAssertEqual(swiftMatch.count, bloodMatch.count)
        for i in bloodMatch.indices {
            XCTAssertEqual(swiftMatch[i]?.0, bloodMatch[i]?.0, "case \(cases[i])")
            XCTAssertEqual(swiftMatch[i]?.1, bloodMatch[i]?.1, "case \(cases[i])")
        }
        XCTAssertEqual(swiftScores.count, bloodScores.count)
        for i in bloodScores.indices {
            XCTAssertEqual(swiftScores[i], bloodScores[i], "batch index \(i)")
        }
        XCTAssertEqual(swiftTop.count, bloodTop.count)
        for i in bloodTop.indices {
            XCTAssertEqual(swiftTop[i].0, bloodTop[i].0)
            XCTAssertEqual(swiftTop[i].1, bloodTop[i].1)
            XCTAssertEqual(swiftTop[i].2, bloodTop[i].2)
            XCTAssertEqual(swiftTop[i].3, bloodTop[i].3)
        }

        FuzzyEngineSelection.current = .blood
        XCTAssertEqual(fuzzyMatch("mrs", "src/main.rs")?.score, bloodMatch[0]?.0)
    }
}
