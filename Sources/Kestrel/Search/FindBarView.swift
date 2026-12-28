import SwiftUI

/// In-file find/replace bar (issue #37, ⌘F): query and replace
/// fields with match-case / whole-word / regex toggles, the
/// `N of M` status, previous/next navigation (⌘G / ⌘⇧G also work
/// from the editor — see `EditorKeyCommands`), and Replace /
/// Replace All actions. The view is dumb: it binds the view
/// model's fields and forwards intents; the window owns the
/// editor jumps and edits so the same actions serve the Metal
/// editor and the `TextEditor` fallback.
///
/// Opens focused in the find field; Return finds the next match,
/// Escape closes (the window returns focus to the editor).
struct FindBarView: View {
    @ObservedObject var model: FindReplaceViewModel
    var onClose: () -> Void
    var onNext: () -> Void
    var onPrevious: () -> Void
    var onReplace: () -> Void
    var onReplaceAll: () -> Void
    /// Called when the query or options change, so the window
    /// recomputes matches against the current document text.
    var onParametersChanged: () -> Void

    @FocusState private var focusedField: Field?
    private enum Field: Hashable {
        case find, replace
    }

    init(
        model: FindReplaceViewModel,
        onClose: @escaping () -> Void,
        onNext: @escaping () -> Void,
        onPrevious: @escaping () -> Void,
        onReplace: @escaping () -> Void,
        onReplaceAll: @escaping () -> Void,
        onParametersChanged: @escaping () -> Void
    ) {
        self.model = model
        self.onClose = onClose
        self.onNext = onNext
        self.onPrevious = onPrevious
        self.onReplace = onReplace
        self.onReplaceAll = onReplaceAll
        self.onParametersChanged = onParametersChanged
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                optionToggle(
                    active: model.options.caseSensitive,
                    label: "Match Case", identifier: "findBar.caseSensitive") {
                        model.options.caseSensitive.toggle()
                    } content: {
                        Text("Aa").font(.system(.caption, design: .serif).bold())
                    }
                optionToggle(
                    active: model.options.wholeWord,
                    label: "Whole Word", identifier: "findBar.wholeWord") {
                        model.options.wholeWord.toggle()
                    } content: {
                        Text("ab").font(.system(.caption, design: .serif).bold())
                            .underline()
                    }
                optionToggle(
                    active: model.options.useRegex,
                    label: "Regular Expression", identifier: "findBar.regex") {
                        model.options.useRegex.toggle()
                    } content: {
                        Text(".*").font(.caption.bold())
                    }

                TextField("Find", text: $model.query)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    .frame(minWidth: 80, idealWidth: 180, maxWidth: 260)
                    .layoutPriority(1)
                    .disableAutocorrection(true)
                    .autocapitalization(.none)
                    .submitLabel(.search)
                    .focused($focusedField, equals: .find)
                    .onSubmit { onNext() }
                    .accessibilityLabel("Find")
                    .accessibilityIdentifier("findBar.query")

                Text(model.statusText)
                    .font(.caption.monospaced())
                    .foregroundStyle(model.errorMessage != nil ? Color.red : Color.secondary)
                    .lineLimit(1)
                    .accessibilityLabel(model.errorMessage ?? model.statusText)
                    .accessibilityIdentifier("findBar.status")

                Button {
                    onPrevious()
                } label: {
                    Label("Previous Match", systemImage: "chevron.up")
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
                .accessibilityLabel("Find previous")
                .accessibilityIdentifier("findBar.previous")

                Button {
                    onNext()
                } label: {
                    Label("Next Match", systemImage: "chevron.down")
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
                .accessibilityLabel("Find next")
                .accessibilityIdentifier("findBar.next")

                optionToggle(
                    active: model.isReplaceExpanded,
                    label: "Toggle Replace", identifier: "findBar.toggleReplace") {
                        model.isReplaceExpanded.toggle()
                        if model.isReplaceExpanded { focusedField = .replace }
                    } content: {
                        Image(systemName: "arrow.left.arrow.right")
                    }

                Button {
                    onClose()
                } label: {
                    Label("Close Find", systemImage: "xmark")
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
                .accessibilityLabel("Close find bar")
                .accessibilityIdentifier("findBar.close")
            }

            if model.isReplaceExpanded {
                HStack(spacing: 6) {
                    TextField("Replace", text: $model.replacement)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        .frame(minWidth: 80, idealWidth: 180, maxWidth: 260)
                        .layoutPriority(1)
                        .disableAutocorrection(true)
                        .autocapitalization(.none)
                        .focused($focusedField, equals: .replace)
                        .onSubmit { onReplace() }
                        .accessibilityLabel("Replace")
                        .accessibilityIdentifier("findBar.replacement")
                    Button("Replace") { onReplace() }
                        .disabled(model.currentMatch == nil)
                        .fixedSize()
                        .accessibilityIdentifier("findBar.replace")
                    Button("Replace All") { onReplaceAll() }
                        .disabled(model.matches.isEmpty)
                        .fixedSize()
                        .accessibilityIdentifier("findBar.replaceAll")
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(red: 0x1e / 255, green: 0x1e / 255, blue: 0x2a / 255))
        .onAppear { focusedField = .find }
        .onChange(of: model.query) { _, _ in onParametersChanged() }
        .onChange(of: model.options) { _, _ in onParametersChanged() }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
        // Contain: without it, this label/identifier overwrite
        // every child's in the AX tree (issue #82) — the query
        // field, status, and buttons all reported as "findBar"
        // (exposed by the issue #74 Scratchpad journey Find leg).
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Find and replace bar")
        .accessibilityIdentifier("findBar")
    }

    /// One option toggle: bordered when active, plain otherwise,
    /// with the option's name as its VoiceOver label.
    @ViewBuilder
    private func optionToggle<Content: View>(
        active: Bool, label: String, identifier: String,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Button(action: action) {
            content()
                .frame(minWidth: 26, minHeight: 24)
                .padding(.horizontal, 2)
        }
        .buttonStyle(.plain)
        .background(
            active ? Color.white.opacity(0.16) : Color.clear,
            in: RoundedRectangle(cornerRadius: 5))
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(Color.white.opacity(active ? 0.22 : 0.10), lineWidth: 1))
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .accessibilityIdentifier(identifier)
    }
}
