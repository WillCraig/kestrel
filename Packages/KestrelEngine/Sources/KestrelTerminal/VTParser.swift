// Ported from the vte 0.15 parser state machine (MIT/Apache-2.0) that
// `core/crates/terminal/src/vt.rs` drives. Streamed bytes may split anywhere,
// including mid-escape-sequence and mid-UTF-8 scalar.

internal struct VTParams {
    static let maxParams = 32
    var subparams: [UInt8] = Array(repeating: 0, count: VTParams.maxParams)
    var values: [UInt16] = Array(repeating: 0, count: VTParams.maxParams)
    var currentSubparams: UInt8 = 0
    var len: Int = 0

    var isFull: Bool {
        len == VTParams.maxParams
    }

    mutating func clear() {
        currentSubparams = 0
        len = 0
    }

    mutating func push(_ item: UInt16) {
        let base = len - Int(currentSubparams)
        subparams[base] = currentSubparams + 1
        values[len] = item
        currentSubparams = 0
        len += 1
    }

    mutating func extend(_ item: UInt16) {
        let base = len - Int(currentSubparams)
        subparams[base] = currentSubparams + 1
        values[len] = item
        currentSubparams += 1
        len += 1
    }

    func slices() -> [[UInt16]] {
        var out: [[UInt16]] = []
        var index = 0
        while index < len {
            let count = Int(subparams[index])
            if count == 0 { break }
            let end = min(index + count, len)
            out.append(Array(values[index..<end]))
            index += count
        }
        return out
    }
}

internal struct VTParser {
    private enum State {
        case ground
        case escape
        case escapeIntermediate
        case csiEntry
        case csiParam
        case csiIntermediate
        case csiIgnore
        case dcsEntry
        case dcsParam
        case dcsIntermediate
        case dcsPassthrough
        case dcsIgnore
        case oscString
        case sosPmApcString
    }

    private var state: State = .ground
    private var intermediates: [UInt8] = [0, 0]
    private var intermediateIdx: Int = 0
    private var params = VTParams()
    private var param: UInt16 = 0
    private var ignoring = false
    private var partialUTF8: [UInt8] = [0, 0, 0, 0]
    private var partialUTF8Len: Int = 0

    mutating func advance(grid: inout Grid, bytes: [UInt8]) {
        var i = 0
        if partialUTF8Len != 0 {
            i += advancePartialUTF8(&grid, bytes: bytes)
        }
        while i < bytes.count {
            switch state {
            case .ground:
                i = advanceGround(&grid, bytes: bytes, from: i)
            default:
                changeState(&grid, byte: bytes[i])
                i += 1
            }
        }
    }

    private mutating func changeState(_ grid: inout Grid, byte: UInt8) {
        switch state {
        case .csiEntry:
            advanceCsiEntry(&grid, byte: byte)
        case .csiIgnore:
            advanceCsiIgnore(&grid, byte: byte)
        case .csiIntermediate:
            advanceCsiIntermediate(&grid, byte: byte)
        case .csiParam:
            advanceCsiParam(&grid, byte: byte)
        case .dcsEntry:
            advanceDcsEntry(&grid, byte: byte)
        case .dcsIgnore:
            anywhere(&grid, byte: byte)
        case .dcsIntermediate:
            advanceDcsIntermediate(&grid, byte: byte)
        case .dcsParam:
            advanceDcsParam(&grid, byte: byte)
        case .dcsPassthrough:
            advanceDcsPassthrough(&grid, byte: byte)
        case .escape:
            advanceEsc(&grid, byte: byte)
        case .escapeIntermediate:
            advanceEscIntermediate(&grid, byte: byte)
        case .oscString:
            advanceOscString(&grid, byte: byte)
        case .sosPmApcString:
            anywhere(&grid, byte: byte)
        case .ground:
            break
        }
    }

    // MARK: - Ground / UTF-8

    private mutating func advanceGround(_ grid: inout Grid, bytes: [UInt8], from start: Int) -> Int {
        var idx = start
        let end = bytes.count
        while idx < end {
            let byte = bytes[idx]
            if byte == 0x1B {
                state = .escape
                resetParams()
                return idx + 1
            }
            if byte < 0x80 {
                if byte <= 0x1F {
                    grid.executeVt(byte)
                } else if let scalar = Unicode.Scalar(UInt32(byte)) {
                    grid.printChar(scalar)
                }
                idx += 1
                continue
            }
            switch decodeUTF8(bytes, at: idx, end: end) {
            case .scalar(let scalar, let length):
                if scalar.value >= 0x80 && scalar.value <= 0x9F {
                    grid.executeVt(UInt8(scalar.value))
                } else {
                    grid.printChar(scalar)
                }
                idx += length
            case .invalid(let length):
                if length == 1 && byte <= 0x9F {
                    grid.executeVt(byte)
                } else {
                    grid.printChar("\u{FFFD}")
                }
                idx += length
            case .incomplete:
                let remaining = end - idx
                partialUTF8Len = remaining
                if remaining > 0 {
                    for k in 0..<remaining {
                        partialUTF8[k] = bytes[idx + k]
                    }
                }
                return end
            }
        }
        return end
    }

    private mutating func advancePartialUTF8(_ grid: inout Grid, bytes: [UInt8]) -> Int {
        let oldBytes = partialUTF8Len
        let toCopy = min(bytes.count, partialUTF8.count - oldBytes)
        if toCopy > 0 {
            for k in 0..<toCopy {
                partialUTF8[oldBytes + k] = bytes[k]
            }
        }
        partialUTF8Len = oldBytes + toCopy
        let combined = Array(partialUTF8[0..<partialUTF8Len])
        switch decodeUTF8(combined, at: 0, end: combined.count) {
        case .scalar(let scalar, let length):
            grid.printChar(scalar)
            partialUTF8Len = 0
            return length - oldBytes
        case .invalid(let invalidLength):
            grid.printChar("\u{FFFD}")
            partialUTF8Len = 0
            return max(0, invalidLength - oldBytes)
        case .incomplete:
            return toCopy
        }
    }

    // MARK: - CSI / DCS entry states

    private mutating func advanceCsiEntry(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x1F:
            grid.executeVt(byte)
        case 0x20...0x2F:
            actionCollect(byte)
            state = .csiIntermediate
        case 0x30...0x39:
            actionParamNext(byte)
            state = .csiParam
        case 0x3A:
            actionSubparam()
            state = .csiParam
        case 0x3B:
            actionParam()
            state = .csiParam
        case 0x3C...0x3F:
            actionCollect(byte)
            state = .csiParam
        case 0x40...0x7E:
            actionCsiDispatch(&grid, byte: byte)
        default:
            anywhere(&grid, byte: byte)
        }
    }

    private mutating func advanceCsiIgnore(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x1F:
            grid.executeVt(byte)
        case 0x20...0x3F:
            break
        case 0x40...0x7E:
            state = .ground
        case 0x7F:
            break
        default:
            anywhere(&grid, byte: byte)
        }
    }

    private mutating func advanceCsiIntermediate(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x1F:
            grid.executeVt(byte)
        case 0x20...0x2F:
            actionCollect(byte)
        case 0x30...0x3F:
            state = .csiIgnore
        case 0x40...0x7E:
            actionCsiDispatch(&grid, byte: byte)
        default:
            anywhere(&grid, byte: byte)
        }
    }

    private mutating func advanceCsiParam(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x1F:
            grid.executeVt(byte)
        case 0x20...0x2F:
            actionCollect(byte)
            state = .csiIntermediate
        case 0x30...0x39:
            actionParamNext(byte)
        case 0x3A:
            actionSubparam()
        case 0x3B:
            actionParam()
        case 0x3C...0x3F:
            state = .csiIgnore
        case 0x40...0x7E:
            actionCsiDispatch(&grid, byte: byte)
        case 0x7F:
            break
        default:
            anywhere(&grid, byte: byte)
        }
    }

    private mutating func advanceDcsEntry(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x1F:
            break
        case 0x20...0x2F:
            actionCollect(byte)
            state = .dcsIntermediate
        case 0x30...0x39:
            actionParamNext(byte)
            state = .dcsParam
        case 0x3A:
            actionSubparam()
            state = .dcsParam
        case 0x3B:
            actionParam()
            state = .dcsParam
        case 0x3C...0x3F:
            actionCollect(byte)
            state = .dcsParam
        case 0x40...0x7E:
            actionHook(&grid, byte: byte)
        case 0x7F:
            break
        default:
            anywhere(&grid, byte: byte)
        }
    }

    private mutating func advanceDcsIntermediate(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x1F:
            break
        case 0x20...0x2F:
            actionCollect(byte)
        case 0x30...0x3F:
            state = .dcsIgnore
        case 0x40...0x7E:
            actionHook(&grid, byte: byte)
        case 0x7F:
            break
        default:
            anywhere(&grid, byte: byte)
        }
    }

    private mutating func advanceDcsParam(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x1F:
            break
        case 0x20...0x2F:
            actionCollect(byte)
            state = .dcsIntermediate
        case 0x30...0x39:
            actionParamNext(byte)
        case 0x3A:
            actionSubparam()
        case 0x3B:
            actionParam()
        case 0x3C...0x3F:
            state = .dcsIgnore
        case 0x40...0x7E:
            actionHook(&grid, byte: byte)
        case 0x7F:
            break
        default:
            anywhere(&grid, byte: byte)
        }
    }

    private mutating func advanceDcsPassthrough(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x7E:
            break
        case 0x18, 0x1A:
            grid.executeVt(byte)
            state = .ground
        case 0x1B:
            resetParams()
            state = .escape
        case 0x7F:
            break
        case 0x9C:
            state = .ground
        default:
            break
        }
    }

    // MARK: - ESC / OSC / anywhere

    private mutating func advanceEsc(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x1F:
            grid.executeVt(byte)
        case 0x20...0x2F:
            actionCollect(byte)
            state = .escapeIntermediate
        case 0x30...0x4F:
            escDispatch(&grid, byte: byte)
        case 0x50:
            resetParams()
            state = .dcsEntry
        case 0x51...0x57:
            escDispatch(&grid, byte: byte)
        case 0x58:
            state = .sosPmApcString
        case 0x59...0x5A:
            escDispatch(&grid, byte: byte)
        case 0x5B:
            resetParams()
            state = .csiEntry
        case 0x5C:
            escDispatch(&grid, byte: byte)
        case 0x5D:
            state = .oscString
        case 0x5E...0x5F:
            state = .sosPmApcString
        case 0x60...0x7E:
            escDispatch(&grid, byte: byte)
        case 0x18, 0x1A:
            grid.executeVt(byte)
            state = .ground
        case 0x1B:
            break
        default:
            break
        }
    }

    private mutating func advanceEscIntermediate(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x17, 0x19, 0x1C...0x1F:
            grid.executeVt(byte)
        case 0x20...0x2F:
            actionCollect(byte)
        case 0x30...0x7E:
            escDispatch(&grid, byte: byte)
        case 0x7F:
            break
        default:
            anywhere(&grid, byte: byte)
        }
    }

    private mutating func advanceOscString(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x00...0x06, 0x08...0x17, 0x19, 0x1C...0x1F:
            break
        case 0x07:
            state = .ground
        case 0x18, 0x1A:
            grid.executeVt(byte)
            state = .ground
        case 0x1B:
            resetParams()
            state = .escape
        default:
            break
        }
    }

    private mutating func anywhere(_ grid: inout Grid, byte: UInt8) {
        switch byte {
        case 0x18, 0x1A:
            grid.executeVt(byte)
            state = .ground
        case 0x1B:
            resetParams()
            state = .escape
        default:
            break
        }
    }

    // MARK: - Actions

    private mutating func actionCsiDispatch(_ grid: inout Grid, byte: UInt8) {
        if params.isFull {
            ignoring = true
        } else {
            params.push(param)
        }
        let slices = params.slices()
        let intermediateSlice = Array(intermediates[0..<intermediateIdx])
        grid.csiDispatch(
            params: slices,
            intermediates: intermediateSlice,
            ignore: ignoring,
            action: byte
        )
        state = .ground
    }

    private mutating func actionHook(_ grid: inout Grid, byte: UInt8) {
        if params.isFull {
            ignoring = true
        } else {
            params.push(param)
        }
        // DCS payloads are consumed via passthrough and ignored.
        state = .dcsPassthrough
    }

    private mutating func actionCollect(_ byte: UInt8) {
        if intermediateIdx == intermediates.count {
            ignoring = true
        } else {
            intermediates[intermediateIdx] = byte
            intermediateIdx += 1
        }
    }

    private mutating func actionSubparam() {
        if params.isFull {
            ignoring = true
        } else {
            params.extend(param)
            param = 0
        }
    }

    private mutating func actionParam() {
        if params.isFull {
            ignoring = true
        } else {
            params.push(param)
            param = 0
        }
    }

    private mutating func actionParamNext(_ byte: UInt8) {
        if params.isFull {
            ignoring = true
        } else {
            let (multiplied, overflow1) = param.multipliedReportingOverflow(by: 10)
            if overflow1 {
                param = UInt16.max
            } else {
                let (added, overflow2) = multiplied.addingReportingOverflow(UInt16(byte - 0x30))
                param = overflow2 ? UInt16.max : added
            }
        }
    }

    private mutating func resetParams() {
        intermediateIdx = 0
        ignoring = false
        param = 0
        params.clear()
    }

    private mutating func escDispatch(_ grid: inout Grid, byte: UInt8) {
        let intermediateSlice = Array(intermediates[0..<intermediateIdx])
        grid.escDispatch(
            intermediates: intermediateSlice,
            ignore: ignoring,
            byte: byte
        )
        state = .ground
    }
}
