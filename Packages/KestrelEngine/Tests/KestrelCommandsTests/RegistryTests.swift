import XCTest
@testable import KestrelCommands

final class RegistryTests: XCTestCase {
    private func cmd(_ id: String) -> Command {
        Command(id: id, title: id, category: "editor")
    }

    // core/crates/commands/src/registry.rs::register_get_and_duplicate
    func testRegisterGetAndDuplicate() throws {
        var r = CommandRegistry()
        try r.register(cmd("editor.undo"))
        XCTAssertEqual(r.getByStr("editor.undo")?.title, "editor.undo")
        XCTAssertTrue(r.contains(CommandId("editor.undo")))
        do {
            try r.register(cmd("editor.undo"))
            XCTFail("expected duplicate error")
        } catch let error as RegisterError {
            XCTAssertEqual(error, RegisterError.duplicateId(CommandId("editor.undo")))
        }
        XCTAssertEqual(r.len, 1)
    }

    // core/crates/commands/src/registry.rs::empty_id_rejected
    func testEmptyIdRejected() {
        var r = CommandRegistry()
        do {
            try r.register(cmd(""))
            XCTFail("expected empty id error")
        } catch let error as RegisterError {
            XCTAssertEqual(error, .emptyId)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertTrue(r.isEmpty)
    }

    // core/crates/commands/src/registry.rs::remove_preserves_order_and_index
    func testRemovePreservesOrderAndIndex() throws {
        var r = CommandRegistry()
        for id in ["a.one", "a.two", "a.three"] {
            try r.register(cmd(id))
        }
        let removed = r.remove(CommandId("a.two"))
        XCTAssertEqual(removed?.id.asString, "a.two")
        XCTAssertEqual(r.commands.map { $0.id.asString }, ["a.one", "a.three"])
        XCTAssertNotNil(r.getByStr("a.three"))
        XCTAssertNil(r.remove(CommandId("a.two")))
    }

    // core/crates/commands/src/registry.rs::by_category_filters_in_order
    func testByCategoryFiltersInOrder() throws {
        var r = CommandRegistry()
        try r.register(Command(id: "e.one", title: "One", category: "editor"))
        try r.register(Command(id: "f.one", title: "One", category: "finder"))
        try r.register(Command(id: "e.two", title: "Two", category: "editor"))
        let editor = Category("editor")
        let titles = r.byCategory(editor).map { $0.title }
        XCTAssertEqual(titles, ["One", "Two"])
    }

    // core/crates/commands/src/registry.rs::ideavim_specs_register_without_duplicates
    func testIdeavimSpecsRegisterWithoutDuplicates() throws {
        let specs = ideavimCommands()
        XCTAssertFalse(specs.isEmpty)
        var ids = specs.map { $0.id.asString }
        let total = ids.count
        ids.sort()
        var unique: [String] = []
        for id in ids where unique.last != id {
            unique.append(id)
        }
        XCTAssertEqual(unique.count, total, "spec ids are unique")
        for c in specs {
            XCTAssertFalse(c.id.isEmpty)
            XCTAssertFalse(c.title.isEmpty)
        }

        // Empty registry takes every spec exactly once.
        var r = CommandRegistry()
        XCTAssertEqual(r.registerIdeavim(), total)
        XCTAssertEqual(r.len, total)
        XCTAssertEqual(r.registerIdeavim(), 0, "second registration adds none")
        // Move-line bindings from an ideavimrc resolve.
        XCTAssertEqual(
            r.getByStr("editor.moveLineDown")?.title,
            "Move Line Down"
        )
        XCTAssertNotNil(r.getByStr("editor.moveLineUp"))
        // Stubs are registered but marked unavailable.
        let blame = r.getByStr("git.toggleBlame")
        XCTAssertEqual(blame?.description, "Not available yet")
    }

    // core/crates/commands/src/registry.rs::ideavim_specs_merge_with_defaults
    func testIdeavimSpecsMergeWithDefaults() {
        let defaults = CommandRegistry.withDefaults()
        let specs = ideavimCommands()
        let overlap = specs.filter { defaults.contains($0.id) }.count
        let expectedAdded = specs.count - overlap
        let r = CommandRegistry.withDefaultsAndIdeavim()
        XCTAssertEqual(r.len, defaults.len + expectedAdded)
        for c in specs {
            XCTAssertTrue(r.contains(c.id), "missing \(c.id)")
        }
        // Defaults keep their titles for shared ids.
        XCTAssertEqual(r.getByStr("editor.saveAll")?.title, "Save All")
    }

    // core/crates/commands/src/registry.rs::defaults_are_registered
    func testDefaultsAreRegistered() {
        let r = CommandRegistry.withDefaults()
        XCTAssertNotNil(r.getByStr("workbench.showCommands"))
        XCTAssertFalse(r.isEmpty)
        for c in r {
            XCTAssertFalse(c.id.isEmpty)
            XCTAssertFalse(c.title.isEmpty)
        }
    }

    // core/crates/commands/src/registry.rs::id_and_category_string_conversions
    func testIdAndCategoryStringConversions() {
        let id = CommandId("editor.undo")
        XCTAssertEqual(id.asString, "editor.undo")
        XCTAssertEqual(id.description, "editor.undo")
        XCTAssertEqual(String(describing: id), "editor.undo")
        XCTAssertEqual(CommandId.new("editor.undo"), id)
        let idLiteral: CommandId = "editor.undo"
        XCTAssertEqual(idLiteral, id)
        XCTAssertFalse(id.isEmpty)
        XCTAssertTrue(CommandId("").isEmpty)

        let category = Category("editor")
        XCTAssertEqual(category.asString, "editor")
        XCTAssertEqual(category.description, "editor")
        XCTAssertEqual(String(describing: category), "editor")
        XCTAssertEqual(Category.new("editor"), category)
        let categoryLiteral: KestrelCommands.Category = "editor"
        XCTAssertEqual(categoryLiteral, category)
    }

    // core/crates/commands/src/registry.rs::with_description_preserves_identity_fields
    func testWithDescriptionPreservesIdentityFields() {
        let plain = Command(id: "editor.undo", title: "Undo", category: "editor")
        XCTAssertNil(plain.description)
        let described = plain.withDescription("Undo the last edit")
        XCTAssertEqual(described.id, plain.id)
        XCTAssertEqual(described.title, plain.title)
        XCTAssertEqual(described.category, plain.category)
        XCTAssertEqual(described.description, "Undo the last edit")
    }

    // core/crates/commands/src/registry.rs::register_error_display_and_source
    func testRegisterErrorDisplayAndSource() {
        XCTAssertEqual(
            RegisterError.emptyId.description,
            "command id must not be empty"
        )
        let dup = RegisterError.duplicateId(CommandId("editor.undo"))
        XCTAssertEqual(dup.description, "duplicate command id: editor.undo")
    }

    // core/crates/commands/src/registry.rs::clear_empties_and_allows_reregistration
    func testClearEmptiesAndAllowsReregistration() throws {
        var r = CommandRegistry()
        try r.register(cmd("editor.undo"))
        try r.register(cmd("editor.redo"))
        XCTAssertEqual(r.len, 2)
        r.clear()
        XCTAssertTrue(r.isEmpty)
        XCTAssertEqual(r.len, 0)
        XCTAssertTrue(r.commands.isEmpty)
        XCTAssertFalse(r.contains(CommandId("editor.undo")))
        XCTAssertNil(r.getByStr("editor.undo"))
        // The same id registers cleanly after a clear.
        try r.register(cmd("editor.undo"))
        XCTAssertEqual(r.len, 1)
    }

    // core/crates/commands/src/registry.rs::commands_slice_and_iter_agree
    func testCommandsSliceAndIterAgree() {
        let r = CommandRegistry.withDefaults()
        let viaSlice = r.commands.map { $0.id }
        let viaIter = r.map { $0.id }
        XCTAssertEqual(viaSlice, viaIter)
        XCTAssertEqual(viaSlice.count, r.len)
    }

    // core/crates/commands/src/registry.rs::duplicate_registration_preserves_the_original_command
    func testDuplicateRegistrationPreservesTheOriginalCommand() throws {
        var r = CommandRegistry()
        try r.register(Command(id: "editor.undo", title: "Undo", category: "editor"))
        do {
            try r.register(Command(id: "editor.undo", title: "Hijacked", category: "other"))
            XCTFail("expected duplicate error")
        } catch let error as RegisterError {
            XCTAssertEqual(error, .duplicateId(CommandId("editor.undo")))
        }
        let kept = r.getByStr("editor.undo")
        XCTAssertEqual(kept?.title, "Undo")
        XCTAssertEqual(kept?.category, Category("editor"))
        XCTAssertEqual(r.len, 1)
    }

    // core/crates/commands/src/registry.rs::remove_then_reregister_appends_at_the_end
    func testRemoveThenReregisterAppendsAtTheEnd() throws {
        var r = CommandRegistry()
        for id in ["a.one", "a.two", "a.three"] {
            try r.register(cmd(id))
        }
        XCTAssertNotNil(r.remove(CommandId("a.one")))
        XCTAssertNil(r.getByStr("a.one"))
        try r.register(cmd("a.one"))
        XCTAssertEqual(r.commands.map { $0.id.asString }, ["a.two", "a.three", "a.one"])
        XCTAssertEqual(r.get(CommandId("a.one"))?.title, "a.one")

        // Removing the last and the only remaining elements works too.
        XCTAssertNotNil(r.remove(CommandId("a.one")))
        XCTAssertNotNil(r.remove(CommandId("a.three")))
        XCTAssertNotNil(r.remove(CommandId("a.two")))
        XCTAssertTrue(r.isEmpty)
        XCTAssertNil(r.remove(CommandId("a.two")))
    }

    // core/crates/commands/src/registry.rs::with_defaults_has_the_exact_wire_stable_id_list
    func testWithDefaultsHasTheExactWireStableIdList() {
        let r = CommandRegistry.withDefaults()
        let ids = r.map { $0.id.asString }
        XCTAssertEqual(
            ids,
            [
                "workbench.showCommands",
                "finder.show",
                "editor.find",
                "editor.undo",
                "editor.redo",
                "editor.save",
                "editor.openKeybindings",
                "workbench.toggleTerminal",
                "editor.findNext",
                "editor.findPrevious",
                "editor.replace",
                "editor.goToLine",
                "editor.selectAll",
                "editor.addCursorBelow",
                "editor.addCursorAbove",
                "editor.selectAllOccurrences",
                "editor.formatDocument",
                "editor.toggleLineComment",
                "editor.saveAll",
                "file.new",
                "workbench.closeTab",
                "workbench.nextTab",
                "workbench.previousTab",
                "workbench.showSettings",
                "workbench.toggleWordWrap",
                "tasks.run",
                "vim.toggleMode",
                "vim.toNormalMode",
            ]
        )
        let save = r.getByStr("editor.save")
        XCTAssertEqual(save?.category, Category("file"))
        XCTAssertNil(save?.description)
        XCTAssertEqual(
            r.getByStr("workbench.showCommands")?.description,
            "Open the command palette"
        )
        XCTAssertEqual(
            r.getByStr("tasks.run")?.description,
            "Build and run the current file's task"
        )
        XCTAssertEqual(
            r.getByStr("editor.goToLine")?.title,
            "Go to Line…"
        )
    }
}
