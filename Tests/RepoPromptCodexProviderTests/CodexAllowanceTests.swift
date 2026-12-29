import Foundation
import os
import RepoPromptCodexProvider
import XCTest

final class CodexAllowanceTests: XCTestCase {
    private final class Client: CodexManagedAuthRPCClient {
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let account: String?
        let report: String?
        let changed: Bool
        let invalid: Bool
        let reset: Int

        init(account: String? = "A", report: String? = "A", changed: Bool = false, invalid: Bool = false, reset: Int = 1100) {
            self.reset = reset
            self.account = account
            self.report = report
            self.changed = changed
            self.invalid = invalid
        }

        func updateDefaultRequestTimeout(_: TimeInterval?) async {}
        func startIfNeeded() async throws {}
        func stop() async {
            calls.withLock { $0.append("stop") }
        }

        func subscribeNotifications() async -> AsyncStream<CodexAppServerClient.Notification> {
            AsyncStream { $0.finish() }
        }

        func request(method: String, params: [String: Any]?, timeout _: TimeInterval?) async throws -> [String: Any] {
            let index = calls.withLock { $0.append(method)
                return $0.count
            }
            switch method {
            case "account/read":
                XCTAssertEqual(params?["refreshToken"] as? Bool, false)
                var identity = ["type": "chatgpt", "email": "private@example.invalid"]
                identity["accountId"] = changed && index > 1 ? "B" : account
                return ["account": identity]
            case "account/rateLimits/read":
                var response: [String: Any] = ["ordinaryUsageAllowed": false, "rateLimits": [
                    "primary": ["usedPercent": 100, "windowDurationMins": 300, "resetsAt": reset],
                    "secondary": ["usedPercent": invalid ? -1 : 17, "windowDurationMins": 10080, "resetsAt": 9000]
                ]]
                response["accountId"] = report
                return response
            default: throw URLError(.badServerResponse)
            }
        }
    }

    private func service(_ client: Client) -> CodexManagedAuthRecoveryService {
        CodexManagedAuthRecoveryService(clientFactory: { client }, now: { Date(timeIntervalSince1970: 1000) })
    }

    func testVerifiedZeroAndResetDiscardWholeReportWithoutIdentityOrNewReads() async throws {
        let client = Client(report: nil)
        let owner = service(client)
        let result = await owner.checkAllowance()
        let report = try XCTUnwrap(result)
        let now = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(report.account.email, "private@example.invalid")
        for _ in 0 ..< 10000 {
            XCTAssertEqual(report.chooserText(at: now, epoch: owner.allowanceEpoch), "5h 0%, 7d 83% remaining")
        }
        XCTAssertNil(report.chooserText(at: now.addingTimeInterval(100), epoch: owner.allowanceEpoch))
        XCTAssertNil(report.chooserText(at: now.addingTimeInterval(-1), epoch: owner.allowanceEpoch))
        owner.allowanceEpoch.invalidate()
        XCTAssertNil(report.chooserText(at: now, epoch: owner.allowanceEpoch))
        XCTAssertEqual(client.calls.withLock { $0 }, ["account/read", "account/rateLimits/read", "account/read", "stop"])
    }

    func testExpiryBeforeResetAndOneInvalidationPerCheck() async throws {
        let owner = service(Client(reset: 9000))
        let epoch = owner.allowanceEpoch
        let events = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: CodexAllowanceEpoch.changed, object: nil, queue: nil) { event in
            guard event.object as? CodexAllowanceEpoch === epoch else { return }
            events.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        epoch.invalidate()
        XCTAssertEqual(events.withLock { $0 }, 0)
        let result = await owner.checkAllowance()
        let report = try XCTUnwrap(result)
        XCTAssertTrue(report.isCurrent(at: report.checked.addingTimeInterval(299), epoch: epoch))
        XCTAssertFalse(report.isCurrent(at: report.checked.addingTimeInterval(300), epoch: epoch))
        for _ in 0 ..< 10000 {
            epoch.invalidate()
        }
        XCTAssertEqual(events.withLock { $0 }, 1)
    }

    func testNoCreditForUnboundChangedOrInvalidReports() async {
        for client in [Client(report: "B"), Client(changed: true), Client(account: nil, report: nil), Client(invalid: true)] {
            let result = await service(client).checkAllowance()
            XCTAssertNil(result)
            XCTAssertEqual(client.calls.withLock { $0.last }, "stop")
        }
    }
}
