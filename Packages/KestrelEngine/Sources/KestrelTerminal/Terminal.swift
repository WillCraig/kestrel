// Ported from core/crates/terminal/src/vt.rs and lib.rs

/// A streaming terminal: a VT parser feeding a styled `Grid`.
public struct Terminal {
    /// The styled grid (viewport + scrollback). Shells may resize it, change
    /// the pen, or place the cursor directly.
    public var grid: Grid
    internal var parser: VTParser

    /// Creates a terminal with the default scrollback cap.
    public init() {
        self.grid = Grid.withDefaults(cols: 80, rows: 24)
        self.parser = VTParser()
    }

    /// Creates a terminal with the default scrollback cap.
    public init(cols: Int, rows: Int) {
        self.grid = Grid.withDefaults(cols: cols, rows: rows)
        self.parser = VTParser()
    }

    /// Creates a terminal retaining at most `scrollbackLimit` rows (0 retains none).
    public init(cols: Int, rows: Int, scrollbackLimit: Int) {
        self.grid = Grid(cols: cols, rows: rows, scrollbackLimit: scrollbackLimit)
        self.parser = VTParser()
    }

    /// Creates a terminal retaining at most `scrollbackLimit` rows.
    public static func withScrollback(cols: Int, rows: Int, scrollbackLimit: Int) -> Terminal {
        Terminal(cols: cols, rows: rows, scrollbackLimit: scrollbackLimit)
    }

    /// Feeds a chunk of streamed output. Split points are unrestricted.
    public mutating func feed(_ bytes: [UInt8]) {
        parser.advance(grid: &grid, bytes: bytes)
    }

    /// Feeds a slice of streamed output.
    public mutating func feed(_ bytes: ArraySlice<UInt8>) {
        parser.advance(grid: &grid, bytes: Array(bytes))
    }

    /// Feeds output already decoded as UTF-8 text.
    public mutating func feedStr(_ text: String) {
        parser.advance(grid: &grid, bytes: Array(text.utf8))
    }

    /// Resizes with reflow; see `Grid.resize`.
    public mutating func resize(cols: Int, rows: Int) {
        grid.resize(cols: cols, rows: rows)
    }

    /// Full reset (RIS): clears grid and parser state, restores defaults.
    public mutating func reset() {
        grid.reset()
        parser = VTParser()
    }
}

/// Line-oriented scrollback with a fixed cap.
public struct OutputBuffer {
    private var lineStorage: [String] = []
    public private(set) var partial: String = ""
    public let maxLines: Int

    public init(maxLines: Int) {
        self.maxLines = max(maxLines, 1)
    }

    /// Appends a chunk of streamed output, splitting on newlines. A single
    /// `\r` immediately before the `\n` is stripped from the completed line,
    /// including across a chunk boundary.
    public mutating func push(_ chunk: String) {
        var piece = String()
        for scalar in chunk.unicodeScalars {
            if scalar == "\n" {
                var line = partial
                line += piece
                partial = ""
                if line.hasSuffix("\r") {
                    line.removeLast()
                }
                lineStorage.append(line)
                if lineStorage.count > maxLines {
                    lineStorage.removeFirst()
                }
                piece = ""
            } else {
                piece.unicodeScalars.append(scalar)
            }
        }
        partial += piece
    }

    public var lines: [String] {
        lineStorage
    }
}

/// Incremental UTF-8 decoder for streamed output, which may contain arbitrary
/// bytes and may split a multi-byte character across reads.
public struct LossyUtf8Decoder {
    private var pending: [UInt8] = []

    public init() {}

    /// Decodes the next chunk of bytes. Returns an empty string when the chunk
    /// only extends the pending incomplete sequence.
    public mutating func push(_ chunk: [UInt8]) -> String {
        var input: [UInt8]
        if pending.isEmpty {
            input = chunk
        } else {
            pending.append(contentsOf: chunk)
            input = pending
            pending.removeAll(keepingCapacity: true)
        }
        var out = String()
        out.reserveCapacity(input.count)
        var i = 0
        while i < input.count {
            switch decodeUTF8(input, at: i, end: input.count) {
            case .scalar(let scalar, let length):
                out.unicodeScalars.append(scalar)
                i += length
            case .invalid(let length):
                out.unicodeScalars.append("\u{FFFD}")
                i += length
            case .incomplete:
                pending = Array(input[i...])
                i = input.count
            }
        }
        return out
    }

    /// Decodes a slice chunk of bytes.
    public mutating func push(_ chunk: ArraySlice<UInt8>) -> String {
        push(Array(chunk))
    }

    /// Flushes any pending incomplete sequence at end of input.
    public mutating func finish() -> String {
        if pending.isEmpty { return "" }
        let input = pending
        pending.removeAll(keepingCapacity: true)
        var out = String()
        var i = 0
        while i < input.count {
            switch decodeUTF8(input, at: i, end: input.count) {
            case .scalar(let scalar, let length):
                out.unicodeScalars.append(scalar)
                i += length
            case .invalid(let length):
                out.unicodeScalars.append("\u{FFFD}")
                i += length
            case .incomplete:
                out.unicodeScalars.append("\u{FFFD}")
                i = input.count
            }
        }
        return out
    }
}

/// Coalesces raw output bytes into frame texts of at most roughly `maxBytes`
/// bytes, decoding UTF-8 with a `LossyUtf8Decoder` so characters split across
/// a batch boundary are held for the next batch instead of being mangled.
public struct OutputBatcher {
    private var decoder = LossyUtf8Decoder()
    private var buffer: [UInt8] = []
    public let maxBytes: Int

    /// Creates a batcher flushing at `maxBytes` raw bytes (clamped to at least 1).
    public init(maxBytes: Int) {
        self.maxBytes = max(maxBytes, 1)
    }

    /// Raw bytes buffered but not yet decoded into a frame.
    public var pendingBytes: Int {
        buffer.count
    }

    /// Appends `chunk`, returning a frame's text when the batch reaches
    /// `maxBytes`. Returns `nil` while still filling, or when the flushed bytes
    /// so far decode to nothing (a split character held by the decoder).
    public mutating func push(_ chunk: [UInt8]) -> String? {
        buffer.append(contentsOf: chunk)
        if buffer.count >= maxBytes {
            return flush()
        }
        return nil
    }

    /// Appends a slice chunk of bytes.
    public mutating func push(_ chunk: ArraySlice<UInt8>) -> String? {
        push(Array(chunk))
    }

    /// Decodes and returns whatever is buffered now (`nil` when empty or when
    /// the bytes form only a split character so far).
    public mutating func flush() -> String? {
        if buffer.isEmpty { return nil }
        let bytes = buffer
        buffer.removeAll(keepingCapacity: true)
        let text = decoder.push(bytes)
        return text.isEmpty ? nil : text
    }

    /// Flushes the last partial batch and the decoder's held bytes.
    public mutating func finish() -> String? {
        var out = flush() ?? ""
        out += decoder.finish()
        return out.isEmpty ? nil : out
    }
}
