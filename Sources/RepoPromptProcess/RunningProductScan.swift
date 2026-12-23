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
        /// Nil when the system did not reveal it.
        package let executablePath: String?
        package let files: Files

        package enum Files: Equatable {
            /// Files and directories open for writing, and how many could not be examined.
            case visible(writable: [String], hidden: Int)
            case denied
        }

        package init(pid: Int32, startedAt: UInt64, executablePath: String?, files: Files) {
            self.pid = pid
            self.startedAt = startedAt
            self.executablePath = executablePath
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
            /// The system hid what this process has open.
            case unknown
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
        [$0.appExecutableName, $0.pathCLICommandName, (ManagedCLIPathPolicy.bundledHelper(for: $0) as NSString).lastPathComponent]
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
            guard let path = process.executablePath else {
                found[process.pid] = Finding(pid: process.pid, path: "", reason: .unknown)
                continue
            }
            let reason: Finding.Reason? = if executableNames.contains((path as NSString).lastPathComponent) {
                .product
            } else {
                switch process.files {
                case let .visible(writable, hidden):
                    writable.first { file in
                        let components = URL(fileURLWithPath: file).standardizedFileURL.pathComponents
                        return protected.contains { components.starts(with: $0) }
                    }.map(Finding.Reason.writing) ?? (hidden > 0 && !isSystemExecutable(path) ? .unknown : nil)
                case .denied: isSystemExecutable(path) ? nil : .unknown
                }
            }
            if let reason { found[process.pid] = Finding(pid: process.pid, path: path, reason: reason) }
        }
        return found.values.sorted { $0.pid < $1.pid }
    }

    /// macOS withholds some files that its own agents have open. Its sealed volume holds no product.
    private static func isSystemExecutable(_ path: String) -> Bool {
        ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/"].contains { path.hasPrefix($0) }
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

    static func observe(pid: Int32) -> Process? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        // A process that has exited can no longer write, whether or not its parent has noticed.
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) else {
            return errno == EPERM ? Process(pid: pid, startedAt: 0, executablePath: nil, files: .denied) : nil
        }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let hasPath = proc_pidpath(pid, &path, UInt32(path.count)) > 0
        let files = openFiles(pid)
        if !hasPath || files == .denied, kill(pid, 0) != 0, errno == ESRCH { return nil }
        return Process(
            pid: pid,
            startedAt: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
            executablePath: hasPath ? String(cString: path) : nil,
            files: files
        )
    }

    private static func openFiles(_ pid: Int32) -> Process.Files {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let expected = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard expected > 0 else { return .denied }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(expected) / stride + 64)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        guard used >= 0, Int(used) < descriptors.count * stride else { return .denied }
        var writable: [String] = []
        var hidden = 0
        for descriptor in descriptors.prefix(Int(used) / stride) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
                // A descriptor closed since the list was taken is not evidence of anything.
                if errno == EPERM || errno == EACCES { hidden += 1 }
                continue
            }
            guard info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
            writable.append(withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
        }
        return .visible(writable: writable, hidden: hidden)
    }
}
