import Foundation
import RepoPromptShared

struct DeviceIdentity {
    static let shared = DeviceIdentity()
    let id: String

    private init() {
        let fm = FileManager.default
        let fileURL = fm.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
            .appendingPathComponent(MCPFilesystemIdentity.current.deviceIdentityRelativePath)
        let baseDir = fileURL.deletingLastPathComponent()

        #if DEBUG
            fputs("CLI DeviceIdentity: Looking for device ID at: \(fileURL.path)\n", stderr)
        #endif

        try? fm.createDirectory(
            at: baseDir,
            withIntermediateDirectories: true
        )

        if let data = try? Data(contentsOf: fileURL),
           let str = String(data: data, encoding: .utf8)?
           .trimmingCharacters(in: .whitespacesAndNewlines),
           !str.isEmpty
        {
            id = str
            #if DEBUG
                fputs("CLI DeviceIdentity: Loaded existing device ID: \(str)\n", stderr)
            #endif
        } else {
            let newID = UUID().uuidString
            try? newID.data(using: .utf8)?
                .write(to: fileURL, options: [.atomic])
            id = newID
            #if DEBUG
                fputs("CLI DeviceIdentity: Created new device ID: \(newID)\n", stderr)
            #endif
        }
    }
}
