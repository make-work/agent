import Foundation

/// SQLite stops reading a write-ahead log at the first frame it cannot verify, without an error. For a
/// live database that is recovery. For a copy it would lose whatever had been committed after that
/// point, so a log must prove itself before SQLite sees it.
extension MinibrainSQLiteSnapshot {
    private static let logHeaderSize = 32
    private static let frameHeaderSize = 24

    /// Accepts a log if no commit can be hidden behind the point where SQLite stops reading. Frames that
    /// verify but have no commit after them are an unfinished transaction, which SQLite drops. SQLite also
    /// writes over old frames without clearing the rest, so behind the current ones may be left:
    /// - frames from before a restart of the log. The last may be cut, because SQLite then shortens it.
    /// - frames of transactions that were never committed. None of them marks a commit.
    static func requireWholeLog(
        at url: URL, databaseHeader: Data, path: String, _ checkCancellation: () throws -> Void
    ) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try Int(handle.seekToEnd())
        guard size > 0 else { return }
        try handle.seek(toOffset: 0)
        guard let header = try handle.read(upToCount: logHeaderSize), header.count == logHeaderSize else { throw Failure.unfinishedWrite(path) }

        let words = bigEndianWords(header)
        let storedPageSize = Int(databaseHeader[databaseHeader.startIndex + 16]) << 8 | Int(databaseHeader[databaseHeader.startIndex + 17])
        // 1 stands for 65,536, which does not fit into the field.
        let pageSize = storedPageSize == 1 ? 65536 : storedPageSize
        guard (512 ... 65536).contains(pageSize), pageSize.nonzeroBitCount == 1, words[2] == pageSize else { throw Failure.damaged(path) }
        var sum = LogChecksum(isBigEndian: words[0] & 1 == 1)
        sum.add(header.prefix(24))
        // The last bit of the magic number names the byte order of the checksums.
        guard words[0] & ~1 == 0x377F_0682, words[1] == 3_007_000, [words[6], words[7]] == sum.values else { throw Failure.damaged(path) }

        let frameSize = frameHeaderSize + pageSize
        let salts = [words[4], words[5]]
        var isLeftover = false
        for _ in stride(from: logHeaderSize, to: size, by: frameSize) {
            try checkCancellation()
            try autoreleasepool {
                guard let frame = try handle.read(upToCount: frameSize), frame.count >= frameHeaderSize else { throw Failure.unfinishedWrite(path) }
                let words = bigEndianWords(frame.prefix(frameHeaderSize))
                let isCurrent = [words[2], words[3]] == salts
                guard words[0] != 0, !isCurrent || frame.count == frameSize else { throw Failure.unfinishedWrite(path) }
                if !isLeftover, frame.count == frameSize {
                    sum.add(frame.prefix(8))
                    sum.add(frame.dropFirst(frameHeaderSize))
                    if [words[4], words[5]] == sum.values {
                        // The checksum leaves out the salts. A frame that continues it is current, whatever they say.
                        guard isCurrent else { throw Failure.unfinishedWrite(path) }
                        return
                    }
                }
                isLeftover = true
                // A restart adds one to the first salt and draws the second one anew, so a frame from
                // before it differs in both.
                let isBeforeRestart = (1 ... UInt32(Int32.max)).contains(salts[0] &- words[2]) && words[3] != salts[1]
                let marksCommit = words[1] != 0
                guard isBeforeRestart || !marksCommit else { throw Failure.unfinishedWrite(path) }
            }
        }
    }

    private static func bigEndianWords(_ data: Data) -> [UInt32] {
        data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).map { UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)) }
        }
    }

    /// The running checksum of the SQLite file format, over pairs of 32-bit words.
    private struct LogChecksum {
        let isBigEndian: Bool
        private(set) var values: [UInt32] = [0, 0]

        init(isBigEndian: Bool) {
            self.isBigEndian = isBigEndian
        }

        mutating func add(_ data: Data) {
            var (first, second) = (values[0], values[1])
            data.withUnsafeBytes { bytes in
                for offset in stride(from: 0, to: bytes.count, by: 8) {
                    let pair = bytes.loadUnaligned(fromByteOffset: offset, as: SIMD2<UInt32>.self)
                    first = first &+ (isBigEndian ? pair.x.bigEndian : pair.x.littleEndian) &+ second
                    second = second &+ (isBigEndian ? pair.y.bigEndian : pair.y.littleEndian) &+ first
                }
            }
            values = [first, second]
        }
    }
}
