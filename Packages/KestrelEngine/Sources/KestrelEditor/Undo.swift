// Ported from core/crates/editor/src/undo.rs
import Foundation

public protocol UndoableEdit {
    func inverted() -> Self
}

public let GROUP_WINDOW_MS: UInt64 = 300
public let DEFAULT_MAX_TRANSACTIONS = 1024
public let DEFAULT_MAX_EDITS = 65_536
public typealias NodeId = UInt64

public struct UndoConfig: Equatable, Sendable {
    public var maxTransactions: Int
    public var maxEdits: Int
    public var groupWindowMs: UInt64

    public init(maxTransactions: Int = DEFAULT_MAX_TRANSACTIONS,
                maxEdits: Int = DEFAULT_MAX_EDITS,
                groupWindowMs: UInt64 = GROUP_WINDOW_MS) {
        self.maxTransactions = max(1, maxTransactions)
        self.maxEdits = max(1, maxEdits)
        self.groupWindowMs = groupWindowMs
    }
    public static let `default` = UndoConfig()
}

public struct RecordOptions: Equatable, Sendable {
    public var groupable: Bool
    public var cursorJump: Bool
    public init(groupable: Bool = false, cursorJump: Bool = false) {
        self.groupable = groupable; self.cursorJump = cursorJump
    }
    public static let typing = RecordOptions(groupable: true, cursorJump: false)
    public static let standalone = RecordOptions(groupable: false, cursorJump: false)
    public static let typingAfterJump = RecordOptions(groupable: true, cursorJump: true)
}

public struct UndoStep<E, S> {
    public var edits: [E]
    public var selection: S
    public var from: NodeId
    public var to: NodeId
}

public struct UndoTransaction<E, S> {
    public var edits: [E]
    public var selectionBefore: S
    public var selectionAfter: S
    public var createdAtMs: UInt64
    public var lastEditAtMs: UInt64
    public var len: Int { edits.count }
    public var isEmpty: Bool { edits.isEmpty }
}

public struct UndoNodeInfo<S> {
    public var id: NodeId
    public var parent: NodeId?
    public var children: [NodeId]
    public var preferredChild: NodeId?
    public var createdAtMs: UInt64
    public var editCount: Int
    public var selectionAfter: S
}

public enum UndoError: Error, Equatable {
    case transactionAlreadyOpen
    case noTransactionOpen
    case unknownNode(NodeId)
    case prunedNode(NodeId)
    case notChildOfCurrent(node: NodeId, current: NodeId)
}

private struct UndoNode<E, S> {
    var parent: NodeId?
    var children: [NodeId] = []
    var preferredChild: NodeId?
    var transaction: UndoTransaction<E, S>?
    var createdAtMs: UInt64
    var selectionAfter: S
}

private struct OpenTransaction<E, S> {
    var edits: [E]
    var selectionBefore: S
    var selectionAfter: S
    var startedAtMs: UInt64
    var lastEditAtMs: UInt64
    var explicit: Bool
    var groupable: Bool
}

/// A branching undo tree over edits `E` with selections of type `S`.
public struct UndoTree<E: UndoableEdit, S: Equatable> {
    private var nodes: [UndoNode<E, S>?]
    private var current: NodeId = 0
    public private(set) var config: UndoConfig
    private var pending: OpenTransaction<E, S>?
    private var retainedTransactions = 0
    private var retainedEdits = 0

    public init(initialSelection: S, config: UndoConfig = .default) {
        self.config = config
        nodes = [UndoNode(parent: nil, transaction: nil, createdAtMs: 0, selectionAfter: initialSelection)]
    }

    public var currentNode: NodeId { current }
    public var rootNode: NodeId {
        var id = current
        while let parent = parentOf(id) { id = parent }
        return id
    }
    public func parentOf(_ node: NodeId) -> NodeId? {
        guard let n = slot(node) else { return nil }
        return n.parent
    }
    public func contains(_ node: NodeId) -> Bool { slot(node) != nil }
    public var nodeCount: Int { nodes.compactMap { $0 }.count }
    public var transactionCount: Int { retainedTransactions }
    public var editCount: Int { retainedEdits }
    public var pendingEdits: [E] { pending?.edits ?? [] }
    public var pendingEditCount: Int { pending?.edits.count ?? 0 }
    public var isTransactionOpen: Bool { pending?.explicit ?? false }
    public var canUndo: Bool {
        if pendingEditCount > 0 { return true }
        return slot(current)?.transaction != nil
    }
    public var canRedo: Bool {
        if pending != nil { return false }
        guard let child = slot(current)?.preferredChild else { return false }
        return slot(child)?.transaction != nil
    }
    public func nodeInfo(_ node: NodeId) -> UndoNodeInfo<S>? {
        guard let n = slot(node) else { return nil }
        return UndoNodeInfo(id: node, parent: n.parent, children: n.children,
                            preferredChild: n.preferredChild, createdAtMs: n.createdAtMs,
                            editCount: n.transaction?.edits.count ?? 0,
                            selectionAfter: n.selectionAfter)
    }
    public func transaction(_ node: NodeId) -> UndoTransaction<E, S>? { slot(node)?.transaction }
    public func childrenOf(_ node: NodeId) -> [NodeId]? { slot(node)?.children }
    public func selectionAt(_ node: NodeId) -> S? { slot(node)?.selectionAfter }
    public var history: [NodeId] {
        nodes.enumerated().compactMap { (i, s) -> NodeId? in s == nil ? nil : NodeId(i) }
            .sorted { a, b in
                let ta = slot(a)?.createdAtMs ?? 0
                let tb = slot(b)?.createdAtMs ?? 0
                return ta != tb ? ta < tb : a < b
            }
    }
    public func pathFromRoot(_ node: NodeId) -> [NodeId]? {
        if !contains(node) { return nil }
        var path = [node]
        var cur = node
        while let parent = parentOf(cur) {
            path.append(parent)
            cur = parent
        }
        return path.reversed()
    }
    public mutating func nodeAtOrBeforeTime(_ atMs: UInt64) -> NodeId? {
        commitOpen()
        for id in history.reversed() {
            let t = slot(id)?.createdAtMs ?? 0
            if t <= atMs { return contains(id) ? id : nil }
        }
        return contains(0) ? 0 : nil
    }

    // MARK: Recording

    @discardableResult
    public mutating func record(_ edit: E, selectionBefore: S, selectionAfter: S,
                                atMs: UInt64, options: RecordOptions = .standalone) throws -> NodeId? {
        if isTransactionOpen {
            pending!.edits.append(edit)
            pending!.selectionAfter = selectionAfter
            pending!.lastEditAtMs = atMs
            return nil
        }
        if pending != nil {
            let joins = options.groupable && !options.cursorJump
                && (pending!.groupable && atMs >= pending!.lastEditAtMs
                    && atMs - pending!.lastEditAtMs <= config.groupWindowMs)
            if joins {
                pending!.edits.append(edit)
                pending!.selectionAfter = selectionAfter
                pending!.lastEditAtMs = atMs
                return nil
            }
            commitOpen()
        }
        pending = OpenTransaction(edits: [edit], selectionBefore: selectionBefore,
                                  selectionAfter: selectionAfter, startedAtMs: atMs,
                                  lastEditAtMs: atMs, explicit: false, groupable: options.groupable)
        if options.groupable { return nil }
        return commitOpen()
    }

    public mutating func beginTransaction(selectionBefore: S, atMs: UInt64) throws {
        if isTransactionOpen { throw UndoError.transactionAlreadyOpen }
        commitOpen()
        pending = OpenTransaction(edits: [], selectionBefore: selectionBefore,
                                  selectionAfter: selectionBefore, startedAtMs: atMs,
                                  lastEditAtMs: atMs, explicit: true, groupable: false)
    }

    public mutating func recordInTransaction(_ edit: E, selectionAfter: S, atMs: UInt64) throws {
        guard isTransactionOpen else { throw UndoError.noTransactionOpen }
        pending!.edits.append(edit)
        pending!.selectionAfter = selectionAfter
        pending!.lastEditAtMs = atMs
    }

    @discardableResult
    public mutating func endTransaction(atMs: UInt64) throws -> NodeId? {
        guard isTransactionOpen else { throw UndoError.noTransactionOpen }
        if atMs > pending!.lastEditAtMs { pending!.lastEditAtMs = atMs }
        return commitOpen()
    }

    public mutating func abortTransaction() throws -> [E] {
        guard isTransactionOpen else { throw UndoError.noTransactionOpen }
        let edits = pending!.edits
        pending = nil
        return edits
    }

    @discardableResult
    public mutating func flushPending() -> NodeId? {
        if isTransactionOpen { return nil }
        return commitOpen()
    }

    // MARK: Navigation

    public mutating func undo() -> UndoStep<E, S>? {
        commitOpen()
        let from = current
        guard let node = slot(from), let tx = node.transaction, let parent = node.parent else { return nil }
        let edits = tx.edits.reversed().map { $0.inverted() }
        let selection = tx.selectionBefore
        setPreferred(parent, child: from)
        current = parent
        return UndoStep(edits: Array(edits), selection: selection, from: from, to: parent)
    }

    public mutating func redo() -> UndoStep<E, S>? {
        commitOpen()
        guard let child = slot(current)?.preferredChild else { return nil }
        return try? stepToChild(child)
    }

    public mutating func redoTo(_ child: NodeId) throws -> UndoStep<E, S> {
        commitOpen()
        try validate(child)
        if parentOf(child) != current {
            throw UndoError.notChildOfCurrent(node: child, current: current)
        }
        return try stepToChild(child)
    }

    public mutating func switchBranch(_ child: NodeId) throws -> UndoStep<E, S> {
        try redoTo(child)
    }

    public mutating func jumpTo(_ target: NodeId) throws -> UndoStep<E, S> {
        commitOpen()
        try validate(target)
        let from = current
        if target == from {
            return UndoStep(edits: [], selection: selectionAt(from)!, from: from, to: target)
        }
        var upChain: [NodeId] = []
        var cur = from
        while true {
            upChain.append(cur)
            guard let p = parentOf(cur) else { break }
            cur = p
        }
        let ancestors = Array(upChain.reversed())
        var downChain: [NodeId] = []
        cur = target
        while !ancestors.contains(cur) {
            downChain.append(cur)
            cur = parentOf(cur)!
        }
        let lca = cur
        var edits: [E] = []
        for id in upChain {
            if id == lca { break }
            if let tx = transaction(id) { edits.append(contentsOf: tx.edits.reversed().map { $0.inverted() }) }
            if let p = parentOf(id) { setPreferred(p, child: id) }
        }
        downChain.reverse()
        for id in downChain {
            if let tx = transaction(id) { edits.append(contentsOf: tx.edits) }
            if let p = parentOf(id) { setPreferred(p, child: id) }
        }
        let selection = selectionAt(target)!
        current = target
        return UndoStep(edits: edits, selection: selection, from: from, to: target)
    }

    public mutating func jumpEarlier() -> UndoStep<E, S>? {
        commitOpen()
        let h = history
        guard let pos = h.firstIndex(of: current), pos > 0 else { return nil }
        return try? jumpTo(h[pos - 1])
    }

    public mutating func jumpLater() -> UndoStep<E, S>? {
        commitOpen()
        let h = history
        guard let pos = h.firstIndex(of: current), pos + 1 < h.count else { return nil }
        return try? jumpTo(h[pos + 1])
    }

    public mutating func jumpToTime(_ atMs: UInt64) -> UndoStep<E, S>? {
        guard let target = nodeAtOrBeforeTime(atMs) else { return nil }
        return try? jumpTo(target)
    }

    // MARK: Internals

    private func slot(_ node: NodeId) -> UndoNode<E, S>? {
        guard node < UInt64(nodes.count) else { return nil }
        return nodes[Int(node)]
    }

    private mutating func setPreferred(_ node: NodeId, child: NodeId?) {
        guard node < UInt64(nodes.count), var n = nodes[Int(node)] else { return }
        n.preferredChild = child
        nodes[Int(node)] = n
    }

    private func validate(_ node: NodeId) throws {
        if slot(node) != nil { return }
        if node < UInt64(nodes.count) { throw UndoError.prunedNode(node) }
        throw UndoError.unknownNode(node)
    }

    private mutating func stepToChild(_ child: NodeId) throws -> UndoStep<E, S> {
        let from = current
        guard let node = slot(child), let tx = node.transaction else {
            throw UndoError.prunedNode(child)
        }
        setPreferred(from, child: child)
        current = child
        return UndoStep(edits: tx.edits, selection: tx.selectionAfter, from: from, to: child)
    }

    @discardableResult
    private mutating func commitOpen() -> NodeId? {
        guard let open = pending else { return nil }
        pending = nil
        if open.edits.isEmpty { return nil }
        let tx = UndoTransaction(edits: open.edits, selectionBefore: open.selectionBefore,
                                 selectionAfter: open.selectionAfter,
                                 createdAtMs: open.startedAtMs, lastEditAtMs: open.lastEditAtMs)
        retainedTransactions += 1
        retainedEdits += open.edits.count
        let id = NodeId(nodes.count)
        let parent = current
        nodes.append(UndoNode(parent: parent, transaction: tx, createdAtMs: open.startedAtMs,
                              selectionAfter: open.selectionAfter))
        if var p = nodes[Int(parent)] {
            p.children.append(id)
            p.preferredChild = id
            nodes[Int(parent)] = p
        }
        current = id
        prune()
        return id
    }

    private var overCap: Bool {
        retainedTransactions > config.maxTransactions || retainedEdits > config.maxEdits
    }

    private mutating func prune() {
        while overCap && retainedTransactions > 0 {
            if pruneOldestDeadLeaf() { continue }
            if pruneOldestOnCurrentChain() { continue }
            break
        }
    }

    private mutating func pruneOldestDeadLeaf() -> Bool {
        var ancestors: [NodeId] = []
        var cur = current
        while true {
            ancestors.append(cur)
            guard let p = parentOf(cur) else { break }
            cur = p
        }
        var candidate: (NodeId, UInt64)?
        for (i, maybe) in nodes.enumerated() {
            guard let n = maybe, NodeId(i) != current, !ancestors.contains(NodeId(i)),
                  n.children.isEmpty, n.transaction != nil else { continue }
            if let c = candidate {
                if (n.createdAtMs, NodeId(i)) < (c.1, c.0) { candidate = (NodeId(i), n.createdAtMs) }
            } else {
                candidate = (NodeId(i), n.createdAtMs)
            }
        }
        guard let id = candidate?.0 else { return false }
        return detachAndDrop(id)
    }

    private mutating func pruneOldestOnCurrentChain() -> Bool {
        let root = rootNode
        if root == current { return false }
        var child = current
        while let p = parentOf(child) {
            if p == root { break }
            child = p
        }
        if child == current { return false }
        if (slot(root)?.children.count ?? 0) != 1 { return false }
        nodes[Int(root)] = nil
        if var n = nodes[Int(child)] {
            n.parent = nil
            if let tx = n.transaction {
                n.transaction = nil
                retainedTransactions -= 1
                retainedEdits -= tx.edits.count
            }
            nodes[Int(child)] = n
        }
        return true
    }

    private mutating func detachAndDrop(_ id: NodeId) -> Bool {
        guard let parent = parentOf(id) else { return false }
        if var p = nodes[Int(parent)] {
            p.children.removeAll { $0 == id }
            if p.preferredChild == id { p.preferredChild = p.children.last }
            nodes[Int(parent)] = p
        }
        if let node = nodes[Int(id)] {
            nodes[Int(id)] = nil
            if let tx = node.transaction {
                retainedTransactions -= 1
                retainedEdits -= tx.edits.count
            }
        }
        return true
    }
}
