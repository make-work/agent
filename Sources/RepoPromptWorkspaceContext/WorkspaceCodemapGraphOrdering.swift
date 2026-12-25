import Darwin
import Foundation

/// Equivalent to `String.utf8.lexicographicallyPrecedes`, without generic UTF-8 view iteration,
/// which dominated catalog sorting profiles.
enum WorkspaceCodemapGraphOrdering {
    /// Unsigned byte-wise lexicographic order of the UTF-8 encodings. Shorter prefixes precede.
    @inline(__always)
    static func utf8Precedes(_ lhs: String, _ rhs: String) -> Bool {
        let fastResult: Bool?? = lhs.utf8.withContiguousStorageIfAvailable { left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                bytesPrecede(UnsafeRawBufferPointer(left), UnsafeRawBufferPointer(right))
            }
        }
        if let outer = fastResult, let result = outer { return result }
        return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    @inline(__always)
    private static func bytesPrecede(_ lhs: UnsafeRawBufferPointer, _ rhs: UnsafeRawBufferPointer) -> Bool {
        let common = Swift.min(lhs.count, rhs.count)
        if common > 0, let left = lhs.baseAddress, let right = rhs.baseAddress {
            let comparison = memcmp(left, right, common)
            if comparison != 0 { return comparison < 0 }
        }
        return lhs.count < rhs.count
    }
}
