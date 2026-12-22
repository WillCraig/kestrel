// Ported from core/crates/terminal/src/vt.rs

extension Grid {
    internal mutating func executeVt(_ byte: UInt8) {
        switch byte {
        case 0x0A, 0x0B, 0x0C:
            // VT/FF act as LF. LF is CRLF while newline mode is on.
            screen[cursorRow].wrapped = false
            if newlineMode {
                cursorCol = 0
            }
            linefeed()
        case 0x0D:
            cursorCol = 0
            wrapPending = false
        case 0x09:
            wrapPending = false
            let next = (cursorCol / 8 + 1) * 8
            cursorCol = min(next, cols - 1)
        case 0x08:
            wrapPending = false
            cursorCol = max(0, cursorCol - 1)
        default:
            break
        }
    }

    internal mutating func csiDispatch(
        params slices: [[UInt16]],
        intermediates: [UInt8],
        ignore: Bool,
        action: UInt8
    ) {
        if ignore { return }
        let isPrivate = intermediates.contains(0x3F)
        let subspace = intermediates.contains(0x20)
        func param(_ index: Int, _ defaultValue: Int) -> Int {
            guard index < slices.count, let first = slices[index].first, first != 0 else {
                return defaultValue
            }
            return Int(first)
        }
        let actionChar = Character(Unicode.Scalar(action))
        switch actionChar {
        case "m" where !isPrivate:
            applySGR(slices)
        case "A":
            moveUp(param(0, 1))
        case "B", "e":
            moveDown(param(0, 1))
        case "C", "a":
            moveForward(param(0, 1))
        case "D":
            moveBack(param(0, 1))
        case "E":
            moveDown(param(0, 1))
            cursorCol = 0
        case "F":
            moveUp(param(0, 1))
            cursorCol = 0
        case "G", "`":
            cursorCol = min(max(param(0, 1) - 1, 0), cols - 1)
            wrapPending = false
        case "H", "f":
            let row = max(param(0, 1) - 1, 0)
            let col = max(param(1, 1) - 1, 0)
            setCursor(col: col, row: row)
        case "d":
            cursorRow = min(max(param(0, 1) - 1, 0), rows - 1)
            wrapPending = false
        case "J":
            eraseDisplay(slices.first?.first ?? 0)
        case "K":
            eraseLine(slices.first?.first ?? 0)
        case "X":
            eraseChars(param(0, 1))
        case "P":
            deleteChars(param(0, 1))
        case "@":
            insertChars(param(0, 1))
        case "L":
            insertLines(param(0, 1))
        case "M":
            deleteLines(param(0, 1))
        case "S":
            scrollUpRegion(param(0, 1))
        case "T":
            scrollDownRegion(param(0, 1))
        case "r":
            let top = max(param(0, 1) - 1, 0)
            let bottom: Int
            if slices.count > 1, let raw = slices[1].first {
                if raw == 0 {
                    bottom = rows - 1
                } else {
                    bottom = min(Int(raw) - 1, rows - 1)
                }
            } else {
                bottom = rows - 1
            }
            setScrollRegion(top: top, bottom: bottom)
            setCursor(col: 0, row: 0)
        case "s" where !isPrivate && !subspace:
            saveCursor()
        case "u" where !isPrivate && !subspace:
            restoreCursor()
        case "h", "l":
            let setting = actionChar == "h"
            if isPrivate {
                applyPrivateMode(slices, setting: setting)
            } else {
                applyMode(slices, setting: setting)
            }
        default:
            break
        }
    }

    internal mutating func escDispatch(
        intermediates: [UInt8],
        ignore: Bool,
        byte: UInt8
    ) {
        if ignore { return }
        let isDecaln = intermediates == [0x23] && byte == 0x38
        if !intermediates.isEmpty && !isDecaln {
            return
        }
        let ch = Character(Unicode.Scalar(byte))
        switch ch {
        case "7":
            saveCursor()
        case "8" where intermediates == [0x23]:
            let savedPen = pen
            for index in 0..<screen.count {
                for cellIndex in 0..<screen[index].cells.count {
                    screen[index].cells[cellIndex] = Cell(ch: "E", style: savedPen)
                }
                screen[index].wrapped = false
            }
        case "8":
            restoreCursor()
        case "D":
            screen[cursorRow].wrapped = false
            linefeed()
        case "E":
            screen[cursorRow].wrapped = false
            cursorCol = 0
            linefeed()
        case "M":
            reverseIndex()
        case "c":
            reset()
        default:
            break
        }
    }

    internal mutating func applyMode(_ slices: [[UInt16]], setting: Bool) {
        for slice in slices {
            let code = slice.first ?? 0
            switch code {
            case 4:
                insertMode = setting
            case 20:
                newlineMode = setting
            default:
                break
            }
        }
    }

    internal mutating func applyPrivateMode(_ slices: [[UInt16]], setting: Bool) {
        for slice in slices {
            let code = slice.first ?? 0
            switch code {
            case 7:
                autowrap = setting
                if !setting {
                    wrapPending = false
                }
            case 25:
                cursorVisible = setting
            case 47, 1047:
                if setting {
                    enterAlt(saveCursor: false)
                } else {
                    exitAlt(restoreCursor: false)
                }
            case 1048:
                if setting {
                    saveCursor()
                } else {
                    restoreCursor()
                }
            case 1049:
                if setting {
                    enterAlt(saveCursor: true)
                } else {
                    exitAlt(restoreCursor: true)
                }
            default:
                break
            }
        }
    }

    internal mutating func applySGR(_ slices: [[UInt16]]) {
        if slices.isEmpty {
            pen = Style()
            return
        }
        var current = pen
        var i = 0
        while i < slices.count {
            let slice = slices[i]
            if slice.count > 1 {
                applyColonSGR(&current, slice)
                i += 1
                continue
            }
            let code = slice.first ?? 0
            switch code {
            case 0:
                current = Style()
            case 1:
                current.bold = true
            case 2:
                current.dim = true
            case 3:
                current.italic = true
            case 4:
                current.underline = .single
            case 5, 6:
                current.blink = true
            case 7:
                current.reverse = true
            case 8:
                current.hidden = true
            case 9:
                current.strikethrough = true
            case 21:
                current.underline = .double
            case 22:
                current.bold = false
                current.dim = false
            case 23:
                current.italic = false
            case 24:
                current.underline = .none
            case 25:
                current.blink = false
            case 27:
                current.reverse = false
            case 28:
                current.hidden = false
            case 29:
                current.strikethrough = false
            case 30...37:
                current.fg = .indexed(UInt8(code - 30))
            case 38:
                if let (color, used) = parseExtendedColor(Array(slices.dropFirst(i + 1))) {
                    current.fg = color
                    i += used
                }
            case 39:
                current.fg = .default
            case 40...47:
                current.bg = .indexed(UInt8(code - 40))
            case 48:
                if let (color, used) = parseExtendedColor(Array(slices.dropFirst(i + 1))) {
                    current.bg = color
                    i += used
                }
            case 49:
                current.bg = .default
            case 58:
                if let (color, used) = parseExtendedColor(Array(slices.dropFirst(i + 1))) {
                    current.underlineColor = color
                    i += used
                }
            case 59:
                current.underlineColor = .default
            case 90...97:
                current.fg = .indexed(UInt8(code - 90 + 8))
            case 100...107:
                current.bg = .indexed(UInt8(code - 100 + 8))
            default:
                break
            }
            i += 1
        }
        pen = current
    }
}

private func singleParam(_ slices: [[UInt16]], _ idx: Int) -> UInt16? {
    guard idx < slices.count else { return nil }
    let slice = slices[idx]
    if slice.count > 1 { return nil }
    return slice.first ?? 0
}

private func parseExtendedColor(_ slices: [[UInt16]]) -> (Color, Int)? {
    guard let mode = singleParam(slices, 0) else { return nil }
    switch mode {
    case 5:
        guard let n = singleParam(slices, 1), n <= 255 else { return nil }
        return (.indexed(UInt8(n)), 2)
    case 2:
        guard let r = singleParam(slices, 1), r <= 255,
              let g = singleParam(slices, 2), g <= 255,
              let b = singleParam(slices, 3), b <= 255
        else { return nil }
        return (.rgb(UInt8(r), UInt8(g), UInt8(b)), 4)
    default:
        return nil
    }
}

private func applyColonSGR(_ pen: inout Style, _ slice: [UInt16]) {
    switch slice.first ?? 0 {
    case 4:
        let subCode = slice.count > 1 ? slice[1] : 1
        pen.underline = Underline.fromCode(subCode)
    case 38, 48, 58:
        if let color = parseColonColor(Array(slice.dropFirst())) {
            switch slice[0] {
            case 38:
                pen.fg = color
            case 48:
                pen.bg = color
            default:
                pen.underlineColor = color
            }
        }
    default:
        break
    }
}

private func parseColonColor(_ rest: [UInt16]) -> Color? {
    guard let mode = rest.first else { return nil }
    switch mode {
    case 5:
        guard rest.count > 1, rest[1] <= 255 else { return nil }
        return .indexed(UInt8(rest[1]))
    case 2:
        let values: ArraySlice<UInt16>
        if rest.count >= 5 {
            values = rest[2..<5]
        } else if rest.count >= 4 {
            values = rest[1..<4]
        } else {
            return nil
        }
        guard values[values.startIndex] <= 255,
              values[values.startIndex + 1] <= 255,
              values[values.startIndex + 2] <= 255
        else { return nil }
        return .rgb(
            UInt8(values[values.startIndex]),
            UInt8(values[values.startIndex + 1]),
            UInt8(values[values.startIndex + 2])
        )
    default:
        return nil
    }
}
