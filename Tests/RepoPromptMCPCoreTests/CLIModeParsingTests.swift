@testable import RepoPromptMCPCore
import XCTest

#if DEBUG
    final class CLIModeParsingTests: XCTestCase {
        func testSingleShotRetainsLastSharedSelectorValues() {
            let mode = parseCLIMode(arguments: [
                "rpce-cli",
                "--tab", "first-tab",
                "-t", "last-tab",
                "--context-id", "first-context",
                "--context-id", "last-context",
                "-c", "workspace_context"
            ])

            guard case let .exec(options) = mode, case let .call(toolName, jsonPayload)? = options.oneShot else {
                return XCTFail("Expected a one-shot tool call")
            }

            XCTAssertEqual(toolName, "workspace_context")
            XCTAssertNil(jsonPayload)
            XCTAssertEqual(options.tabID, "last-tab")
            XCTAssertEqual(options.contextID, "last-context")
        }

        func testInteractiveFlagsAreRejectedInsteadOfSelectingAnotherMode() {
            for flags in [["-i"], ["--interactive"], ["-i", "-w", "3", "-t", "review-tab"]] {
                guard case .missingCommand = parseCLIMode(arguments: ["rpce-cli"] + flags) else {
                    XCTFail("Expected \(flags) to be rejected")
                    continue
                }
            }
            guard case .proxy(.app) = parseCLIMode(arguments: ["rpce-cli"]) else {
                return XCTFail("Expected no arguments to keep selecting proxy mode")
            }
        }

        func testOneShotFlagsSelectTheirCommandsAndCarryJSONGivenInEitherOrder() {
            for flags in [["-c", "read_file", "-j", "{}"], ["-j", "{}", "-c", "read_file"]] {
                guard case let .exec(options) = parseCLIMode(arguments: ["rpce-cli"] + flags),
                      case .call("read_file", "{}")? = options.oneShot
                else {
                    XCTFail("Expected \(flags) to call read_file")
                    continue
                }
                XCTAssertTrue(options.prettyJSON)
            }
            guard case let .exec(schema) = parseCLIMode(arguments: ["rpce-cli", "--tools-schema", "--compact"]),
                  case .toolsSchema(.all)? = schema.oneShot
            else { return XCTFail("Expected --tools-schema") }
            XCTAssertFalse(schema.prettyJSON)
            guard case let .exec(list) = parseCLIMode(arguments: ["rpce-cli", "--list-tools=groups"]),
                  case .tools(.groupNames)? = list.oneShot
            else { return XCTFail("Expected --list-tools=groups") }
            guard case let .exec(describe) = parseCLIMode(arguments: ["rpce-cli", "-d", "file_search"]),
                  case .describe("file_search")? = describe.oneShot
            else { return XCTFail("Expected -d") }
            guard case let .exec(snapshot) = parseCLIMode(arguments: ["rpce-cli", "-s", "tools.json"]),
                  case .snapshot("tools.json")? = snapshot.oneShot
            else { return XCTFail("Expected -s") }
        }

        func testExecModePrecedenceAndSelectorStateRemainUnchanged() {
            let mode = parseCLIMode(arguments: [
                "rpce-cli",
                "-c", "workspace_context",
                "-t", "review-tab",
                "--context-id", "compose-context",
                "-e", "tree"
            ])

            guard case let .exec(options) = mode else {
                return XCTFail("Expected exec mode to retain precedence over one-shot flags")
            }

            XCTAssertNil(options.oneShot)
            XCTAssertEqual(options.commands, ["tree"])
            XCTAssertEqual(options.tabID, "review-tab")
            XCTAssertEqual(options.contextID, "compose-context")
        }
    }
#endif
