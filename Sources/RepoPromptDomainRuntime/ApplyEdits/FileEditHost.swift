import Foundation

package protocol FileEditHost {
    func fileExists(path: String) async -> Bool
    func readText(path: String) async throws -> String
    func writeText(path: String, content: String, overwrite: Bool) async throws
    /// Writes an edit worked out from `expectedOriginalText`, or nothing if the file has changed since.
    func writeTextIfUnchanged(path: String, content: String, expectedOriginalText: String) async throws
}
