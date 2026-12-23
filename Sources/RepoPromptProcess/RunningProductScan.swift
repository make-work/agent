import Darwin
import Foundation
import RepoPromptShared

/// Finds processes of this user that could be writing to a profile while it is copied. RepoPrompt CE
/// has no lock that an importer could take, so this evidence is the only guard. It detects ordinary
/// activity and does not claim to exclude a hostile process.
package enum RunningProductScan {
    package struct Process: Equatable {
        package let pid: Int32
        /// Together with the PID, tells this process from a later one that reuses the PID.
        package let startedAt: UInt64
        package let executable: Executable
        package let files: Files

        package enum Executable: Equatable {
            case file(String)
            /// The file is gone, as after an update that did not restart the process. `launchPath` is what
            /// was asked to run, possibly a link. `names` are the kernel's own, taken from the file itself.
            case replaced(launchPath: String, names: [String])
            case unidentified

            var path: String {
                switch self {
                case let .file(path), let .replaced(path, _): path
                case .unidentified: ""
                }
            }

            /// Every name that could tell what this is. A link and the file behind it often differ.
            var names: [String] {
                let kernelNames = if case let .replaced(_, names) = self { names } else { [String]() }
                return kernelNames + [(path as NSString).lastPathComponent]
            }
        }

        package enum Files: Equatable {
            /// Files and directories open for writing, and how many could not be examined at all. The path
            /// of a writable file is empty when the system did not reveal it.
            case visible(writable: [String], hidden: Int)
            case denied

            var isComplete: Bool {
                if case let .visible(writable, 0) = self { !writable.contains("") } else { false }
            }
        }

        package init(pid: Int32, startedAt: UInt64, executable: Executable, files: Files) {
            self.pid = pid
            self.startedAt = startedAt
            self.executable = executable
            self.files = files
        }
    }

    /// An application as AppKit reports it. The app target supplies these.
    package struct Application: Equatable {
        package let pid: Int32
        package let bundleIdentifier: String
        package let bundlePath: String?

        package init(pid: Int32, bundleIdentifier: String, bundlePath: String?) {
            self.pid = pid
            self.bundleIdentifier = bundleIdentifier
            self.bundlePath = bundlePath
        }
    }

    package struct Finding: Equatable {
        package enum Reason: Equatable {
            /// A build of either product, or the command-line helper of one.
            case product
            case writing(String)
            /// The system did not reveal which program this is.
            case unidentified
            /// The system did not reveal everything that this process has open.
            case hidesFiles
        }

        package let pid: Int32
        package let path: String
        package let reason: Reason
    }

    package enum Failure: Error, Equatable, LocalizedError {
        case unavailable(code: Int32)

        package var errorDescription: String? {
            switch self {
            case let .unavailable(code): "Running processes could not be listed: \(String(cString: strerror(code)))."
            }
        }
    }

    /// Every product and flavor that shares an identity with, or may write to, the source.
    private static let identities: [MCPFilesystemIdentity] = [
        .repoPromptCE(.release), .repoPromptCE(.debug), .minibrainAgent(.release), .minibrainAgent(.debug)
    ]

    package static let bundleIdentifiers = Set(identities.flatMap { [$0.launchBundleIdentifier, $0.preferencesDomain] })
    static let executableNames = Set(identities.flatMap {
        [
            $0.appExecutableName, $0.pathCLICommandName, $0.userSpaceCLIFileName,
            (ManagedCLIPathPolicy.bundledHelper(for: $0) as NSString).lastPathComponent
        ]
    })

    package static func isProduct(bundleIdentifier: String?) -> Bool {
        bundleIdentifier.map(bundleIdentifiers.contains) == true
    }

    /// The processes that stop a copy of `roots`, in PID order. `roots` must be free of links.
    package static func findings(
        processes: [Process], applications: [Application], roots: [URL], excluding ownPID: Int32 = getpid()
    ) -> [Finding] {
        let protected = roots.map(\.standardizedFileURL.pathComponents)
        let products = Dictionary(
            applications.filter { isProduct(bundleIdentifier: $0.bundleIdentifier) }.map { ($0.pid, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var found: [Int32: Finding] = [:]
        for (pid, application) in products where pid != ownPID {
            found[pid] = Finding(pid: pid, path: application.bundlePath ?? application.bundleIdentifier, reason: .product)
        }
        for process in processes where process.pid != ownPID && found[process.pid] == nil {
            if let reason = reason(process, protected: protected) {
                found[process.pid] = Finding(pid: process.pid, path: process.executable.path, reason: reason)
            }
        }
        return found.values.sorted { $0.pid < $1.pid }
    }

    private static func reason(_ process: Process, protected: [[String]]) -> Finding.Reason? {
        guard executableNames.isDisjoint(with: process.executable.names) else { return .product }
        if case let .visible(writable, _) = process.files, let file = writable.first(where: { file in
            guard !file.isEmpty else { return false }
            let components = URL(fileURLWithPath: file).standardizedFileURL.pathComponents
            return protected.contains { components.starts(with: $0) }
        }) { return .writing(file) }
        if process.executable == .unidentified { return .unidentified }
        return switch process.files {
        case .denied: .hidesFiles
        case let .visible(writable, hidden): writable.contains("") || (hidden > 0 && !isSystemAgent(process.executable)) ? .hidesFiles : nil
        }
    }

    /// macOS withholds some files that its own background agents have open, and restarts those agents, so
    /// the user could not get past them. These are the only places where such agents were found. Apps,
    /// shells and tools elsewhere in the system are not among them, nor is a program whose file is gone.
    private static func isSystemAgent(_ executable: Process.Executable) -> Bool {
        guard case let .file(path) = executable else { return false }
        return ["/System/Library/Frameworks/", "/System/Library/PrivateFrameworks/", "/usr/libexec/"].contains { path.hasPrefix($0) }
    }

    // MARK: - Observation

    /// Everything this user is running now, except processes that have already exited.
    package static func observe() throws -> [Process] {
        let uid = getuid()
        // More room than the last count, because processes start between the two calls.
        let expected = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard expected > 0 else { throw Failure.unavailable(code: errno) }
        var pids = [pid_t](repeating: 0, count: Int(expected) / MemoryLayout<pid_t>.stride + 256)
        let size = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let used = proc_listpids(UInt32(PROC_UID_ONLY), uid, &pids, size)
        guard used > 0, used < size else { throw Failure.unavailable(code: used > 0 ? ENOMEM : errno) }
        return pids.prefix(Int(used) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }.compactMap(observe)
    }

    /// What the system said about one process or one descriptor.
    enum Answer: Equatable {
        case known, gone, refused

        /// `bytes` is what a query returned, and `code` the error it left. Only the errors in `gone`
        /// prove that the subject no longer exists. Any other one hides something.
        init(bytes: Int32, expecting size: Int32? = nil, code: Int32, gone: Int32...) {
            if let size, bytes == size { self = .known }
            else if size == nil, bytes > 0 || (bytes == 0 && code == 0) { self = .known }
            else { self = gone.contains(code) ? .gone : .refused }
        }
    }

    /// Which process a PID stands for at one moment, and which program it runs.
    enum Identity: Equatable {
        case running(since: UInt64, names: [String]), exited, refused
    }

    /// Nil only when the process has exited. One that hides itself is reported as such.
    static func observe(pid: Int32) -> Process? {
        let first = identity(pid)
        if first == .exited { return nil }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        errno = 0
        let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
        let code = errno
        let path = length > 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : nil
        let launchPath = path == nil && code == ENOENT ? launchPath(of: pid) : nil
        let files = first == .refused ? .denied : openFiles(pid)
        // What is missing may be missing because the process exited or became another one meanwhile.
        let last = path == nil || !files.isComplete ? identity(pid) : first
        if last == .exited { return nil }
        let startedAt: UInt64 = if case let .running(since, _) = first { since } else { 0 }
        return Process(
            pid: pid, startedAt: startedAt,
            executable: executable(path: path, code: code, launchPath: launchPath, first: first, last: last), files: files
        )
    }

    /// What a process runs, given the answers about its path between `first` and `last`. Only ENOENT says
    /// that the file is gone. Any other failure hides the program, and so does a process that changed.
    static func executable(path: String?, code: Int32, launchPath: String?, first: Identity, last: Identity) -> Process.Executable {
        if case .running = first, case .running = last, first != last { return .unidentified }
        if let path { return .file(path) }
        guard code == ENOENT, first == last, case let .running(_, names) = first, !names.isEmpty, let launchPath else { return .unidentified }
        return .replaced(launchPath: launchPath, names: names)
    }

    /// The path that was given to the system when this program was started.
    private static func launchPath(of pid: Int32) -> String? {
        var limit: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.argmax", &limit, &size, nil, 0) == 0, limit > 0 else { return nil }
        // A smaller buffer would receive the end of the arguments, not their beginning.
        var arguments = [UInt8](repeating: 0, count: Int(limit))
        var request = [CTL_KERN, KERN_PROCARGS2, pid]
        size = arguments.count
        guard sysctl(&request, UInt32(request.count), &arguments, &size, nil, 0) == 0 else { return nil }
        return launchPath(in: arguments.prefix(size))
    }

    /// The path comes after the argument count and before the arguments, which a process may word freely.
    static func launchPath(in arguments: ArraySlice<UInt8>) -> String? {
        let text = arguments.dropFirst(MemoryLayout<Int32>.size)
        guard let end = text.firstIndex(of: 0), end > text.startIndex else { return nil }
        return String(bytes: text[..<end], encoding: .utf8)
    }

    /// A process that has exited can no longer write, whether or not its parent has noticed.
    private static func identity(_ pid: Int32) -> Identity {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        errno = 0
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return switch Answer(bytes: bytes, expecting: size, code: errno, gone: ESRCH) {
        case .gone: .exited
        case .refused: .refused
        case .known where info.pbi_status == UInt32(SZOMB): .exited
        case .known:
            .running(
                since: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                names: [text(info.pbi_name), text(info.pbi_comm)].filter { !$0.isEmpty }
            )
        }
    }

    /// A string that the system stored in a fixed array.
    private static func text(_ array: some Any) -> String {
        withUnsafeBytes(of: array) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func openFiles(_ pid: Int32) -> Process.Files {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let expected = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard expected > 0 else { return .denied }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(expected) / stride + 64)
        errno = 0
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        guard Answer(bytes: used, code: errno, gone: ESRCH) == .known, Int(used) < descriptors.count * stride else { return .denied }
        var writable: [String] = []
        var hidden = 0
        for descriptor in descriptors.prefix(Int(used) / stride) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            errno = 0
            let bytes = proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size)
            switch Answer(bytes: bytes, expecting: size, code: errno, gone: EBADF, ENOENT) {
            case .known: break
            // Closed since the list was taken, or revoked, as a terminal is when its window closes.
            case .gone: continue
            case .refused:
                hidden += 1
                continue
            }
            guard info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
            writable.append(text(info.pvip.vip_path))
        }
        return .visible(writable: writable, hidden: hidden)
    }
}
