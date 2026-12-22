// PikeVM — linear-time Thompson NFA simulation with leftmost-first thread
// priority and capture slots. No backtracking.

struct PikeVM {
    private struct Thread {
        let pc: Int
        let slots: [Int]
    }

    private let program: CompiledProgram
    private let scalars: [Unicode.Scalar]
    private let scalarCount: Int

    init(program: CompiledProgram, scalars: [Unicode.Scalar]) {
        self.program = program
        self.scalars = scalars
        self.scalarCount = scalars.count
    }

    func search(from rawFrom: Int) -> [Int]? {
        let n = scalarCount
        let insts = program.insts
        guard !insts.isEmpty else { return nil }
        let slotCount = 2 * (program.captureCount + 1)
        let initialSlots = [Int](repeating: -1, count: slotCount)

        var clist: [Thread] = []
        var nlist: [Thread] = []
        clist.reserveCapacity(insts.count)
        nlist.reserveCapacity(insts.count)
        var stamps = [Int](repeating: 0, count: insts.count)
        var currentGen = 1
        var nextGen = 2
        var best: [Int]? = nil
        var pos = min(max(rawFrom, 0), n)

        while pos <= n {
            if best == nil {
                addThread(
                    &clist,
                    stamps: &stamps,
                    gen: currentGen,
                    pc: 0,
                    slots: initialSlots,
                    at: pos
                )
            }
            nlist.removeAll(keepingCapacity: true)

            var index = 0
            while index < clist.count {
                let thread = clist[index]
                let inst = insts[thread.pc]
                if case .match = inst {
                    // First Match in priority order wins; lower-priority
                    // threads at this position are discarded. Higher-priority
                    // threads already moved into nlist may still find a
                    // longer/better match at later positions (greedy).
                    best = thread.slots
                    break
                }
                if pos < n {
                    let scalar = scalars[pos]
                    if accepts(inst, scalar) {
                        addThread(
                            &nlist,
                            stamps: &stamps,
                            gen: nextGen,
                            pc: thread.pc + 1,
                            slots: thread.slots,
                            at: pos + 1
                        )
                    }
                }
                index += 1
            }

            if pos == n { break }
            if best != nil && nlist.isEmpty { break }
            swap(&clist, &nlist)
            currentGen = nextGen
            nextGen += 1
            pos += 1
        }
        return best
    }

    private func accepts(_ inst: Inst, _ scalar: Unicode.Scalar) -> Bool {
        switch inst {
        case .char(let target, let caseInsensitive):
            return literalMatches(scalar, target: target, caseInsensitive: caseInsensitive)
        case .any(let dotAll):
            return dotAll || scalar.value != 0x0A
        case .charClass(let charClass):
            return charClass.matches(scalar)
        default:
            return false
        }
    }

    private func addThread(
        _ list: inout [Thread],
        stamps: inout [Int],
        gen: Int,
        pc: Int,
        slots: [Int],
        at pos: Int
    ) {
        let insts = program.insts
        var stack: [(Int, [Int])] = [(pc, slots)]
        while let entry = stack.popLast() {
            let currentPC = entry.0
            if stamps[currentPC] == gen { continue }
            stamps[currentPC] = gen
            switch insts[currentPC] {
            case .jmp(let target):
                stack.append((target, entry.1))
            case .split(let first, let second):
                // LIFO stack: push second so first is explored first.
                stack.append((second, entry.1))
                stack.append((first, entry.1))
            case .save(let slot):
                var updated = entry.1
                updated[slot] = pos
                stack.append((currentPC + 1, updated))
            case .assert(let kind, let multiLine):
                if assertionHolds(kind, multiLine: multiLine, at: pos) {
                    stack.append((currentPC + 1, entry.1))
                }
            case .char, .any, .charClass, .match:
                list.append(Thread(pc: currentPC, slots: entry.1))
            }
        }
    }

    private func assertionHolds(_ kind: AnchorKind, multiLine: Bool, at pos: Int) -> Bool {
        let n = scalarCount
        let prevWord = pos > 0 ? isWordScalar(scalars[pos - 1]) : false
        let nextWord = pos < n ? isWordScalar(scalars[pos]) : false
        switch kind {
        case .startLine:
            if pos == 0 { return true }
            return multiLine && scalars[pos - 1].value == 0x0A
        case .endLine:
            if pos == n { return true }
            return multiLine && scalars[pos].value == 0x0A
        case .startText:
            return pos == 0
        case .endText:
            return pos == n
        case .wordBoundary:
            return prevWord != nextWord
        case .nonWordBoundary:
            return prevWord == nextWord
        case .wordStart:
            return !prevWord && nextWord
        case .wordEnd:
            return prevWord && !nextWord
        case .wordStartHalf:
            return !prevWord
        case .wordEndHalf:
            return !nextWord
        }
    }
}
