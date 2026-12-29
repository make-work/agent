import Foundation

/// A process-local fence, not an account cache. No account data is sent with the change.
package final class CodexAllowanceEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    package static let changed = Notification.Name("CodexAllowanceEpoch.changed")

    package init() {}

    package var current: UInt64 {
        lock.withLock { generation }
    }

    private var armed = false

    func beginCheck() -> UInt64 {
        lock.withLock {
            armed = true
            return generation
        }
    }

    package func invalidate() {
        let notify = lock.withLock {
            generation &+= 1
            defer { armed = false }
            return armed
        }
        if notify {
            NotificationCenter.default.post(name: Self.changed, object: self)
        }
    }
}

package struct CodexAllowance: Sendable {
    package struct Window: Sendable {
        package let minutes: Int
        package let remaining: Int
        package let reset: Date

        package var duration: String {
            if minutes.isMultiple(of: 1440) {
                return "\(minutes / 1440)d"
            }
            if minutes.isMultiple(of: 60) {
                return "\(minutes / 60)h"
            }
            return "\(minutes)m"
        }
    }

    package let account: CodexManagedAccount
    package let checked: Date
    package let windows: [Window]
    package let generation: UInt64

    /// Discard the whole report at the first reset: the other window alone could mislead.
    package var expiry: Date {
        windows.reduce(checked.addingTimeInterval(5 * 60)) { min($0, $1.reset) }
    }

    package func isCurrent(at now: Date, epoch: CodexAllowanceEpoch) -> Bool {
        generation == epoch.current && now >= checked && now < expiry
    }

    package func chooserText(at now: Date, epoch: CodexAllowanceEpoch) -> String? {
        guard isCurrent(at: now, epoch: epoch) else { return nil }
        return windows.map { "\($0.duration) \($0.remaining)%" }.joined(separator: ", ") + " remaining"
    }

    private struct Response: Decodable {
        struct Limits: Decodable {
            struct Period: Decodable {
                let usedPercent: Int
                let windowDurationMins: Int
                let resetsAt: Int
            }

            let primary: Period?
            let secondary: Period?
            let limitId: String?
            let planType: String?
            let spendControlReached: Bool?
            let rateLimitReachedType: String?
        }

        let accountId: String?
        let ordinaryUsageAllowed: Bool?
        let rateLimits: Limits
    }

    static func parse(_ raw: [String: Any], account: CodexManagedAccount, checked: Date, generation: UInt64) -> Self? {
        guard account.accountType == "chatgpt", let email = account.email, !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let response = try? JSONDecoder().decode(Response.self, from: data),
              let id = response.accountId ?? account.accountID, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              account.accountID == nil || account.accountID == id
        else { return nil }
        let limits = response.rateLimits
        guard limits.limitId == nil || limits.limitId == "codex",
              limits.planType == nil || limits.planType == account.planType,
              limits.spendControlReached != true
        else { return nil }
        var windows = [Window]()
        for period in [limits.primary, limits.secondary].compactMap(\.self) {
            let reset = Date(timeIntervalSince1970: Double(period.resetsAt))
            guard (0 ... 100).contains(period.usedPercent), period.windowDurationMins > 0,
                  reset > checked, reset.timeIntervalSince(checked) <= Double(period.windowDurationMins) * 60
            else { return nil }
            windows.append(Window(minutes: period.windowDurationMins, remaining: 100 - period.usedPercent, reset: reset))
        }
        guard !windows.isEmpty, (limits.rateLimitReachedType == nil && response.ordinaryUsageAllowed != false)
            || windows.contains(where: { $0.remaining == 0 }) else { return nil }
        return Self(account: account, checked: checked, windows: windows, generation: generation)
    }

    /// Read both sides of the report on one owned transport. Some account/read versions
    /// expose only ChatGPT email and plan; never infer identity from the plan alone.
    static func read(
        client: any CodexManagedAuthRPCClient,
        timeout: TimeInterval,
        generation: UInt64,
        now: @Sendable () -> Date
    ) async -> Self? {
        func identity() async throws -> CodexManagedAccount? {
            let raw = try await client.request(method: "account/read", params: ["refreshToken": false], timeout: timeout)
            return CodexManagedAuthRecoveryService.parseManagedAccount(from: raw)
        }
        await client.updateDefaultRequestTimeout(timeout)
        do {
            try await client.startIfNeeded()
            guard let before = try await identity(), before.accountType == "chatgpt" else { return nil }
            try Task.checkCancellation()
            let raw = try await client.request(method: "account/rateLimits/read", params: nil, timeout: timeout)
            let checked = now()
            guard try await identity() == before else { return nil }
            return parse(raw, account: before, checked: checked, generation: generation)
        } catch {
            // An unavailable report is unknown. Never pass through account RPC errors.
            return nil
        }
    }
}
