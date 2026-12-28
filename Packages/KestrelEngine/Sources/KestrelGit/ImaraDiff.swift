// imara-diff Histogram + Myers fallback + postprocess_lines now live
// in Blood (Packages/KestrelGitBlood, `kestrel_git_imara_flags`),
// ported line-for-line from the Swift implementation that mirrored
// imara-diff 0.2.0. This shim keeps the internal entry point used by
// tests: intern lines to token ids, call Blood, unpack flag bytes.
import Foundation
import CKestrelGitBlood

func imaraDiffLines(
    oldLines: [String],
    newLines: [String]
) -> (removed: [Bool], added: [Bool]) {
    let interned = internLineIDs(old: oldLines, new: newLines)
    var removedBytes = [UInt8](repeating: 0, count: oldLines.count)
    var addedBytes = [UInt8](repeating: 0, count: newLines.count)
    let status: Int32 = interned.oldIDs.withUnsafeBufferPointer { oldBuffer in
        interned.newIDs.withUnsafeBufferPointer { newBuffer in
            interned.lineBytes.withUnsafeBufferPointer { bytesBuffer in
                interned.lineOffsets.withUnsafeBufferPointer { offsetsBuffer in
                    removedBytes.withUnsafeMutableBufferPointer { removedBuffer in
                        addedBytes.withUnsafeMutableBufferPointer { addedBuffer in
                            kestrel_git_imara_flags(
                                oldBuffer.baseAddress, oldBuffer.count,
                                newBuffer.baseAddress, newBuffer.count,
                                bytesBuffer.baseAddress, bytesBuffer.count,
                                offsetsBuffer.baseAddress, offsetsBuffer.count,
                                removedBuffer.baseAddress, removedBuffer.count,
                                addedBuffer.baseAddress, addedBuffer.count)
                        }
                    }
                }
            }
        }
    }
    precondition(status == 0, "KestrelGitBlood rejected imara flags input")
    return (
        removedBytes.map { $0 != 0 },
        addedBytes.map { $0 != 0 })
}
