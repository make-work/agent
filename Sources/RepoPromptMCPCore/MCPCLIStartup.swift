import Darwin
import Foundation
import Logging
import RepoPromptShared

/// File-based debug logging for socket proxy debugging
/// Enable via: defaults write <preferences domain> enableSocketDebugLog -bool true
private let enableSocketDebugLog: Bool = ProcessInfo.processInfo.environment["MCP_SOCKET_DEBUG"] == "1" ||
    MCPFilesystemIdentity.current.preferences.bool(forKey: "enableSocketDebugLog")

private let debugLogURL: URL = {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/\(MCPFilesystemIdentity.current.applicationSupportDirectoryName)/socket-proxy-debug.log")
    guard enableSocketDebugLog else { return url }
    // Create directory if needed
    try? FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    // Clear old log on startup
    try? "".write(to: url, atomically: true, encoding: .utf8)
    return url
}()

/// Initializes process globals eagerly, in the order the executable's top-level code used to.
///
/// These globals lived in `main.swift`, where top-level declarations initialize in source order at
/// launch. As library globals they would initialize lazily on first use, which would move the
/// socket debug log truncation from startup to the first log write. Call this first in the entry.
package func bootstrapMCPCLIProcess() {
    _ = log
    switch MCPFilesystemIdentity.current.product {
    case .repoPromptCE: _ = debugLogURL
    case .minibrainAgent: break
    }
}

/// Everything after argument parsing may write logs, events or state. Help, version and app launch
/// have already exited by then, so they work without a profile.
/// The returned lease must stay alive for as long as the process runs.
package func admitMCPCLIProcess() -> DebugProfileAccessLease? {
    switch MCPFilesystemIdentity.current.product {
    case .repoPromptCE:
        return nil
    case .minibrainAgent:
        do {
            let lease = try MinibrainProfileAdmission.joinReady(.current)
            _ = debugLogURL
            return lease
        } catch {
            fputs("\(cliDisplayCommand()): \(error.localizedDescription)\n", stderr)
            exit(MCPCLIExitCode.connectionFailed.rawValue)
        }
    }
}

func debugLog(_ message: @autoclosure () -> String) {
    guard enableSocketDebugLog else { return }
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(timestamp)] \(message())\n"
    if let data = line.data(using: .utf8),
       let handle = try? FileHandle(forWritingTo: debugLogURL)
    {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        // First write or file doesn't exist
        try? line.write(to: debugLogURL, atomically: false, encoding: .utf8)
    }
}

// MARK: - App launch

enum AppLaunchError: LocalizedError, Equatable {
    case executablePathUnavailable
    case outsideApp(String)
    case wrongApp(String)

    var errorDescription: String? {
        let name = MCPFilesystemIdentity.current.productDisplayName
        return switch self {
        case .executablePathUnavailable: "Could not determine the running helper’s location. Open \(name) directly."
        case let .outsideApp(path): "\(path) is not inside \(name). Open the installed app once to repair this command."
        case let .wrongApp(path): "\(path) is not an intact copy of \(name)."
        }
    }
}

func repoPromptLaunchArguments(executableURL: URL, flavor: MCPFilesystemIdentity.BuildFlavor) -> [String] {
    repoPromptLaunchArguments(executableURL: executableURL, identity: .current.withBuildFlavor(flavor))
}

func repoPromptLaunchArguments(executableURL: URL, identity: MCPFilesystemIdentity) -> [String] {
    let appURL = enclosingApp(of: executableURL)
    if appURL.pathExtension == "app", FileManager.default.fileExists(atPath: appURL.path) {
        return [appURL.path]
    }
    return ["-b", identity.launchBundleIdentifier]
}

/// The app that contains this helper, by exact path. Launch Services could answer the same bundle
/// identifier with an older Make Work build, so it is never asked to choose. The app verifies its
/// own signature before it opens any state.
func verifiedEnclosingApp(executableURL: URL, identity: MCPFilesystemIdentity) throws -> URL {
    let app = enclosingApp(of: executableURL)
    guard app.lastPathComponent == identity.appBundleFileName,
          executableURL.path == app.appendingPathComponent("Contents/MacOS/\(identity.bundledHelperExecutableName)").path
    else { throw AppLaunchError.outsideApp(executableURL.path) }
    let main = app.appendingPathComponent("Contents/MacOS/\(identity.appExecutableName)")
    guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          info["CFBundleIdentifier"] as? String == identity.launchBundleIdentifier,
          info["CFBundleExecutable"] as? String == identity.appExecutableName,
          FileManager.default.isExecutableFile(atPath: main.path)
    else { throw AppLaunchError.wrongApp(app.path) }
    return app
}

private func enclosingApp(of executableURL: URL) -> URL {
    executableURL
        .deletingLastPathComponent() // MacOS
        .deletingLastPathComponent() // Contents
        .deletingLastPathComponent() // the app bundle
}

/// The running helper itself, with links resolved. The invoked name may be only a PATH entry.
func runningExecutable(pid: pid_t = getpid()) throws -> URL {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else {
        throw AppLaunchError.executablePathUnavailable
    }
    return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath()
}

/// Launches the app that contains this CLI. RepoPrompt CE falls back to Launch Services.
func launchRepoPromptApp() {
    let identity = MCPFilesystemIdentity.current
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    do {
        process.arguments = switch identity.product {
        case .repoPromptCE:
            repoPromptLaunchArguments(
                executableURL: URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath(),
                identity: identity
            )
        case .minibrainAgent:
            try [verifiedEnclosingApp(executableURL: runningExecutable(), identity: identity).path]
        }
        try process.run()
        process.waitUntilExit()
    } catch {
        fputs("Error: Failed to launch \(identity.productDisplayName) app: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
