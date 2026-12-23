import Darwin
import Foundation
@testable import RepoPromptPersistence
import XCTest

/// What survives when a database is copied out of another product's files, and what stops the copy.
final class MinibrainSQLiteSnapshotTests: XCTestCase {
    private var sandbox = URL(fileURLWithPath: "/")
    private var state: URL {
        sandbox.appendingPathComponent("state", isDirectory: true)
    }

    private var database: URL {
        state.appendingPathComponent("db.sqlite")
    }

    private var output: URL {
        sandbox.appendingPathComponent("output.sqlite")
    }

    private let format = MinibrainSQLiteSnapshot.Format(userVersion: 1, applicationID: 0)

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("mba-sqlite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: sandbox)
    }

    // MARK: - Fixtures

    private func makeDatabase(_ url: URL, journal: String, rows: [String]) throws -> SessionCatalogDatabase {
        let db = try SessionCatalogDatabase(url: url)
        try db.execute("PRAGMA journal_mode = \(journal)")
        try db.execute("PRAGMA wal_autocheckpoint = 0")
        try db.execute("CREATE TABLE notes (text TEXT NOT NULL)")
        try db.execute("PRAGMA user_version = 1")
        for row in rows {
            try insert(row, into: db)
        }
        return db
    }

    private func insert(_ text: String, into db: SessionCatalogDatabase) throws {
        try db.execute("INSERT INTO notes VALUES (?)", [.text(text)])
    }

    /// Takes the files as a process that died would leave them, then discards the live originals.
    private func abandon(_ live: URL, suffixes: [String]) throws {
        for suffix in suffixes {
            try FileManager.default.copyItem(atPath: live.path + suffix, toPath: database.path + suffix)
        }
    }

    private func capture(
        source: MinibrainSourceTree? = nil,
        checkCancellation: @escaping () throws -> Void = {},
        didStep: () throws -> Void = {}
    ) throws -> [String] {
        let scratch = sandbox.appendingPathComponent("scratch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        let before = try fingerprint()
        defer { XCTAssertEqual(try? fingerprint(), before, "The source changed") }
        try MinibrainSQLiteSnapshot.capture(
            source ?? MinibrainSourceTree(root: state), database: "db.sqlite", format: format,
            scratch: scratch, output: output, checkCancellation: checkCancellation, didStep: didStep
        )
        let copy = try SessionCatalogDatabase(url: output, readOnly: true)
        return try copy.rows("SELECT text FROM notes ORDER BY rowid") { try SessionCatalogDatabase.string($0) }
    }

    /// Everything about the source except when it was last read.
    private func fingerprint() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: state.path).sorted().map { name in
            var status = stat()
            let path = state.appendingPathComponent(name).path
            XCTAssertEqual(lstat(path, &status), 0)
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            return "\(name) \(status.st_ino) \(status.st_mode) \(status.st_size) \(status.st_mtimespec) \(status.st_ctimespec) \(bytes.hashValue)"
        }
    }

    // MARK: - What survives

    func testRollbackDatabaseIsCopiedWhole() throws {
        _ = try makeDatabase(database, journal: "DELETE", rows: ["one", "two"])
        XCTAssertEqual(try capture(), ["one", "two"])
        for suffix in ["-wal", "-shm", "-journal"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path + suffix))
        }
    }

    func testRowsCommittedOnlyToTheLogSurviveAndUncommittedOnesDoNot() throws {
        for keepsSharedMemory in [true, false] {
            let live = sandbox.appendingPathComponent("live-\(keepsSharedMemory).sqlite")
            let db = try makeDatabase(live, journal: "WAL", rows: ["checkpointed"])
            try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            try insert("only in the log", into: db)
            let committed = try Data(contentsOf: URL(fileURLWithPath: live.path + "-wal"))
            // Spill an open transaction into the log so that uncommitted frames really are there.
            try db.execute("PRAGMA cache_size = 1")
            try db.execute("PRAGMA cache_spill = 1")
            try db.execute("BEGIN")
            for _ in 0 ..< 200 {
                try insert(String(repeating: "uncommitted", count: 200), into: db)
            }
            try abandon(live, suffixes: keepsSharedMemory ? ["", "-wal", "-shm"] : ["", "-wal"])
            XCTAssertGreaterThan(try Data(contentsOf: URL(fileURLWithPath: database.path + "-wal")).count, committed.count)
            XCTAssertFalse(try Data(contentsOf: database).contains(Data("only in the log".utf8)))

            XCTAssertEqual(try capture(), ["checkpointed", "only in the log"])
            try db.execute("ROLLBACK")
            try FileManager.default.removeItem(at: output)
            try FileManager.default.removeItem(at: state)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        }
    }

    func testCleanlyClosedLogDatabaseNeedsNoSidecars() throws {
        let live = sandbox.appendingPathComponent("live.sqlite")
        try makeDatabase(live, journal: "WAL", rows: ["kept"]).execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try abandon(live, suffixes: [""])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), ["db.sqlite"])
        XCTAssertEqual(try Data(contentsOf: database)[18], 2)
        XCTAssertEqual(try capture(), ["kept"])
        XCTAssertEqual(try Data(contentsOf: output)[18], 1)
    }

    // MARK: - What stops the copy

    func testUnfinishedRollbackWriteIsRefused() throws {
        let live = sandbox.appendingPathComponent("live.sqlite")
        let db = try makeDatabase(live, journal: "DELETE", rows: ["one"])
        try db.execute("PRAGMA cache_size = 1")
        try db.execute("BEGIN")
        for _ in 0 ..< 200 {
            try insert(String(repeating: "x", count: 2000), into: db)
        }
        try abandon(live, suffixes: ["", "-journal"])
        try db.execute("ROLLBACK")
        XCTAssertThrowsError(try capture()) {
            XCTAssertEqual($0 as? MinibrainSQLiteSnapshot.Failure, .unfinishedWrite(database.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testDamagedTruncatedAndUnsupportedDatabasesAreRefused() throws {
        _ = try makeDatabase(database, journal: "DELETE", rows: (0 ..< 400).map { "row \($0) " + String(repeating: "x", count: 100) })
        let intact = try Data(contentsOf: database)
        for damaged in [Data("not a database".utf8), intact.prefix(intact.count / 2), intact.prefix(4096) + Data(count: intact.count - 4096)] {
            try damaged.write(to: database)
            XCTAssertThrowsError(try capture()) {
                XCTAssertEqual($0 as? MinibrainSQLiteSnapshot.Failure, .damaged(database.path))
            }
            try? FileManager.default.removeItem(at: output)
        }
        try intact.write(to: database)
        try SessionCatalogDatabase(url: database).execute("PRAGMA user_version = 2")
        XCTAssertThrowsError(try capture()) {
            XCTAssertEqual($0 as? MinibrainSQLiteSnapshot.Failure, .unsupported(database.path, version: 2))
        }
    }

    /// SQLite would drop such a log's commits without an error, and the older main file alone is valid.
    func testLogThatCannotProveItsCommitsIsRefused() throws {
        let live = sandbox.appendingPathComponent("live.sqlite")
        let db = try makeDatabase(live, journal: "WAL", rows: ["checkpointed"])
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        for row in ["first", "second"] {
            try insert(row, into: db)
        }
        try abandon(live, suffixes: ["", "-wal"])
        let log = URL(fileURLWithPath: database.path + "-wal")
        let intact = try Data(contentsOf: log)
        let frame = 24 + 4096
        XCTAssertEqual((intact.count - 32) % frame, 0)
        XCTAssertGreaterThanOrEqual((intact.count - 32) / frame, 2)
        func flipped(_ offset: Int) -> Data {
            var bytes = intact
            bytes[offset] ^= 0xFF
            return bytes
        }
        func salted(first: Int, second: Int = 0, damagesPage: Bool = false) -> Data {
            var bytes = intact
            for (offset, change) in [(8, first), (12, second)] {
                let range = (intact.count - frame + offset) ..< (intact.count - frame + offset + 4)
                let salt = bytes[range].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } &+ UInt32(truncatingIfNeeded: change)
                bytes.replaceSubrange(range, with: withUnsafeBytes(of: salt.bigEndian) { Data($0) })
            }
            if damagesPage { bytes[intact.count - 1] ^= 0xFF }
            return bytes
        }
        let cases: [(String, Data, MinibrainSQLiteSnapshot.Failure)] = [
            ("cut within the last frame", intact.dropLast(100), .unfinishedWrite(log.path)),
            ("cut within a frame header", intact.prefix(32 + frame + 10), .unfinishedWrite(log.path)),
            ("cut within the log header", intact.prefix(20), .unfinishedWrite(log.path)),
            ("magic number", flipped(0), .damaged(log.path)), ("version", flipped(7), .damaged(log.path)),
            ("page size", flipped(10), .damaged(log.path)), ("header checksum", flipped(24), .damaged(log.path)),
            ("page", flipped(32 + 24 + 50), .unfinishedWrite(log.path)), ("frame checksum", flipped(32 + 16), .unfinishedWrite(log.path)),
            ("frame salt", flipped(32 + 8), .unfinishedWrite(log.path)), ("second frame salt", flipped(32 + frame + 12), .unfinishedWrite(log.path)),
            ("page of the last commit", flipped(intact.count - 1), .unfinishedWrite(log.path)),
            // As a restart would leave it, except that the other salt, or the checksum, says otherwise.
            ("first salt of the last commit less one", salted(first: -1), .unfinishedWrite(log.path)),
            ("both salts of the last commit", salted(first: -1, second: 1), .unfinishedWrite(log.path)),
            ("first salt and page of the last commit", salted(first: -1, damagesPage: true), .unfinishedWrite(log.path)),
            ("blank last frame", intact.dropLast(frame) + Data(count: frame), .unfinishedWrite(log.path))
        ]
        for (name, bytes, failure) in cases {
            try Data(bytes).write(to: log)
            XCTAssertThrowsError(try capture(), name) { XCTAssertEqual($0 as? MinibrainSQLiteSnapshot.Failure, failure, name) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), name)
        }
        try intact.write(to: log)
        XCTAssertEqual(try capture(), ["checkpointed", "first", "second"])
    }

    /// The log agrees with the database and its header verifies, so only the size itself is wrong.
    func testImpossiblePageSizesAreRefused() throws {
        func words(_ values: [UInt32]) -> Data {
            values.reduce(into: Data()) { data, value in withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
        }
        func check(_ pageSize: Int) throws {
            var header = Data(count: 100)
            header[16] = UInt8(pageSize == 65536 ? 0 : pageSize >> 8)
            header[17] = UInt8(pageSize == 65536 ? 1 : pageSize & 0xFF)
            let start: [UInt32] = [0x377F_0683, 3_007_000, UInt32(pageSize), 0, 1, 2]
            var sum: (UInt32, UInt32) = (0, 0)
            for index in stride(from: 0, to: start.count, by: 2) {
                sum.0 = sum.0 &+ start[index] &+ sum.1
                sum.1 = sum.1 &+ start[index + 1] &+ sum.0
            }
            // An uncommitted frame that does not verify, which a valid log may end with.
            let log = words(start + [sum.0, sum.1]) + words([1, 0, 1, 2, 0, 0]) + Data(count: pageSize)
            let url = sandbox.appendingPathComponent("log")
            try log.write(to: url)
            try MinibrainSQLiteSnapshot.requireWholeLog(at: url, databaseHeader: header, path: "log") {}
        }
        for size in [0, 2, 256, 511, 513, 1000, 4095, 4100, 65535] {
            XCTAssertThrowsError(try check(size), "\(size)") { XCTAssertEqual($0 as? MinibrainSQLiteSnapshot.Failure, .damaged("log"), "\(size)") }
        }
        for size in [512, 4096, 65536] {
            XCTAssertNoThrow(try check(size), "\(size)")
        }
    }

    /// The system's SQLite shortens a restarted log to 32 KB, in the middle of a frame.
    func testFramesFromBeforeTheLogWasRestartedAreIgnored() throws {
        let old = (0 ..< 20).map { "old \($0)" }
        for limit in ["-1", "32768"] {
            let live = sandbox.appendingPathComponent("live\(limit).sqlite")
            let db = try makeDatabase(live, journal: "WAL", rows: old)
            try db.execute("PRAGMA journal_size_limit = \(limit)")
            let size = try Data(contentsOf: URL(fileURLWithPath: live.path + "-wal")).count
            try db.execute("PRAGMA wal_checkpoint(RESTART)")
            try insert("new", into: db)
            try abandon(live, suffixes: ["", "-wal"])
            let log = URL(fileURLWithPath: database.path + "-wal")
            let bytes = try Data(contentsOf: log)
            XCTAssertEqual(bytes.count, limit == "-1" ? size : 32768)
            XCTAssertEqual((bytes.count - 32).isMultiple(of: 24 + 4096), limit == "-1")
            XCTAssertEqual(try capture(), old + ["new"])

            // The new frame no longer verifies, so what follows it proves nothing.
            var damaged = bytes
            damaged[32 + 24 + 50] ^= 0xFF
            try damaged.write(to: log)
            try FileManager.default.removeItem(at: output)
            XCTAssertThrowsError(try capture()) { XCTAssertEqual($0 as? MinibrainSQLiteSnapshot.Failure, .unfinishedWrite(log.path)) }
            try FileManager.default.removeItem(at: state)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        }
    }

    /// After a crash SQLite continues behind the last commit and leaves the rest of the unfinished
    /// transaction where it was. If nothing had been committed yet, the log also gets unrelated salts.
    func testLeftoversOfAnUncommittedTransactionAreIgnored() throws {
        for committed in [["committed"], []] {
            let first = sandbox.appendingPathComponent("first-\(committed.count).sqlite")
            let setup = try makeDatabase(first, journal: "WAL", rows: ["checkpointed"])
            try setup.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            // Opened without a log, the database starts its first one.
            let crashed = sandbox.appendingPathComponent("crashed-\(committed.count).sqlite")
            try FileManager.default.copyItem(at: first, to: crashed)
            let db = try SessionCatalogDatabase(url: crashed)
            for row in committed {
                try insert(row, into: db)
            }
            try db.execute("PRAGMA cache_size = 1")
            try db.execute("PRAGMA cache_spill = 1")
            try db.execute("BEGIN")
            for _ in 0 ..< 200 {
                try insert(String(repeating: "uncommitted", count: 200), into: db)
            }
            let reopened = sandbox.appendingPathComponent("reopened-\(committed.count).sqlite")
            for suffix in ["", "-wal"] {
                try FileManager.default.copyItem(atPath: crashed.path + suffix, toPath: reopened.path + suffix)
            }
            try db.execute("ROLLBACK")
            let next = try SessionCatalogDatabase(url: reopened)
            try next.execute("PRAGMA wal_autocheckpoint = 0")
            try insert("next", into: next)
            try abandon(reopened, suffixes: ["", "-wal"])
            XCTAssertGreaterThan(try Data(contentsOf: URL(fileURLWithPath: database.path + "-wal")).count, 32000, "The leftovers are there")

            XCTAssertEqual(try capture(), ["checkpointed"] + committed + ["next"])
            try next.execute("PRAGMA wal_checkpoint(PASSIVE)")
            try FileManager.default.removeItem(at: output)
            try FileManager.default.removeItem(at: state)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        }
    }

    func testSidecarThatAppearsAfterInventoryIsRefused() throws {
        _ = try makeDatabase(database, journal: "DELETE", rows: ["one"])
        let source = MinibrainSourceTree(root: state)
        XCTAssertNil(try source.stamp("db.sqlite-wal"))
        try Data("late".utf8).write(to: URL(fileURLWithPath: database.path + "-wal"))
        XCTAssertThrowsError(try capture(source: source)) {
            XCTAssertEqual($0 as? MinibrainSourceTree.Failure, .changed(database.path + "-wal"))
        }
    }

    func testCancellationStopsBetweenPageBatches() throws {
        _ = try makeDatabase(database, journal: "DELETE", rows: (0 ..< 3000).map { "\($0)" + String(repeating: "x", count: 1000) })
        var steps = 0
        var cancelled = false
        XCTAssertThrowsError(try capture(
            checkCancellation: { if cancelled { throw CancellationError() } },
            didStep: { steps += 1
                cancelled = true
            }
        )) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(steps, 1)
        XCTAssertGreaterThan(try Data(contentsOf: database).count, 4096 * Int(MinibrainSQLiteSnapshot.pagesPerStep) * 2)
    }

    // MARK: - The tree the database is read from

    func testCloudPlaceholderIsRefusedWithoutReadingIt() throws {
        _ = try makeDatabase(database, journal: "DELETE", rows: ["one"])
        for placeholder in [database.path, state.path] {
            let source = MinibrainSourceTree(root: state, fileFlags: { $0.hasSuffix(placeholder) ? $1 | UInt32(SF_DATALESS) : $1 })
            XCTAssertThrowsError(try capture(source: source)) {
                guard case .notDownloaded = $0 as? MinibrainSourceTree.Failure else { return XCTFail("\($0)") }
            }
            XCTAssertEqual(source.bytesRead, 0)
        }
    }

    func testLinksSharedAndSpecialFilesAreRefused() throws {
        let outside = sandbox.appendingPathComponent("outside")
        try Data("secret".utf8).write(to: outside)
        let entry = state.appendingPathComponent("entry")
        let plants: [() throws -> Void] = [
            { try FileManager.default.createSymbolicLink(at: entry, withDestinationURL: outside) },
            { try FileManager.default.linkItem(at: outside, to: entry) },
            { XCTAssertEqual(mkfifo(entry.path, 0o600), 0) }
        ]
        for plant in plants {
            try plant()
            let source = MinibrainSourceTree(root: state)
            XCTAssertThrowsError(try source.read("entry")) {
                XCTAssertEqual($0 as? MinibrainSourceTree.Failure, .unsafe(entry.path))
            }
            XCTAssertEqual(source.bytesRead, 0)
            try FileManager.default.removeItem(at: entry)
        }
        for traversal in ["../outside", "a/../../outside", "/outside"] {
            XCTAssertThrowsError(try MinibrainSourceTree(root: state).read(traversal))
        }
        let linkedRoot = sandbox.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: state)
        XCTAssertThrowsError(try MinibrainSourceTree(root: linkedRoot).names(in: ""))
    }

    func testAnyChangeAfterInventoryIsDetected() throws {
        let file = state.appendingPathComponent("a.json")
        let changes: [() throws -> Void] = [
            { try Data("other".utf8).write(to: file) },
            { try FileManager.default.removeItem(at: file) },
            { try Data().write(to: self.state.appendingPathComponent("new.json")) },
            { try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path) }
        ]
        for change in changes {
            try? FileManager.default.removeItem(at: state.appendingPathComponent("new.json"))
            try Data("one".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let source = MinibrainSourceTree(root: state)
            XCTAssertEqual(try source.names(in: ""), ["a.json"])
            XCTAssertEqual(try source.read("a.json"), Data("one".utf8))
            XCTAssertNoThrow(try source.verify())
            try change()
            XCTAssertThrowsError(try source.verify()) {
                guard case .changed = $0 as? MinibrainSourceTree.Failure else { return XCTFail("\($0)") }
            }
        }
    }
}
