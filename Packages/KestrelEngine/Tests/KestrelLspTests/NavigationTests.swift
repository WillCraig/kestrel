import KestrelTestSupport
// Ported from core/crates/lsp/src/navigation.rs
import XCTest

@testable import KestrelLsp

private enum FakeReply {
    case result(LspJSON)
    case error(code: Int64, message: String)
}

private final class FakeRequester: LspRequester, @unchecked Sendable {
    let replies: [String: FakeReply]
    private let recorded = LockedValue<[(String, LspJSON)]>([])

    init(replies: [String: FakeReply]) {
        self.replies = replies
    }

    var seen: [(String, LspJSON)] {
        recorded.with { $0 }
    }

    func requestValue(
        method: String,
        params: LspJSON,
        timeout: Duration
    ) async throws -> LspJSON {
        recorded.with { $0.append((method, params)) }
        guard let reply = replies[method] else { return .null }
        switch reply {
        case .result(let value):
            return value
        case .error(let code, let message):
            throw LspError.rpc(code: code, message: message, data: nil)
        }
    }
}

final class NavigationTests: XCTestCase {
    private func allProvidersCaps() -> LspJSON {
        lspObject([
            ("textDocumentSync", .int(2)),
            ("hoverProvider", .bool(true)),
            ("signatureHelpProvider", lspObject([("triggerCharacters", .array([.string("(")]))])),
            ("definitionProvider", .bool(true)),
            ("declarationProvider", .bool(true)),
            ("typeDefinitionProvider", .bool(true)),
            ("implementationProvider", .bool(true)),
            ("referencesProvider", .bool(true)),
            ("documentSymbolProvider", .bool(true)),
            ("workspaceSymbolProvider", .bool(true)),
            ("renameProvider", lspObject([("prepareProvider", .bool(true))])),
        ])
    }

    // core/crates/lsp/src/navigation.rs::goto_shapes_normalize_preserving_links_and_order
    func testGotoShapesNormalizePreservingLinksAndOrder() throws {
        let scalar = try GotoDefinitionResponse(
            json: parseLSPJSON(
                """
                {
                  "uri": "file:///ws/a.rs",
                  "range": {"start": {"line": 1, "character": 2}, "end": {"line": 1, "character": 5}}
                }
                """)!)
        let scalarOut = normalizeGotoResponse(scalar)
        XCTAssertEqual(scalarOut.count, 1)
        XCTAssertEqual(scalarOut[0].targetRange, range(1, 2, 1, 5))
        XCTAssertEqual(scalarOut[0].targetSelectionRange, range(1, 2, 1, 5))
        XCTAssertNil(scalarOut[0].originSelectionRange)
        XCTAssertEqual(scalarOut[0].toLocation().range, range(1, 2, 1, 5))

        let linked = try GotoDefinitionResponse(
            json: parseLSPJSON(
                """
                [{
                  "originSelectionRange": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}},
                  "targetUri": "file:///ws/b.rs",
                  "targetRange": {"start": {"line": 4, "character": 0}, "end": {"line": 9, "character": 1}},
                  "targetSelectionRange": {"start": {"line": 4, "character": 2}, "end": {"line": 4, "character": 7}}
                }]
                """)!)
        let linkedOut = normalizeGotoResponse(linked)
        XCTAssertEqual(linkedOut.count, 1)
        XCTAssertEqual(linkedOut[0].uri, "file:///ws/b.rs")
        XCTAssertEqual(linkedOut[0].targetRange, range(4, 0, 9, 1))
        XCTAssertEqual(linkedOut[0].selectionRange(), range(4, 2, 4, 7))
        XCTAssertEqual(linkedOut[0].originSelectionRange, range(0, 0, 0, 3))
    }

    // core/crates/lsp/src/navigation.rs::hover_wire_shapes_become_markdown
    func testHoverWireShapesBecomeMarkdown() throws {
        let cases: [(String, String)] = [
            (##"{"contents":{"kind":"markdown","value":"# hi"}}"##, "# hi"),
            (#"{"contents":{"kind":"plaintext","value":"plain"}}"#, "plain"),
            (#"{"contents":"just a string"}"#, "just a string"),
            (#"{"contents":{"language":"rust","value":"fn f()"}}"#, "```rust\nfn f()\n```"),
            (#"{"contents":{"language":"rust","value":"fn f()\n"}}"#, "```rust\nfn f()\n```"),
            (
                #"{"contents":["one",{"language":"py","value":"x = 1"}]}"#,
                "one\n\n```py\nx = 1\n```"
            ),
        ]
        for (wire, want) in cases {
            let hover = try Hover(json: parseLSPJSON(wire)!)
            let info = HoverInfo.fromHover(hover)
            XCTAssertEqual(info.markdown, want, "wire: \(wire)")
        }
        let withRange = try Hover(
            json: parseLSPJSON(
                """
                {
                  "contents": {"kind": "markdown", "value": "x"},
                  "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}
                }
                """)!)
        XCTAssertEqual(HoverInfo.fromHover(withRange).range, range(0, 0, 0, 1))
    }

    // core/crates/lsp/src/navigation.rs::signature_helpers_resolve_active_and_offsets
    func testSignatureHelpersResolveActiveAndOffsets() throws {
        let help = try SignatureHelp(
            json: parseLSPJSON(
                """
                {
                  "signatures": [
                    {"label": "f(a: i32)", "parameters": [{"label": [2, 3]}]},
                    {"label": "f(a: i32, b: i32)", "parameters": [{"label": "a: i32"}, {"label": [10, 11]}]}
                  ],
                  "activeSignature": 1,
                  "activeParameter": 1
                }
                """)!)
        let sig = try XCTUnwrap(activeSignature(help))
        XCTAssertEqual(sig.label, "f(a: i32, b: i32)")
        let param = try XCTUnwrap(activeParameter(help))
        XCTAssertEqual(parameterLabelText(param, signatureLabel: sig.label), "b")

        let help2 = try SignatureHelp(
            json: parseLSPJSON(
                """
                {
                  "signatures": [{"label": "g(x)", "activeParameter": 0, "parameters": [{"label": "x"}]}],
                  "activeParameter": 9
                }
                """)!)
        let p2 = try XCTUnwrap(activeParameter(help2))
        XCTAssertEqual(parameterLabelText(p2, signatureLabel: "g(x)"), "x")

        let help3 = try SignatureHelp(
            json: parseLSPJSON(
                """
                {"signatures": [{"label": "h()", "parameters": [{"label": [99, 200]}]}]}
                """)!)
        let p3 = try XCTUnwrap(activeParameter(help3))
        XCTAssertEqual(parameterLabelText(p3, signatureLabel: "h()"), "h()")

        let empty = try SignatureHelp(json: parseLSPJSON(#"{"signatures":[]}"#)!)
        XCTAssertNil(activeSignature(empty))
        XCTAssertNil(activeParameter(empty))
    }

    // core/crates/lsp/src/navigation.rs::document_symbols_flat_and_nested_normalize
    func testDocumentSymbolsFlatAndNestedNormalize() throws {
        let flatJSON = parseLSPJSON(
            """
            [{
              "name": "main", "kind": 12,
              "location": {"uri": "file:///ws/a.rs", "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 4}}},
              "containerName": "mod1"
            }]
            """)!
        let flat = try DocumentSymbolResponse(json: flatJSON)
        let flatNodes = normalizeDocumentSymbols(flat)
        XCTAssertEqual(flatNodes.count, 1)
        XCTAssertEqual(flatNodes[0].containerName, "mod1")
        XCTAssertEqual(flatNodes[0].selectionRange, range(0, 0, 0, 4))
        XCTAssertTrue(flatNodes[0].children.isEmpty)
        XCTAssertEqual(flatNodes[0].flatten().count, 1)

        let nestedJSON = parseLSPJSON(
            """
            [{
              "name": "outer", "kind": 5,
              "range": {"start": {"line": 0, "character": 0}, "end": {"line": 20, "character": 1}},
              "selectionRange": {"start": {"line": 0, "character": 6}, "end": {"line": 0, "character": 11}},
              "children": [{
                "name": "inner", "kind": 12, "detail": "fn inner()",
                "range": {"start": {"line": 2, "character": 4}, "end": {"line": 3, "character": 5}},
                "selectionRange": {"start": {"line": 2, "character": 7}, "end": {"line": 2, "character": 12}}
              }]
            }]
            """)!
        let nested = normalizeDocumentSymbols(try DocumentSymbolResponse(json: nestedJSON))
        XCTAssertEqual(nested.count, 1)
        XCTAssertEqual(nested[0].flatten().map { $0.name }, ["outer", "inner"])
        XCTAssertEqual(nested[0].children[0].detail, "fn inner()")
    }

    // core/crates/lsp/src/navigation.rs::workspace_symbols_flat_and_rangeless_normalize
    func testWorkspaceSymbolsFlatAndRangelessNormalize() throws {
        let flat = try WorkspaceSymbolResponse(
            json: parseLSPJSON(
                """
                [{
                  "name": "foo", "kind": 12,
                  "location": {"uri": "file:///ws/a.rs", "range": {"start": {"line": 1, "character": 0}, "end": {"line": 1, "character": 3}}}
                }]
                """)!)
        let hits = normalizeWorkspaceSymbols(flat)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].uri, "file:///ws/a.rs")
        XCTAssertEqual(hits[0].range, range(1, 0, 1, 3))

        let nested = try WorkspaceSymbolResponse(
            json: parseLSPJSON(
                """
                [{"name": "bar", "kind": 5, "location": {"uri": "file:///ws/b.rs"}}]
                """)!)
        let nestedHits = normalizeWorkspaceSymbols(nested)
        XCTAssertNil(nestedHits[0].range)
        XCTAssertEqual(nestedHits[0].uri, "file:///ws/b.rs")
    }

    // core/crates/lsp/src/navigation.rs::prepare_rename_response_folds_to_model
    func testPrepareRenameResponseFoldsToModel() throws {
        XCTAssertEqual(PrepareRenameInfo.fromResponse(nil), .notAvailable)
        let r = try PrepareRenameResponse(
            json: parseLSPJSON(
                """
                {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}}
                """)!)
        XCTAssertEqual(
            PrepareRenameInfo.fromResponse(r),
            .range(range: range(0, 0, 0, 3), placeholder: nil)
        )
        let withPlaceholder = try PrepareRenameResponse(
            json: parseLSPJSON(
                """
                {
                  "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}},
                  "placeholder": "old"
                }
                """)!)
        XCTAssertEqual(
            PrepareRenameInfo.fromResponse(withPlaceholder),
            .range(range: range(0, 0, 0, 3), placeholder: "old")
        )
        for (wire, want) in [
            (#"{"defaultBehavior":true}"#, PrepareRenameInfo.defaultBehavior),
            (#"{"defaultBehavior":false}"#, PrepareRenameInfo.notAvailable),
        ] {
            let parsed = try PrepareRenameResponse(json: parseLSPJSON(wire)!)
            XCTAssertEqual(PrepareRenameInfo.fromResponse(parsed), want)
        }
        XCTAssertTrue(PrepareRenameInfo.defaultBehavior.isRenameable)
        XCTAssertFalse(PrepareRenameInfo.notAvailable.isRenameable)
    }

    // core/crates/lsp/src/navigation.rs::provider_gating_reads_every_provider_form
    func testProviderGatingReadsEveryProviderForm() {
        let none = ServerCapabilities(raw: lspObject([]))
        for feature in NavigationFeature.allCases {
            XCTAssertFalse(providerSupported(none, feature), "\(feature)")
        }
        let all = ServerCapabilities(
            raw: parseLSPJSON(
                """
                {
                  "hoverProvider": true,
                  "signatureHelpProvider": {"triggerCharacters": ["("]},
                  "definitionProvider": true,
                  "declarationProvider": true,
                  "typeDefinitionProvider": {"id": "x"},
                  "implementationProvider": false,
                  "referencesProvider": {},
                  "documentSymbolProvider": true,
                  "workspaceSymbolProvider": {"resolveProvider": true},
                  "renameProvider": {"prepareProvider": true}
                }
                """)!)
        XCTAssertTrue(providerSupported(all, .hover))
        XCTAssertTrue(providerSupported(all, .signatureHelp))
        XCTAssertTrue(providerSupported(all, .definition))
        XCTAssertTrue(providerSupported(all, .declaration))
        XCTAssertTrue(providerSupported(all, .typeDefinition))
        XCTAssertFalse(providerSupported(all, .implementation))
        XCTAssertTrue(providerSupported(all, .references))
        XCTAssertTrue(providerSupported(all, .documentSymbol))
        XCTAssertTrue(providerSupported(all, .workspaceSymbol))
        XCTAssertTrue(providerSupported(all, .rename))
        XCTAssertTrue(providerSupported(all, .prepareRename))
    }

    // core/crates/lsp/src/navigation.rs::plan_from_changes_map_sorts_descending_and_documents_by_uri
    func testPlanFromChangesMapSortsDescendingAndDocumentsByURI() throws {
        let edit = WorkspaceEdit(
            raw: parseLSPJSON(
                """
                {"changes": {
                  "file:///ws/b.rs": [
                    {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}}, "newText": "b1"}
                  ],
                  "file:///ws/a.rs": [
                    {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}}, "newText": "a-top"},
                    {"range": {"start": {"line": 5, "character": 0}, "end": {"line": 5, "character": 3}}, "newText": "a-bottom"},
                    {"range": {"start": {"line": 2, "character": 1}, "end": {"line": 2, "character": 1}}, "newText": "a-insert"}
                  ]
                }}
                """)!)
        let plan = try WorkspaceEditPlan.fromWorkspaceEdit(edit)
        XCTAssertEqual(plan.editCount, 4)
        switch plan.operations[0] {
        case .edit(let doc):
            XCTAssertEqual(doc.uri, "file:///ws/a.rs")
            XCTAssertNil(doc.expectedVersion)
            XCTAssertEqual(doc.edits.map { $0.newText }, ["a-bottom", "a-insert", "a-top"])
        default:
            XCTFail("expected edit op")
        }
    }

    // core/crates/lsp/src/navigation.rs::plan_prefers_document_changes_and_preserves_operation_order
    func testPlanPrefersDocumentChangesAndPreservesOperationOrder() throws {
        let value = parseLSPJSON(
            """
            {
              "changes": {"file:///ws/ignored.rs": [
                {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}, "newText": "x"}
              ]},
              "documentChanges": [
                {"kind": "create", "uri": "file:///ws/new.rs"},
                {
                  "textDocument": {"uri": "file:///ws/a.rs", "version": 7},
                  "edits": [
                    {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}}, "newText": "n", "annotationId": "rename1"}
                  ]
                },
                {"kind": "rename", "oldUri": "file:///ws/old.rs", "newUri": "file:///ws/new2.rs", "options": {"ignoreIfExists": true}},
                {"kind": "delete", "uri": "file:///ws/gone.rs", "options": {"recursive": true}}
              ],
              "changeAnnotations": {"rename1": {"label": "Rename symbol"}}
            }
            """)!
        let plan = try WorkspaceEditPlan.fromWorkspaceEditValue(value)
        XCTAssertEqual(plan.operations.count, 4)
        if case .createFile(_, let overwrite, let ignore, _) = plan.operations[0] {
            XCTAssertFalse(overwrite)
            XCTAssertFalse(ignore)
        } else {
            XCTFail("expected create")
        }
        switch plan.operations[1] {
        case .edit(let doc):
            XCTAssertEqual(doc.expectedVersion, 7)
            XCTAssertEqual(doc.edits[0].annotationId, "rename1")
        default:
            XCTFail("expected edit op")
        }
        if case .renameFile(_, _, let overwrite, let ignore, _) = plan.operations[2] {
            XCTAssertTrue(ignore)
            XCTAssertFalse(overwrite)
        } else {
            XCTFail("expected rename")
        }
        if case .deleteFile(_, let recursive, let ignore, _) = plan.operations[3] {
            XCTAssertTrue(recursive)
            XCTAssertFalse(ignore)
        } else {
            XCTFail("expected delete")
        }
        XCTAssertEqual(plan.annotations["rename1"]?.label, "Rename symbol")
    }

    // core/crates/lsp/src/navigation.rs::plan_rejects_overlaps_inverted_ranges_and_dangling_annotations
    func testPlanRejectsOverlapsInvertedRangesAndDanglingAnnotations() throws {
        func wire(_ changes: String) -> WorkspaceEdit {
            WorkspaceEdit(raw: parseLSPJSON(changes)!)
        }
        let overlapping = wire(
            """
            {"changes": {"file:///ws/a.rs": [
              {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 5}}, "newText": "x"},
              {"range": {"start": {"line": 0, "character": 3}, "end": {"line": 0, "character": 4}}, "newText": "y"}
            ]}}
            """)
        XCTAssertThrowsError(try WorkspaceEditPlan.fromWorkspaceEdit(overlapping)) { error in
            if case NavigationError.invalidWorkspaceEdit = error {} else { XCTFail("\(error)") }
        }
        let sameStart = wire(
            """
            {"changes": {"file:///ws/a.rs": [
              {"range": {"start": {"line": 0, "character": 2}, "end": {"line": 0, "character": 2}}, "newText": "x"},
              {"range": {"start": {"line": 0, "character": 2}, "end": {"line": 0, "character": 4}}, "newText": "y"}
            ]}}
            """)
        XCTAssertThrowsError(try WorkspaceEditPlan.fromWorkspaceEdit(sameStart)) { error in
            if case NavigationError.invalidWorkspaceEdit = error {} else { XCTFail("\(error)") }
        }
        let inverted = wire(
            """
            {"changes": {"file:///ws/a.rs": [
              {"range": {"start": {"line": 0, "character": 5}, "end": {"line": 0, "character": 2}}, "newText": "x"}
            ]}}
            """)
        XCTAssertThrowsError(try WorkspaceEditPlan.fromWorkspaceEdit(inverted)) { error in
            if case NavigationError.invalidWorkspaceEdit = error {} else { XCTFail("\(error)") }
        }
        let dangling = parseLSPJSON(
            """
            {"documentChanges": [{
              "textDocument": {"uri": "file:///ws/a.rs", "version": null},
              "edits": [
                {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}, "newText": "x", "annotationId": "missing"}
              ]
            }]}
            """)!
        XCTAssertThrowsError(try WorkspaceEditPlan.fromWorkspaceEditValue(dangling)) { error in
            if case NavigationError.invalidWorkspaceEdit = error {} else { XCTFail("\(error)") }
        }
        let empty = try WorkspaceEditPlan.fromWorkspaceEdit(WorkspaceEdit(raw: lspObject([])))
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.editCount, 0)
    }

    // core/crates/lsp/src/navigation.rs::proptests::goto_normalization_preserves_order_and_count
    func testGotoNormalizationPreservesOrderAndCount() {
        var rng = SplitMix64(seed: 0x5001)
        let nameChars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        for _ in 0..<256 {
            let nameLength = 1 + rng.nextInt(upperBound: 8)
            let name = String(
                (0..<nameLength).map { _ in nameChars[rng.nextInt(upperBound: nameChars.count)] })
            let n = rng.nextInt(upperBound: 6)
            let locations = (0..<n).map { i in
                Location(uri: "file:///ws/\(name)\(i).rs", range: range(i, 0, i, 3))
            }
            let normalized = normalizeGotoResponse(.array(locations))
            XCTAssertEqual(normalized.count, locations.count)
            for (got, want) in zip(normalized, locations) {
                XCTAssertEqual(got.uri, want.uri)
                XCTAssertEqual(got.targetSelectionRange, want.range)
                XCTAssertNil(got.originSelectionRange)
            }
        }
    }

    // core/crates/lsp/src/navigation.rs::proptests::arbitrary_changes_yield_descending_nonoverlapping_plans_or_rejection
    func testArbitraryChangesYieldDescendingNonoverlappingPlansOrRejection() {
        var rng = SplitMix64(seed: 0x5002)
        let textChars = Array("abcdefghijklmnopqrstuvwxyz")
        let uri = "file:///ws/main.rs"
        for _ in 0..<256 {
            let count = rng.nextInt(upperBound: 9)
            var edits: [(Int, Int, String)] = []
            for _ in 0..<count {
                let start = rng.nextInt(upperBound: 20)
                let end = rng.nextInt(upperBound: 20)
                let textLength = rng.nextInt(upperBound: 4)
                let text = String(
                    (0..<textLength).map { _ in textChars[rng.nextInt(upperBound: textChars.count)]
                    })
                edits.append((start, end, text))
            }
            let editValues: [LspJSON] = edits.map { (start, end, text) in
                lspObject([
                    (
                        "range",
                        lspObject([
                            (
                                "start",
                                lspObject([("line", .int(0)), ("character", .int(Int64(start)))])
                            ),
                            (
                                "end",
                                lspObject([("line", .int(0)), ("character", .int(Int64(end)))])
                            ),
                        ])
                    ),
                    ("newText", .string(text)),
                ])
            }
            let wire = lspObject([
                (
                    "changes",
                    lspObject([
                        (uri, .array(editValues))
                    ])
                )
            ])
            switch Result(catching: { try WorkspaceEditPlan.fromWorkspaceEditValue(wire) }) {
            case .success(let plan):
                XCTAssertEqual(plan.operations.count, 1)
                guard case .edit(let doc) = plan.operations[0] else {
                    XCTFail("not an edit op")
                    continue
                }
                XCTAssertEqual(doc.edits.count, edits.count)
                for pair in zip(doc.edits, doc.edits.dropFirst()) {
                    XCTAssertGreaterThan(pair.0.range.start, pair.1.range.start)
                    XCTAssertGreaterThanOrEqual(pair.0.range.start, pair.1.range.end)
                }
                XCTAssertEqual(doc.edits.map { $0.newText }.sorted(), edits.map { $0.2 }.sorted())
            case .failure(let error):
                if case NavigationError.invalidWorkspaceEdit = error {
                } else {
                    XCTFail("unexpected error: \(error)")
                }
            }
        }
    }

    // MARK: - Fake requester service tests

    private func makeService(
        caps: LspJSON,
        replies: [(String, FakeReply)]
    ) -> (NavigationService<FakeRequester>, FakeRequester) {
        var map: [String: FakeReply] = [:]
        for (method, reply) in replies { map[method] = reply }
        let requester = FakeRequester(replies: map)
        let service = NavigationService(
            transport: requester,
            capabilities: ServerCapabilities(raw: caps)
        )
        return (service, requester)
    }

    // core/crates/lsp/src/navigation.rs::goto_family_references_hover_and_signature_over_fake_server
    func testGotoFamilyReferencesHoverAndSignatureOverFakeServer() async throws {
        let (service, requester) = makeService(
            caps: allProvidersCaps(),
            replies: [
                (
                    "textDocument/definition",
                    .result(
                        parseLSPJSON(
                            """
                            [{
                              "originSelectionRange": {"start": {"line": 3, "character": 4}, "end": {"line": 3, "character": 7}},
                              "targetUri": "file:///ws/lib.rs",
                              "targetRange": {"start": {"line": 0, "character": 0}, "end": {"line": 6, "character": 1}},
                              "targetSelectionRange": {"start": {"line": 0, "character": 3}, "end": {"line": 0, "character": 6}}
                            }]
                            """)!)
                ),
                (
                    "textDocument/declaration",
                    .result(
                        parseLSPJSON(
                            """
                            {"uri": "file:///ws/lib.rs", "range": {"start": {"line": 2, "character": 0}, "end": {"line": 2, "character": 3}}}
                            """)!)
                ),
                ("textDocument/typeDefinition", .result(.null)),
                ("textDocument/implementation", .result(.array([]))),
                (
                    "textDocument/references",
                    .result(
                        parseLSPJSON(
                            """
                            [
                              {"uri": "file:///ws/main.rs", "range": {"start": {"line": 3, "character": 4}, "end": {"line": 3, "character": 7}}},
                              {"uri": "file:///ws/lib.rs", "range": {"start": {"line": 0, "character": 3}, "end": {"line": 0, "character": 6}}}
                            ]
                            """)!)
                ),
                (
                    "textDocument/hover",
                    .result(
                        parseLSPJSON(
                            """
                            {
                              "contents": {"kind": "markdown", "value": "```rust\\nfn helper()\\n```\\n\\nDoes things."},
                              "range": {"start": {"line": 3, "character": 4}, "end": {"line": 3, "character": 7}}
                            }
                            """)!)
                ),
                (
                    "textDocument/signatureHelp",
                    .result(
                        parseLSPJSON(
                            """
                            {
                              "signatures": [{"label": "helper(x: i32) -> i32", "parameters": [{"label": [7, 13]}]}],
                              "activeSignature": 0,
                              "activeParameter": 0
                            }
                            """)!)
                ),
            ]
        )
        let uri = "file:///ws/main.rs"
        let at = pos(3, 5)
        let defs = try await service.definition(uri, at)
        XCTAssertEqual(defs.count, 1)
        XCTAssertEqual(defs[0].uri, "file:///ws/lib.rs")
        XCTAssertEqual(defs[0].selectionRange(), range(0, 3, 0, 6))
        XCTAssertEqual(defs[0].originSelectionRange, range(3, 4, 3, 7))

        let decls = try await service.declaration(uri, at)
        XCTAssertEqual(decls.count, 1)
        XCTAssertEqual(decls[0].targetRange, range(2, 0, 2, 3))
        let typeDefs = try await service.typeDefinition(uri, at)
        XCTAssertTrue(typeDefs.isEmpty)
        let impls = try await service.implementation(uri, at)
        XCTAssertTrue(impls.isEmpty)

        let refs = try await service.references(uri, at, includeDeclaration: true)
        XCTAssertEqual(refs.count, 2)
        XCTAssertEqual(refs[0].range, range(3, 4, 3, 7))

        let hoverValue = try await service.hover(uri, at)
        let hover = try XCTUnwrap(hoverValue)
        XCTAssertTrue(hover.markdown.contains("fn helper()"))
        XCTAssertEqual(hover.range, range(3, 4, 3, 7))

        let helpValue = try await service.signatureHelp(uri, at)
        let help = try XCTUnwrap(helpValue)
        let sig = try XCTUnwrap(activeSignature(help))
        let param = try XCTUnwrap(activeParameter(help))
        XCTAssertEqual(parameterLabelText(param, signatureLabel: sig.label), "x: i32")

        let seen = requester.seen
        XCTAssertEqual(
            seen.map { $0.0 },
            [
                "textDocument/definition",
                "textDocument/declaration",
                "textDocument/typeDefinition",
                "textDocument/implementation",
                "textDocument/references",
                "textDocument/hover",
                "textDocument/signatureHelp",
            ])
        XCTAssertEqual(seen[0].1["textDocument"]["uri"].asString, uri)
        XCTAssertEqual(seen[0].1["position"]["line"].asInt, 3)
        XCTAssertEqual(seen[0].1["position"]["character"].asInt, 5)
        XCTAssertEqual(seen[4].1["context"]["includeDeclaration"].asBool, true)
    }

    // core/crates/lsp/src/navigation.rs::document_and_workspace_symbols_over_fake_server
    func testDocumentAndWorkspaceSymbolsOverFakeServer() async throws {
        let (service, requester) = makeService(
            caps: allProvidersCaps(),
            replies: [
                (
                    "textDocument/documentSymbol",
                    .result(
                        parseLSPJSON(
                            """
                            [{
                              "name": "Widget", "kind": 5,
                              "range": {"start": {"line": 0, "character": 0}, "end": {"line": 9, "character": 1}},
                              "selectionRange": {"start": {"line": 0, "character": 6}, "end": {"line": 0, "character": 12}},
                              "children": [{
                                "name": "render", "kind": 6,
                                "range": {"start": {"line": 2, "character": 4}, "end": {"line": 4, "character": 5}},
                                "selectionRange": {"start": {"line": 2, "character": 7}, "end": {"line": 2, "character": 13}}
                              }]
                            }]
                            """)!)
                ),
                (
                    "workspace/symbol",
                    .result(
                        parseLSPJSON(
                            """
                            [{
                              "name": "render", "kind": 6,
                              "location": {"uri": "file:///ws/main.rs", "range": {"start": {"line": 2, "character": 7}, "end": {"line": 2, "character": 13}}},
                              "containerName": "Widget"
                            }]
                            """)!)
                ),
            ]
        )
        let symbols = try await service.documentSymbols("file:///ws/main.rs")
        XCTAssertEqual(symbols.count, 1)
        XCTAssertEqual(symbols[0].flatten().map { $0.name }, ["Widget", "render"])
        let hits = try await service.workspaceSymbols("render")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].containerName, "Widget")
        XCTAssertEqual(hits[0].range, range(2, 7, 2, 13))
        XCTAssertEqual(requester.seen[1].1["query"].asString, "render")
    }

    // core/crates/lsp/src/navigation.rs::prepare_rename_then_rename_produces_validated_plan
    func testPrepareRenameThenRenameProducesValidatedPlan() async throws {
        let (service, requester) = makeService(
            caps: allProvidersCaps(),
            replies: [
                (
                    "textDocument/prepareRename",
                    .result(
                        parseLSPJSON(
                            """
                            {
                              "range": {"start": {"line": 3, "character": 4}, "end": {"line": 3, "character": 10}},
                              "placeholder": "helper"
                            }
                            """)!)
                ),
                (
                    "textDocument/rename",
                    .result(
                        parseLSPJSON(
                            """
                            {"documentChanges": [{
                              "textDocument": {"uri": "file:///ws/main.rs", "version": 4},
                              "edits": [
                                {"range": {"start": {"line": 3, "character": 4}, "end": {"line": 3, "character": 10}}, "newText": "assist"},
                                {"range": {"start": {"line": 0, "character": 3}, "end": {"line": 0, "character": 9}}, "newText": "assist"}
                              ]
                            }]}
                            """)!)
                ),
            ]
        )
        let uri = "file:///ws/main.rs"
        let at = pos(3, 5)
        let prepared = try await service.prepareRename(uri, at)
        XCTAssertEqual(prepared, .range(range: range(3, 4, 3, 10), placeholder: "helper"))
        let plan = try await service.rename(uri, at, "assist")
        XCTAssertEqual(plan.editCount, 2)
        guard case .edit(let doc) = plan.operations[0] else {
            XCTFail("expected edit op")
            return
        }
        XCTAssertEqual(doc.expectedVersion, 4)
        XCTAssertEqual(doc.edits[0].range.start, pos(3, 4))
        XCTAssertEqual(doc.edits[1].range.start, pos(0, 3))
        XCTAssertTrue(doc.edits.allSatisfy { $0.newText == "assist" })
        XCTAssertEqual(requester.seen[1].1["newName"].asString, "assist")
    }

    // core/crates/lsp/src/navigation.rs::unsupported_capability_gates_locally_without_a_request
    func testUnsupportedCapabilityGatesLocallyWithoutARequest() async throws {
        let (service, requester) = makeService(
            caps: lspObject([("textDocumentSync", .int(2))]),
            replies: []
        )
        do {
            _ = try await service.hover("file:///ws/main.rs", pos(0, 0))
            XCTFail("expected Unsupported")
        } catch let error as NavigationError {
            if case .unsupported(let feature, _) = error {
                XCTAssertEqual(feature, .hover)
            } else {
                XCTFail("expected Unsupported, got \(error)")
            }
        }
        XCTAssertTrue(requester.seen.isEmpty, "gated request must not reach the server")
    }

    // core/crates/lsp/src/navigation.rs::method_not_found_maps_to_unsupported_and_other_rpcs_propagate
    func testMethodNotFoundMapsToUnsupportedAndOtherRPCsPropagate() async throws {
        let (service, requester) = makeService(
            caps: allProvidersCaps(),
            replies: [
                (
                    "textDocument/hover",
                    .error(code: ERROR_METHOD_NOT_FOUND, message: "no hover here")
                ),
                ("textDocument/rename", .error(code: ERROR_INVALID_PARAMS, message: "bad name")),
            ]
        )
        let uri = "file:///ws/main.rs"
        do {
            _ = try await service.hover(uri, pos(0, 0))
            XCTFail("expected Unsupported")
        } catch let error as NavigationError {
            if case .unsupported(let feature, _) = error {
                XCTAssertEqual(feature, .hover)
            } else {
                XCTFail("expected Unsupported, got \(error)")
            }
        }
        do {
            _ = try await service.rename(uri, pos(0, 0), "new_name")
            XCTFail("expected Lsp error")
        } catch let error as NavigationError {
            XCTAssertEqual(
                error, .lsp(.rpc(code: ERROR_INVALID_PARAMS, message: "bad name", data: nil)))
        }
        do {
            _ = try await service.rename(uri, pos(0, 0), "not valid")
            XCTFail("expected InvalidName")
        } catch let error as NavigationError {
            if case .invalidName = error {} else { XCTFail("expected InvalidName, got \(error)") }
        }
        do {
            _ = try await service.rename(uri, pos(0, 0), "")
            XCTFail("expected InvalidName")
        } catch let error as NavigationError {
            if case .invalidName = error {} else { XCTFail("expected InvalidName, got \(error)") }
        }
        do {
            _ = try await service.hover("not a uri", pos(0, 0))
            XCTFail("expected InvalidUri")
        } catch let error as NavigationError {
            if case .invalidUri = error {} else { XCTFail("expected InvalidUri, got \(error)") }
        }
        XCTAssertEqual(requester.seen.map { $0.0 }, ["textDocument/hover", "textDocument/rename"])
    }

    // core/crates/lsp/src/navigation.rs::overlapping_rename_edit_from_server_is_rejected
    func testOverlappingRenameEditFromServerIsRejected() async throws {
        let (service, _) = makeService(
            caps: allProvidersCaps(),
            replies: [
                (
                    "textDocument/rename",
                    .result(
                        parseLSPJSON(
                            """
                            {"changes": {"file:///ws/main.rs": [
                              {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 6}}, "newText": "x"},
                              {"range": {"start": {"line": 0, "character": 2}, "end": {"line": 0, "character": 8}}, "newText": "y"}
                            ]}}
                            """)!)
                )
            ]
        )
        do {
            _ = try await service.rename("file:///ws/main.rs", pos(0, 1), "renamed")
            XCTFail("expected InvalidWorkspaceEdit")
        } catch let error as NavigationError {
            if case .invalidWorkspaceEdit = error {
            } else {
                XCTFail("expected InvalidWorkspaceEdit, got \(error)")
            }
        }
    }
}
