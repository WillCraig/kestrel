import KestrelTestSupport
// Ported from core/crates/lsp/src/completion.rs
import XCTest

@testable import KestrelLsp

final class CompletionTests: XCTestCase {
    private func item(_ label: String) -> CompletionItem {
        CompletionItem(label: label)
    }

    private func tabstops(_ expanded: ExpandedSnippet) -> [(UInt32, Int, Int)] {
        expanded.tabstops.map { ($0.index, $0.start, $0.end) }
    }

    private func isCharBoundary(_ text: String, _ byteOffset: Int) -> Bool {
        let bytes = Array(text.utf8)
        if byteOffset == 0 || byteOffset == bytes.count { return true }
        return (bytes[byteOffset] & 0xC0) != 0x80
    }

    // core/crates/lsp/src/completion.rs::snippet_plain_text_and_escapes
    func testSnippetPlainTextAndEscapes() {
        var e = expandSnippet("hello")
        XCTAssertEqual(e.text, "hello")
        XCTAssertEqual(tabstops(e).map { $0.0 }, [0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [5])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [5])

        e = expandSnippet(#"cost \$5 \\ done \}"#)
        XCTAssertEqual(e.text, "cost $5 \\ done }")
        XCTAssertEqual(expandSnippet(#"a\nb"#).text, #"a\nb"#)
        XCTAssertEqual(expandSnippet("a$").text, "a$")
        XCTAssertEqual(expandSnippet("$ ").text, "$ ")
    }

    // core/crates/lsp/src/completion.rs::snippet_tabstops_in_tab_order
    func testSnippetTabstopsInTabOrder() {
        var e = expandSnippet("fn ${1:name}(${2}) -> $3 { $0 }")
        XCTAssertEqual(e.text, "fn name() ->  {  }")
        XCTAssertEqual(tabstops(e).map { $0.0 }, [1, 2, 3, 0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [3, 8, 13, 16])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [7, 8, 13, 16])

        e = expandSnippet("$0 ${1:x}")
        XCTAssertEqual(tabstops(e).map { $0.0 }, [1, 0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [1, 0])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [2, 0])

        e = expandSnippet("${1:x}${2:y}")
        XCTAssertEqual(tabstops(e).map { $0.0 }, [1, 2, 0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [0, 1, 2])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [1, 2, 2])
    }

    // core/crates/lsp/src/completion.rs::snippet_placeholders_nest
    func testSnippetPlaceholdersNest() {
        var e = expandSnippet("${1:foo ${2:bar} baz}")
        XCTAssertEqual(e.text, "foo bar baz")
        XCTAssertEqual(tabstops(e).map { $0.0 }, [1, 2, 0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [0, 4, 11])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [11, 7, 11])

        e = expandSnippet("a${1:}b")
        XCTAssertEqual(tabstops(e).map { $0.0 }, [1, 0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [1, 2])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [1, 2])

        e = expandSnippet("${1:pick ${2|one,two|}}")
        XCTAssertEqual(e.text, "pick one")
        let choice = e.tabstops.first { $0.index == 2 }
        XCTAssertEqual(choice?.choices, ["one", "two"])
    }

    // core/crates/lsp/src/completion.rs::snippet_choices_first_wins_and_escapes
    func testSnippetChoicesFirstWinsAndEscapes() {
        var e = expandSnippet("${1|one,two,three|}")
        XCTAssertEqual(e.text, "one")
        let stop = e.tabstops[0]
        XCTAssertEqual(stop.choices, ["one", "two", "three"])
        XCTAssertEqual(stop.start, 0)
        XCTAssertEqual(stop.end, 3)

        e = expandSnippet(#"${1|a\,b,c\|d,e\\f|}"#)
        XCTAssertEqual(e.text, "a,b")
        XCTAssertEqual(e.tabstops[0].choices, ["a,b", "c|d", #"e\f"#])

        e = expandSnippet("${1|,x|}")
        XCTAssertEqual(e.tabstops[0].choices, ["", "x"])
        XCTAssertEqual(e.text, "")
    }

    // core/crates/lsp/src/completion.rs::snippet_mirrored_tabstops_link
    func testSnippetMirroredTabstopsLink() {
        var e = expandSnippet("${1:foo} + $1 + ${1}")
        XCTAssertEqual(e.text, "foo + foo + foo")
        XCTAssertEqual(tabstops(e).map { $0.0 }, [1, 1, 1, 0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [0, 6, 12, 15])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [3, 9, 15, 15])

        e = expandSnippet("$1=${1:x}")
        XCTAssertEqual(e.text, "=x")
        XCTAssertEqual(tabstops(e).map { $0.0 }, [1, 1, 0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [0, 1, 2])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [0, 2, 2])
    }

    // core/crates/lsp/src/completion.rs::snippet_variables_resolve_and_default
    func testSnippetVariablesResolveAndDefault() {
        let vars: (String) -> String? = { name in
            name == "TM_SELECTED_TEXT" ? "sel" : nil
        }
        var e = Snippet.parse("a $TM_SELECTED_TEXT b ${TM_SELECTED_TEXT} ${MISSING:def} $MISSING")
            .expand(vars)
        XCTAssertEqual(e.text, "a sel b sel def ")
        e = Snippet.parse("${MISSING:${1:x}}").expand(vars)
        XCTAssertEqual(e.text, "x")
        XCTAssertEqual(tabstops(e).map { $0.0 }, [1, 0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [0, 1])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [1, 1])
    }

    // core/crates/lsp/src/completion.rs::snippet_malformed_degrades_to_literal_without_panicking
    func testSnippetMalformedDegradesToLiteralWithoutPanicking() {
        let inputs = [
            "${", "${1", "${1:", "${1|a,b", "${1|a,b}", "${}", "${|}",
            "${x", "${1x}", "${99999999999999999999999}",
            "${1/.*/replacement/}", "${TM_SELECTED_TEXT/.*/",
            "$9x${", "}${$\\",
        ]
        for input in inputs {
            let e = expandSnippet(input)
            for stop in e.tabstops {
                XCTAssertLessThanOrEqual(stop.start, stop.end, input)
                XCTAssertLessThanOrEqual(stop.end, e.text.utf8.count, input)
                XCTAssertTrue(isCharBoundary(e.text, stop.start), input)
                XCTAssertTrue(isCharBoundary(e.text, stop.end), input)
            }
        }
        XCTAssertEqual(expandSnippet("${1:abc").text, "${1:abc")
        XCTAssertEqual(expandSnippet("${1/.*/x/}").text, "")
        XCTAssertEqual(tabstops(expandSnippet("${1/.*/x/}")).map { $0.0 }, [1, 0])
        XCTAssertEqual(tabstops(expandSnippet("${1/.*/x/}")).map { $0.1 }, [0, 0])
        XCTAssertEqual(tabstops(expandSnippet("${1/.*/x/}")).map { $0.2 }, [0, 0])
    }

    // core/crates/lsp/src/completion.rs::snippet_deep_nesting_is_capped
    func testSnippetDeepNestingIsCapped() {
        var input = ""
        for _ in 0..<200 { input += "${1:" }
        input += "x"
        for _ in 0..<200 { input += "}" }
        let e = expandSnippet(input)
        XCTAssertTrue(e.text.contains("x"))
        for stop in e.tabstops {
            XCTAssertLessThanOrEqual(stop.end, e.text.utf8.count)
        }
        let shallow = expandSnippet("${1:${2:${3:deep}}}")
        XCTAssertEqual(shallow.text, "deep")
        XCTAssertEqual(Array(tabstops(shallow).prefix(3)).map { $0.0 }, [1, 2, 3])
        XCTAssertEqual(Array(tabstops(shallow).prefix(3)).map { $0.1 }, [0, 0, 0])
        XCTAssertEqual(Array(tabstops(shallow).prefix(3)).map { $0.2 }, [4, 4, 4])
    }

    // core/crates/lsp/src/completion.rs::snippet_nested_unclosed_placeholders_terminate_quickly
    func testSnippetNestedUnclosedPlaceholdersTerminateQuickly() {
        var input = ""
        for _ in 0..<200 { input += "${1:" }
        var start = Date()
        var e = expandSnippet(input)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
        XCTAssertEqual(e.text, input)
        XCTAssertEqual(tabstops(e).map { $0.0 }, [0])
        XCTAssertEqual(tabstops(e).map { $0.1 }, [input.utf8.count])
        XCTAssertEqual(tabstops(e).map { $0.2 }, [input.utf8.count])

        input = ""
        for _ in 0..<200 { input += "${FOO:" }
        start = Date()
        e = expandSnippet(input)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
        XCTAssertEqual(e.text, input)

        input = ""
        for _ in 0..<100 { input += "${1:" }
        input += String(repeating: "x", count: 10_000)
        start = Date()
        e = expandSnippet(input)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
        XCTAssertEqual(e.text, input)

        for fragment in ["${1|", "${1/.*/x/"] {
            input = ""
            for _ in 0..<200 { input += fragment }
            start = Date()
            e = expandSnippet(input)
            XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, fragment)
            XCTAssertEqual(e.text, input)
        }

        input = ""
        for _ in 0..<5000 { input += "${1:" }
        start = Date()
        e = expandSnippet(input)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
        XCTAssertEqual(e.text, input)
    }

    // core/crates/lsp/src/completion.rs::snippet_unicode_ranges_are_byte_offsets
    func testSnippetUnicodeRangesAreByteOffsets() {
        let e = expandSnippet("héllo ${1:wörld} 🎉")
        XCTAssertEqual(e.text, "héllo wörld 🎉")
        let stop = e.tabstops.first { $0.index == 1 }!
        let bytes = Array(e.text.utf8)
        XCTAssertEqual(String(decoding: bytes[stop.start..<stop.end], as: UTF8.self), "wörld")
    }

    private func snippetish(_ rng: inout SplitMix64) -> String {
        let alphabet: [Unicode.Scalar] = [
            "$", "{", "}", ":", ",", "|", "\\", "1", "a", "_", "/", "é",
        ]
        let length = rng.nextInt(upperBound: 49)
        var view = String.UnicodeScalarView()
        for _ in 0..<length {
            view.append(alphabet[rng.nextInt(upperBound: alphabet.count)])
        }
        return String(view)
    }

    // core/crates/lsp/src/completion.rs::proptest_invariants::expansion_invariants
    func testExpansionInvariants() {
        var rng = SplitMix64(seed: 0x4001)
        for _ in 0..<256 {
            let input = snippetish(&rng)
            let e = expandSnippet(input)
            for stop in e.tabstops {
                XCTAssertLessThanOrEqual(stop.start, stop.end)
                XCTAssertLessThanOrEqual(stop.end, e.text.utf8.count)
                XCTAssertTrue(isCharBoundary(e.text, stop.start))
                XCTAssertTrue(isCharBoundary(e.text, stop.end))
                if let choices = stop.choices {
                    XCTAssertFalse(choices.isEmpty)
                }
            }
            let keys = e.tabstops.map { (($0.index == 0 ? 1 : 0), $0.index) }
            var sorted = keys
            sorted.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
            XCTAssertEqual(keys.map { "\($0.0):\($0.1)" }, sorted.map { "\($0.0):\($0.1)" })
            XCTAssertTrue(e.tabstops.contains { $0.index == 0 })
        }
    }

    // core/crates/lsp/src/completion.rs::proptest_invariants::refilter_invariants
    func testRefilterInvariants() {
        var rng = SplitMix64(seed: 0x4002)
        for _ in 0..<256 {
            let labelCount = rng.nextInt(upperBound: 13)
            let labels = (0..<labelCount).map { _ in snippetish(&rng) }
            let query = snippetish(&rng)
            let items = labels.map { item($0) }
            let session = CompletionSession.fromItems(TriggerPolicy(), items, false)
            let hits = session.refilter(query: query, limit: 100)
            var seen = Set<Int>()
            for hit in hits {
                XCTAssertTrue(seen.insert(hit.index).inserted)
                let expectedScore = fuzzyScore(query, filterText(hit.item)).map {
                    Int(min(UInt64($0), UInt64(Int32.max)))
                }
                XCTAssertEqual(hit.score, expectedScore)
                let charCount = query.unicodeScalars.count
                XCTAssertEqual(hit.matchedIndices.count, query.isEmpty ? 0 : charCount)
            }
            for pair in zip(hits, hits.dropFirst()) {
                let a = pair.0
                let b = pair.1
                XCTAssertTrue(
                    a.score > b.score || (a.score == b.score && a.index < b.index),
                    "order violated"
                )
            }
        }
    }

    // core/crates/lsp/src/completion.rs::trigger_policy_from_options_and_characters
    func testTriggerPolicyFromOptionsAndCharacters() {
        let options = CompletionOptions(
            triggerCharacters: [".", "::", "#"],
            resolveProvider: true
        )
        let policy = TriggerPolicy.fromOptions(options)
        XCTAssertTrue(policy.resolveProvider)
        XCTAssertTrue(policy.isTriggerCharacter("."))
        XCTAssertTrue(policy.isTriggerCharacter("::"))
        XCTAssertFalse(policy.isTriggerCharacter("a"))
        XCTAssertFalse(policy.isTriggerCharacter(""))
        XCTAssertEqual(policy.triggerForCharacter("."), .triggerCharacter("."))
        XCTAssertNil(policy.triggerForCharacter("x"))

        let caps = ServerCapabilities(
            raw: lspObject([
                (
                    "completionProvider",
                    lspObject([
                        ("resolveProvider", .bool(true)),
                        ("triggerCharacters", .array([.string("."), .string("::"), .string("#")])),
                    ])
                )
            ]))
        let fromCaps = TriggerPolicy.fromCapabilities(caps)
        XCTAssertEqual(fromCaps?.triggerCharacters, [".", "::", "#"])
        XCTAssertNil(TriggerPolicy.fromCapabilities(ServerCapabilities()))
        XCTAssertEqual(TriggerPolicy.fromProvider(caps), fromCaps)
    }

    // core/crates/lsp/src/completion.rs::trigger_kinds_map_to_lsp_context
    func testTriggerKindsMapToLspContext() {
        let cases: [(CompletionTrigger, Int, String?)] = [
            (.manual, 1, nil),
            (.triggerCharacter("."), 2, "."),
            (.incompleteRefresh, 3, nil),
        ]
        for (trigger, kind, character) in cases {
            XCTAssertEqual(trigger.kind, kind)
            XCTAssertEqual(trigger.triggerCharacter, character)
            let context = trigger.toContext()
            XCTAssertEqual(context.triggerKind, kind)
            XCTAssertEqual(context.triggerCharacter, character)
        }
    }

    // core/crates/lsp/src/completion.rs::refilter_ranks_by_score_then_server_order
    func testRefilterRanksByScoreThenServerOrder() {
        let session = CompletionSession.fromItems(
            TriggerPolicy(),
            [item("mother"), item("main_function"), item("domain"), item("xyz")],
            false
        )
        var hits = session.refilter(query: "mai", limit: 100)
        let labels = hits.map { $0.item.label }
        XCTAssertEqual(labels.first, "main_function")
        XCTAssertFalse(labels.contains("xyz"))
        XCTAssertEqual(hits[0].matchedIndices, [0, 1, 2])
        XCTAssertEqual(hits[0].index, 1)

        hits = session.refilter(query: "", limit: 100)
        XCTAssertTrue(hits.allSatisfy { $0.score == 0 && $0.matchedIndices.isEmpty })
        XCTAssertEqual(hits.map { $0.index }, [0, 1, 2, 3])

        XCTAssertEqual(session.refilter(query: "", limit: 2).count, 2)
        XCTAssertTrue(session.refilter(query: "", limit: 0).isEmpty)
        session.dismiss()
        XCTAssertFalse(session.isActive)
        XCTAssertTrue(session.isEmpty)
    }

    // core/crates/lsp/src/completion.rs::refilter_uses_filter_text_and_preselect
    func testRefilterUsesFilterTextAndPreselect() {
        var preselected = item("zzz_label")
        preselected.preselect = true
        var filtered = item("display_label")
        filtered.filterText = "main"
        let session = CompletionSession.fromItems(
            TriggerPolicy(),
            [item("mother"), preselected, filtered],
            false
        )
        var hits = session.refilter(query: "mai", limit: 100)
        XCTAssertEqual(hits[0].item.label, "display_label")
        hits = session.refilter(query: "", limit: 100)
        XCTAssertEqual(hits[0].item.label, "zzz_label")
    }

    // core/crates/lsp/src/completion.rs::apply_response_drops_stale_generations
    func testApplyResponseDropsStaleGenerations() {
        let session = CompletionSession(policy: TriggerPolicy())
        let g1 = session.beginRequest()
        let g2 = session.beginRequest()
        XCTAssertGreaterThan(g2, g1)
        XCTAssertFalse(session.applyResponse(g1, .array([item("old")])))
        XCTAssertTrue(session.isEmpty)
        XCTAssertTrue(
            session.applyResponse(
                g2,
                .list(CompletionList(isIncomplete: true, items: [item("new")]))
            ))
        XCTAssertTrue(session.isActive)
        XCTAssertTrue(session.isIncomplete)
        XCTAssertEqual(session.items[0].label, "new")
        let g3 = session.beginRequest()
        XCTAssertTrue(session.applyResponse(g3, nil))
        XCTAssertFalse(session.isActive)
        let g4 = session.beginRequest()
        session.dismiss()
        XCTAssertFalse(session.applyResponse(g4, .array([item("x")])))
    }

    // core/crates/lsp/src/completion.rs::expand_item_precedence_and_formats
    func testExpandItemPrecedenceAndFormats() {
        let plain = item("hello")
        var insertion = expandItem(plain)
        XCTAssertEqual(insertion.text, "hello")
        XCTAssertTrue(insertion.tabstops.isEmpty)

        var edited = item("hello")
        edited.insertText = "hi"
        XCTAssertEqual(expandItem(edited).text, "hi")

        edited.insertTextFormat = .snippet
        edited.textEdit = .edit(TextEdit(range: range(0, 0, 0, 5), newText: "fn ${1:f}()$0"))
        insertion = expandItem(edited)
        XCTAssertEqual(insertion.text, "fn f()")
        XCTAssertEqual(insertion.tabstops.map { $0.index }, [1, 0])
        XCTAssertEqual(insertion.tabstops.map { $0.start }, [3, 6])
        XCTAssertEqual(insertion.tabstops.map { $0.end }, [4, 6])

        var replaced = item("hello")
        replaced.textEdit = .insertAndReplace(
            InsertReplaceEdit(
                newText: "replaced",
                insert: range(0, 0, 0, 2),
                replace: range(0, 0, 0, 5)
            ))
        XCTAssertEqual(expandItem(replaced).text, "replaced")
    }

    // MARK: - Fake server behaviour tests

    private func serverInitialize(
        _ server: LspTransport<InMemoryEndpoint, InMemoryEndpoint>,
        capabilities: LspJSON
    ) async throws {
        let req = try await serverNext(server)
        XCTAssertEqual(req["method"], .string("initialize"))
        try await server.send(
            lspObject([
                ("jsonrpc", .string("2.0")),
                ("id", req["id"]),
                ("result", lspObject([("capabilities", capabilities)])),
            ]))
        let initialized = try await serverNext(server)
        XCTAssertEqual(initialized["method"], .string("initialized"))
    }

    private func initializedClient(
        capabilities: LspJSON,
        handler: any LspHandler = NullHandler()
    ) async throws -> (LspClient, LspTransport<InMemoryEndpoint, InMemoryEndpoint>) {
        let (client, server) = makeClientPair(handler: handler)
        let handshake = Task {
            () async throws -> LspTransport<InMemoryEndpoint, InMemoryEndpoint> in
            try await serverInitialize(server, capabilities: capabilities)
            return server
        }
        _ = try await client.initialize(
            params: initializeParams(capabilities: defaultClientCapabilities()),
            timeout: .seconds(5)
        )
        let readyServer = try await handshake.value
        return (client, readyServer)
    }

    private func completionCaps(_ resolve: Bool) -> LspJSON {
        lspObject([
            ("positionEncoding", .string("utf-16")),
            ("textDocumentSync", .int(2)),
            (
                "completionProvider",
                lspObject([
                    ("resolveProvider", .bool(resolve)),
                    ("triggerCharacters", .array([.string("."), .string(":")])),
                ])
            ),
        ])
    }

    // core/crates/lsp/src/completion.rs::manual_trigger_then_local_refilter_without_round_trips
    func testManualTriggerThenLocalRefilterWithoutRoundTrips() async throws {
        let (client, server) = try await initializedClient(capabilities: completionCaps(true))
        let seen = LockedValue<[LspJSON]>([])
        let serverTask = Task {
            let req = try await serverNext(server)
            seen.with { $0.append(req) }
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", req["id"]),
                    (
                        "result",
                        .array([
                            lspObject([("label", .string("mother"))]),
                            lspObject([("label", .string("main_function"))]),
                            lspObject([("label", .string("domain"))]),
                        ])
                    ),
                ]))
            return server
        }

        let negotiated = try XCTUnwrap(client.negotiated())
        let policy = try XCTUnwrap(TriggerPolicy.fromProvider(negotiated))
        XCTAssertTrue(policy.isTriggerCharacter("."))
        XCTAssertTrue(policy.resolveProvider)

        let session = CompletionSession(policy: policy)
        try await session.request(
            client: client,
            uri: "file:///ws/main.rs",
            position: pos(0, 0),
            trigger: .manual,
            timeout: .seconds(5)
        )
        XCTAssertTrue(session.isActive)
        XCTAssertFalse(session.isIncomplete)
        XCTAssertEqual(session.len, 3)

        let requests = seen.with { $0 }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0]["method"], .string("textDocument/completion"))
        XCTAssertEqual(requests[0]["params"]["context"]["triggerKind"].asInt, 1)
        XCTAssertFalse(requests[0]["params"]["context"].hasKey("triggerCharacter"))
        XCTAssertEqual(requests[0]["params"]["textDocument"]["uri"].asString, "file:///ws/main.rs")

        for query in ["ma", "mai", "main"] {
            let outcome = try await session.handleQueryChange(
                client: client,
                uri: "file:///ws/main.rs",
                position: pos(0, 0),
                query: query,
                limit: 100,
                timeout: .seconds(5)
            )
            switch outcome {
            case .local(let hits):
                XCTAssertEqual(hits[0].item.label, "main_function", "query \(query)")
            default:
                XCTFail("query \(query): expected Local")
            }
        }
        let _ = try await serverTask.value
        XCTAssertEqual(seen.with { $0.count }, 1, "local typing must not round-trip")
    }

    // core/crates/lsp/src/completion.rs::trigger_character_request_carries_kind_2
    func testTriggerCharacterRequestCarriesKind2() async throws {
        let (client, server) = try await initializedClient(capabilities: completionCaps(false))
        let captured = LockedValue<LspJSON?>(nil)
        let serverTask = Task {
            let req = try await serverNext(server)
            captured.with { $0 = req }
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", req["id"]),
                    (
                        "result",
                        lspObject([
                            ("isIncomplete", .bool(false)),
                            ("items", .array([lspObject([("label", .string("field"))])])),
                        ])
                    ),
                ]))
        }
        let negotiated = try XCTUnwrap(client.negotiated())
        let policy = try XCTUnwrap(TriggerPolicy.fromProvider(negotiated))
        let trigger = try XCTUnwrap(policy.triggerForCharacter("."))
        let session = CompletionSession(policy: policy)
        try await session.request(
            client: client,
            uri: "file:///ws/a.rs",
            position: pos(3, 7),
            trigger: trigger,
            timeout: .seconds(5)
        )
        XCTAssertEqual(session.items[0].label, "field")
        try await serverTask.value
        let req = try XCTUnwrap(captured.with { $0 })
        XCTAssertEqual(req["params"]["context"]["triggerKind"].asInt, 2)
        XCTAssertEqual(req["params"]["context"]["triggerCharacter"].asString, ".")
        XCTAssertEqual(req["params"]["position"]["line"].asInt, 3)
        XCTAssertEqual(req["params"]["position"]["character"].asInt, 7)
    }

    // core/crates/lsp/src/completion.rs::incomplete_list_reasks_with_kind_3_on_next_keystroke
    func testIncompleteListReasksWithKind3OnNextKeystroke() async throws {
        let (client, server) = try await initializedClient(capabilities: completionCaps(true))
        let requests = LockedValue<[LspJSON]>([])
        let serverTask = Task {
            let first = try await serverNext(server)
            requests.with { $0.append(first["params"]["context"]) }
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", first["id"]),
                    (
                        "result",
                        lspObject([
                            ("isIncomplete", .bool(true)),
                            (
                                "items",
                                .array([
                                    lspObject([("label", .string("alpha"))]),
                                    lspObject([("label", .string("alpine"))]),
                                ])
                            ),
                        ])
                    ),
                ]))
            let second = try await serverNext(server)
            requests.with { $0.append(second["params"]["context"]) }
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", second["id"]),
                    (
                        "result",
                        lspObject([
                            ("isIncomplete", .bool(false)),
                            (
                                "items",
                                .array([
                                    lspObject([("label", .string("alpine"))]),
                                    lspObject([("label", .string("alpha"))]),
                                    lspObject([("label", .string("alps"))]),
                                ])
                            ),
                        ])
                    ),
                ]))
        }
        let negotiated = try XCTUnwrap(client.negotiated())
        let policy = try XCTUnwrap(TriggerPolicy.fromProvider(negotiated))
        let session = CompletionSession(policy: policy)
        try await session.request(
            client: client,
            uri: "file:///ws/a.rs",
            position: pos(0, 3),
            trigger: .manual,
            timeout: .seconds(5)
        )
        XCTAssertTrue(session.isIncomplete)

        let firstOutcome = try await session.handleQueryChange(
            client: client,
            uri: "file:///ws/a.rs",
            position: pos(0, 4),
            query: "alp",
            limit: 100,
            timeout: .seconds(5)
        )
        switch firstOutcome {
        case .refreshed(let hits): XCTAssertEqual(hits.count, 3)
        default: XCTFail("expected Refreshed")
        }
        XCTAssertFalse(session.isIncomplete)
        let contexts = requests.with { $0 }
        XCTAssertEqual(contexts.count, 2)
        XCTAssertEqual(contexts[1]["triggerKind"].asInt, 3)

        let secondOutcome = try await session.handleQueryChange(
            client: client,
            uri: "file:///ws/a.rs",
            position: pos(0, 5),
            query: "alpi",
            limit: 100,
            timeout: .seconds(5)
        )
        switch secondOutcome {
        case .local(let hits): XCTAssertEqual(hits[0].item.label, "alpine")
        default: XCTFail("expected Local")
        }
        try await serverTask.value
        XCTAssertEqual(requests.with { $0.count }, 2)
    }

    // core/crates/lsp/src/completion.rs::resolve_on_selection_fetches_documentation
    func testResolveOnSelectionFetchesDocumentation() async throws {
        let (client, server) = try await initializedClient(capabilities: completionCaps(true))
        let serverTask = Task {
            let completion = try await serverNext(server)
            XCTAssertEqual(completion["method"], .string("textDocument/completion"))
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", completion["id"]),
                    (
                        "result",
                        .array([
                            lspObject([
                                ("label", .string("println")),
                                ("data", lspObject([("index", .int(0))])),
                            ])
                        ])
                    ),
                ]))
            let resolveReq = try await serverNext(server)
            XCTAssertEqual(resolveReq["method"], .string("completionItem/resolve"))
            XCTAssertEqual(resolveReq["params"]["label"].asString, "println")
            XCTAssertEqual(resolveReq["params"]["data"]["index"].asInt, 0)
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", resolveReq["id"]),
                    (
                        "result",
                        lspObject([
                            ("label", .string("println")),
                            (
                                "documentation",
                                lspObject([
                                    ("kind", .string("markdown")),
                                    ("value", .string("Prints to stdout.")),
                                ])
                            ),
                        ])
                    ),
                ]))
        }
        let negotiated = try XCTUnwrap(client.negotiated())
        let policy = try XCTUnwrap(TriggerPolicy.fromProvider(negotiated))
        let session = CompletionSession(policy: policy)
        try await session.request(
            client: client,
            uri: "file:///ws/a.rs",
            position: pos(0, 0),
            trigger: .manual,
            timeout: .seconds(5)
        )
        XCTAssertNil(session.items[0].documentation)
        let resolved = try await session.resolveIndex(
            client: client, index: 0, timeout: .seconds(5))
        if case .markupContent(let content)? = resolved.documentation {
            XCTAssertEqual(content.value, "Prints to stdout.")
        } else {
            XCTFail("expected resolved documentation")
        }
        XCTAssertNotNil(session.items[0].documentation)
        do {
            _ = try await session.resolveIndex(client: client, index: 9, timeout: .seconds(1))
            XCTFail("expected InvalidState")
        } catch let error as LspError {
            if case .invalidState = error {} else { XCTFail("expected InvalidState, got \(error)") }
        }
        try await serverTask.value
    }

    // core/crates/lsp/src/completion.rs::resolve_is_skipped_without_resolve_provider
    func testResolveIsSkippedWithoutResolveProvider() async throws {
        let (clientEndpoint, serverEndpoint) = InMemoryEndpoint.makePair()
        let client = LspClient(
            reader: clientEndpoint, writer: clientEndpoint, handler: NullHandler())
        let server = LspTransport(reader: serverEndpoint, writer: serverEndpoint)
        let handshake = Task {
            try await serverInitialize(server, capabilities: completionCaps(false))
            return server
        }
        _ = try await client.initialize(
            params: initializeParams(capabilities: defaultClientCapabilities()),
            timeout: .seconds(5)
        )
        let readyServer = try await handshake.value
        let sawResolve = LockedValue<Bool>(false)
        let serverTask = Task {
            let req = try await serverNext(readyServer)
            try await readyServer.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", req["id"]),
                    ("result", .array([lspObject([("label", .string("thing"))])])),
                ]))
            try? await Task.sleep(for: .milliseconds(300))
            if serverEndpoint.bufferedCount > 0 {
                sawResolve.with { $0 = true }
            }
        }
        let negotiated = try XCTUnwrap(client.negotiated())
        let policy = try XCTUnwrap(TriggerPolicy.fromProvider(negotiated))
        XCTAssertFalse(policy.resolveProvider)
        let session = CompletionSession(policy: policy)
        try await session.request(
            client: client,
            uri: "file:///ws/a.rs",
            position: pos(0, 0),
            trigger: .manual,
            timeout: .seconds(5)
        )
        let resolved = try await session.resolveIndex(
            client: client, index: 0, timeout: .seconds(5))
        XCTAssertEqual(resolved.label, "thing")
        try await serverTask.value
        XCTAssertFalse(sawResolve.with { $0 }, "must not call resolve without a provider")
    }

    // core/crates/lsp/src/completion.rs::null_and_error_responses
    func testNullOrErrorResponses() async throws {
        let (client, server) = try await initializedClient(capabilities: completionCaps(true))
        let serverTask = Task {
            let first = try await serverNext(server)
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", first["id"]),
                    ("result", .null),
                ]))
            let second = try await serverNext(server)
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", second["id"]),
                    (
                        "error",
                        lspObject([
                            ("code", .int(-32603)),
                            ("message", .string("no completions today")),
                        ])
                    ),
                ]))
        }
        let negotiated = try XCTUnwrap(client.negotiated())
        let policy = try XCTUnwrap(TriggerPolicy.fromProvider(negotiated))
        let session = CompletionSession(policy: policy)
        try await session.request(
            client: client,
            uri: "file:///ws/a.rs",
            position: pos(0, 0),
            trigger: .manual,
            timeout: .seconds(5)
        )
        XCTAssertFalse(session.isActive, "null result deactivates the session")
        let outcome = try await session.handleQueryChange(
            client: client,
            uri: "file:///ws/a.rs",
            position: pos(0, 1),
            query: "x",
            limit: 100,
            timeout: .seconds(1)
        )
        if case .inactive = outcome {} else { XCTFail("expected Inactive") }

        do {
            try await session.request(
                client: client,
                uri: "file:///ws/a.rs",
                position: pos(0, 0),
                trigger: .manual,
                timeout: .seconds(5)
            )
            XCTFail("expected Rpc error")
        } catch let error as LspError {
            if case .rpc(let code, _, _) = error {
                XCTAssertEqual(code, -32603)
            } else {
                XCTFail("expected Rpc, got \(error)")
            }
        }
        XCTAssertFalse(session.isActive)
        try await serverTask.value
    }
}
