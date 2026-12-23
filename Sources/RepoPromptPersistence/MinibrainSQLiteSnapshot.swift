import CryptoKit
import Foundation
import RepoPromptC

/// Copies one SQLite database out of another product's files without letting SQLite near them. The
/// main file and any write-ahead log are copied as bytes into private scratch. SQLite recovers that
/// copy, and an online backup of it becomes the result.
package enum MinibrainSQLiteSnapshot {
    package enum Failure: Error, Equatable, LocalizedError {
        /// A rollback journal with content means the last writer did not finish.
        case unfinishedWrite(String)
        case damaged(String)
        case unsupported(String, version: Int64)
        case incomplete(String)
        case database(String, code: Int32)

        package var errorDescription: String? {
            switch self {
            case let .unfinishedWrite(path): "\(path) has an unfinished write. Open the app that owns it once, quit it, then retry."
            case let .damaged(path): "\(path) is damaged. Restore it from a backup, then retry."
            case let .unsupported(path, version): "\(path) uses format \(version), which this version cannot import."
            case let .incomplete(path): "The copy of \(path) did not match the original."
            case let .database(path, code): "\(path) could not be copied (SQLite error \(code))."
            }
        }
    }

    /// What the database must declare about itself.
    package struct Format {
        package let userVersion: Int64
        package let applicationID: Int64

        package static let overseerContinuity = Format(userVersion: 1, applicationID: 0)
        package static let linkActivity = Format(userVersion: 1, applicationID: 0x5250_4C41)
    }

    package struct Table: Equatable {
        package let rows: Int64
        let digest: Data
    }

    /// Small batches let a cancellation take effect between them.
    static let pagesPerStep: Int32 = 128
    private static let sidecars = ["-wal", "-shm", "-journal"]

    /// Bytes to reserve for scratch: the captured files, the backup and room for recovery to grow.
    package static func requiredScratchBytes(_ source: MinibrainSourceTree, database: String) throws -> Int64 {
        let captured = try [database, database + "-wal"].reduce(Int64(0)) { try $0 + (source.stamp($1)?.size ?? 0) }
        return captured * 3
    }

    /// Writes a verified, closed copy to `output` and returns its tables. `scratch` must be a private
    /// directory that the caller removes. `didStep` runs after each batch of pages.
    @discardableResult
    package static func capture(
        _ source: MinibrainSourceTree,
        database: String,
        format: Format,
        scratch: URL,
        output: URL,
        checkCancellation: @escaping () throws -> Void = {},
        didStep: () throws -> Void = {}
    ) throws -> [String: Table] {
        let path = source.path(database)
        let copy = scratch.appendingPathComponent((database as NSString).lastPathComponent)
        try captureFiles(source, database: database, to: copy, checkCancellation)

        do {
            let recovered = try open(copy, format: format, path: path, checkCancellation: checkCancellation)
            let expected = try tables(recovered, checkCancellation)
            try backUp(recovered, to: output, checkCancellation: checkCancellation, didStep: didStep)

            let result = try open(output, format: format, path: path, readOnly: true, checkCancellation: checkCancellation)
            guard try tables(result, checkCancellation) == expected else { throw Failure.incomplete(path) }
            for suffix in sidecars where FileManager.default.fileExists(atPath: output.path + suffix) {
                throw Failure.incomplete(path)
            }
            return expected
        } catch let SessionCatalogError.database(code) {
            // A cancelled check surfaces as an interrupted statement.
            try checkCancellation()
            throw failure(code, path)
        } catch SessionCatalogError.corruptSchema {
            throw Failure.damaged(path)
        }
    }

    private static func captureFiles(_ source: MinibrainSourceTree, database: String, to copy: URL, _ checkCancellation: () throws -> Void) throws {
        let path = source.path(database)
        // Absence is recorded as well, so a file that appears later fails `verify`.
        for name in [database] + sidecars.map({ database + $0 }) {
            _ = try source.stamp(name)
        }
        if let journal = try source.stamp(database + "-journal"), journal.size > 0 { throw Failure.unfinishedWrite(path) }
        var digests: [String: Data] = [:]
        for suffix in ["", "-wal"] where try suffix.isEmpty || source.exists(database + suffix) {
            digests[suffix] = try source.copy(database + suffix, to: URL(fileURLWithPath: copy.path + suffix))
        }
        for (suffix, digest) in digests where try source.digest(database + suffix) != digest {
            throw MinibrainSourceTree.Failure.changed(source.path(database + suffix))
        }
        try source.verify()

        let handle = try FileHandle(forReadingFrom: copy)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 100), header.count == 100,
              header.prefix(16) == Data("SQLite format 3\0".utf8)
        else { throw Failure.damaged(path) }
        if digests["-wal"] != nil {
            try requireWholeLog(at: URL(fileURLWithPath: copy.path + "-wal"), databaseHeader: header, path: path + "-wal", checkCancellation)
        }
    }

    private static func open(
        _ url: URL, format: Format, path: String, readOnly: Bool = false, checkCancellation: @escaping () throws -> Void
    ) throws -> SessionCatalogDatabase {
        let db = try SessionCatalogDatabase(url: url, readOnly: readOnly, createIfMissing: false)
        try db.execute("PRAGMA trusted_schema = OFF")
        try interruptible(db, checkCancellation) {
            guard try db.rows("PRAGMA integrity_check", map: { try SessionCatalogDatabase.string($0) }) == ["ok"],
                  try db.rows("PRAGMA foreign_key_check", map: { _ in () }).isEmpty
            else { throw Failure.damaged(path) }
        }
        let version = try db.integer("PRAGMA user_version") ?? 0
        guard version == format.userVersion, try db.integer("PRAGMA application_id") == format.applicationID else {
            throw Failure.unsupported(path, version: version)
        }
        return db
    }

    private static func backUp(
        _ input: SessionCatalogDatabase, to output: URL, checkCancellation: () throws -> Void, didStep: () throws -> Void
    ) throws {
        let destination = try SessionCatalogDatabase(url: output)
        try input.withConnection { source in
            try destination.withConnection { target in
                guard let backup = sqlite3_backup_init(target, "main", source, "main") else {
                    throw SessionCatalogError.database(sqlite3_errcode(target))
                }
                var step = SQLITE_OK
                var finish = SQLITE_OK
                do {
                    defer { finish = sqlite3_backup_finish(backup) }
                    repeat {
                        try checkCancellation()
                        step = sqlite3_backup_step(backup, pagesPerStep)
                        try didStep()
                    } while step == SQLITE_OK
                }
                guard step == SQLITE_DONE else { throw SessionCatalogError.database(step) }
                guard finish == SQLITE_OK else { throw SessionCatalogError.database(finish) }
            }
        }
        // The backup carries over the original's journal setting. The result has a single file, which
        // macOS would otherwise surround with an empty log.
        var keepsLog: Int32 = 0
        _ = destination.withConnection { sqlite3_file_control($0, "main", SQLITE_FCNTL_PERSIST_WAL, &keepsLog) }
        guard try destination.rows("PRAGMA journal_mode = DELETE", map: { try SessionCatalogDatabase.string($0) }) == ["delete"] else {
            throw SessionCatalogError.corruptSchema
        }
    }

    /// The rows of every table, in storage order, reduced to a count and a digest.
    private static func tables(_ db: SessionCatalogDatabase, _ checkCancellation: @escaping () throws -> Void) throws -> [String: Table] {
        let names = try db.rows("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name") {
            try SessionCatalogDatabase.string($0)
        }
        var result: [String: Table] = [:]
        for name in names {
            var hash = SHA256()
            var count: Int64 = 0
            let quoted = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            try interruptible(db, checkCancellation) {
                _ = try db.rows("SELECT * FROM \(quoted) ORDER BY rowid") { row in
                    count += 1
                    for column in 0 ..< sqlite3_column_count(row) {
                        // Reading the bytes may convert the value, so ask for its type first.
                        let type = sqlite3_column_type(row, column)
                        let bytes = sqlite3_column_blob(row, column)
                        let length = Int(sqlite3_column_bytes(row, column))
                        withUnsafeBytes(of: (type, Int32(length))) { hash.update(bufferPointer: $0) }
                        if let bytes, length > 0 { hash.update(bufferPointer: UnsafeRawBufferPointer(start: bytes, count: length)) }
                    }
                }
            }
            result[name] = Table(rows: count, digest: Data(hash.finalize()))
        }
        return result
    }

    private final class Check {
        let body: () throws -> Void
        init(_ body: @escaping () throws -> Void) {
            self.body = body
        }
    }

    /// Stops a long statement soon after a cancellation.
    private static func interruptible<T>(
        _ db: SessionCatalogDatabase, _ checkCancellation: @escaping () throws -> Void, _ body: () throws -> T
    ) throws -> T {
        let check = Check(checkCancellation)
        return try withExtendedLifetime(check) {
            db.withConnection {
                sqlite3_progress_handler($0, 10000, { context in
                    guard let context else { return 0 }
                    return (try? Unmanaged<Check>.fromOpaque(context).takeUnretainedValue().body()) == nil ? 1 : 0
                }, Unmanaged.passUnretained(check).toOpaque())
            }
            defer { db.withConnection { sqlite3_progress_handler($0, 0, nil, nil) } }
            return try body()
        }
    }

    private static func failure(_ code: Int32, _ path: String) -> Error {
        switch code & 0xFF {
        case SQLITE_FULL: MinibrainSourceTree.Failure.outOfSpace
        case SQLITE_CORRUPT, SQLITE_NOTADB: Failure.damaged(path)
        default: Failure.database(path, code: code)
        }
    }
}
