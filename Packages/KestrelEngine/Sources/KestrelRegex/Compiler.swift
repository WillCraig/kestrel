// Bytecode compiler: AST -> Thompson NFA instructions for the PikeVM.

enum Inst: Sendable {
    case char(Unicode.Scalar, caseInsensitive: Bool)
    case any(dotAll: Bool)
    case charClass(CharClass)
    case split(Int, Int)
    case jmp(Int)
    case save(Int)
    case assert(AnchorKind, multiLine: Bool)
    case match
}

struct CompiledProgram: Sendable {
    let insts: [Inst]
    let captureCount: Int
}

struct BytecodeCompiler {
    private var insts: [Inst] = []
    private let captureCount: Int
    private let maxProgramSize = 250_000

    init(captureCount: Int) {
        self.captureCount = captureCount
    }

    mutating func compile(_ ast: Expr) throws -> CompiledProgram {
        _ = try emit(.save(0))
        try compileExpr(ast)
        _ = try emit(.save(1))
        _ = try emit(.match)
        return CompiledProgram(insts: insts, captureCount: captureCount)
    }

    @discardableResult
    private mutating func emit(_ instruction: Inst) throws -> Int {
        guard insts.count < maxProgramSize else {
            throw RegexError.invalidPattern("compiled pattern exceeds size limit")
        }
        insts.append(instruction)
        return insts.count - 1
    }

    private mutating func patch(_ index: Int, _ instruction: Inst) {
        insts[index] = instruction
    }

    private mutating func compileExpr(_ expr: Expr) throws {
        switch expr {
        case .empty:
            break
        case .literal(let scalar, let caseInsensitive):
            _ = try emit(.char(scalar, caseInsensitive: caseInsensitive))
        case .any(let dotMatchesNewline):
            _ = try emit(.any(dotAll: dotMatchesNewline))
        case .charClass(let charClass):
            _ = try emit(.charClass(charClass))
        case .anchor(let kind, let multiLine):
            _ = try emit(.assert(kind, multiLine: multiLine))
        case .concat(let items):
            for item in items {
                try compileExpr(item)
            }
        case .alt(let branches):
            try compileAlternation(branches)
        case .group(let index, let inner):
            _ = try emit(.save(2 * index))
            try compileExpr(inner)
            _ = try emit(.save(2 * index + 1))
        case .repetition(let inner, let min, let max, let greedy):
            try compileRepetition(inner, min: min, max: max, greedy: greedy)
        }
    }

    private mutating func compileAlternation(_ branches: [Expr]) throws {
        guard !branches.isEmpty else { return }
        if branches.count == 1 {
            try compileExpr(branches[0])
            return
        }
        var endJumps: [Int] = []
        for (index, branch) in branches.enumerated() {
            if index < branches.count - 1 {
                let splitIndex = try emit(.split(0, 0))
                let branchStart = insts.count
                try compileExpr(branch)
                let jumpIndex = try emit(.jmp(0))
                endJumps.append(jumpIndex)
                let nextStart = insts.count
                patch(splitIndex, .split(branchStart, nextStart))
            } else {
                try compileExpr(branch)
            }
        }
        let end = insts.count
        for jumpIndex in endJumps {
            patch(jumpIndex, .jmp(end))
        }
    }

    private mutating func compileRepetition(
        _ inner: Expr,
        min: Int,
        max: Int?,
        greedy: Bool
    ) throws {
        for _ in 0..<min {
            try compileExpr(inner)
        }
        if let max {
            guard max >= min else { return }
            if max > min {
                for _ in min..<max {
                    let splitIndex = try emit(.split(0, 0))
                    let bodyStart = insts.count
                    try compileExpr(inner)
                    let after = insts.count
                    if greedy {
                        patch(splitIndex, .split(bodyStart, after))
                    } else {
                        patch(splitIndex, .split(after, bodyStart))
                    }
                }
            }
        } else {
            // Unbounded tail: zero or more copies of `inner`.
            let splitIndex = try emit(.split(0, 0))
            let bodyStart = insts.count
            try compileExpr(inner)
            _ = try emit(.jmp(splitIndex))
            let after = insts.count
            if greedy {
                patch(splitIndex, .split(bodyStart, after))
            } else {
                patch(splitIndex, .split(after, bodyStart))
            }
        }
    }
}
