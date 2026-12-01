//
//  RepoPromptTests.swift
//  RepoPromptTests
//
//  Created by Eric Provencher on 2024-06-25.
//

import XCTest
@testable import RepoPrompt

final class RepoPromptTests: XCTestCase {

	// MARK: - Process Deadlock Prevention Smoke Tests

	/// Tests that large stdout + large stdin don't cause cross-pipe deadlock.
	/// Child writes 8MB to stdout, then reads stdin fully, then exits.
	func testLargeStdoutAndLargeStdinNoDeadlock() async throws {
		let config = CLIProcessConfiguration(command: "/bin/sh", enableDebugLogging: false)
		let runner = CLIProcessRunner(config: config)

		// Create 8MB of stdin data
		let largeIn = String(repeating: "X", count: 8 * 1024 * 1024)

		// Child command: write 8MB to stdout, then consume stdin, then exit
		// This tests that readers drain stdout while stdin is being written
		let result = try await runner.run(
			args: ["-lc", "dd if=/dev/zero bs=1m count=8 2>/dev/null; cat >/dev/null"],
			stdin: largeIn,
			outputMode: .none,
			timeout: 10
		)

		XCTAssertEqual(result.status, 0, "Command should complete successfully without deadlock")
	}

	func testStreamingEmitsStdoutAndTermination() async throws {
		let config = CLIProcessConfiguration(command: "/bin/sh", enableDebugLogging: false)
		let runner = CLIProcessRunner(config: config)

		let stream = try await runner.runStreaming(
			args: ["-lc", "printf streamed"],
			stdin: nil,
			outputMode: .none,
			timeout: 5
		)

		var stdout = Data()
		var termination: (status: Int32, timedOut: Bool)?
		for try await event in stream {
			switch event {
			case .stdout(let data):
				stdout.append(data)
			case .stderr:
				break
			case .terminated(let status, let timedOut):
				termination = (status, timedOut)
			}
		}

		XCTAssertEqual(String(data: stdout, encoding: .utf8), "streamed")
		XCTAssertEqual(termination?.status, 0)
		XCTAssertEqual(termination?.timedOut, false)
	}

}
