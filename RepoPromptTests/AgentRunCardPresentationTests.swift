import Foundation
import XCTest
@testable import RepoPrompt

final class AgentRunCardPresentationTests: XCTestCase {
	func testPresentationPrefersInteractionPromptWhileWaitingForInput() throws {
		let args = try makeArgs(op: "wait", sessionID: UUID())
		let presentation = AgentRunCardPresentation(
			resultObject: [
				"status": "waiting_for_input",
				"session": ["name": "Child Session"],
				"agent": [
					"name": "Codex",
					"id": "codexExec",
					"model": "gpt-5.4",
					"reasoning_effort": "medium"
				],
				"interaction": [
					"kind": "approval",
					"prompt": "Approve the command?"
				],
				"_meta": [
					"delivery": "queued_follow_up"
				]
			],
			args: args
		)

		XCTAssertEqual(presentation?.visualStatus, .warning)
		XCTAssertEqual(presentation?.subtitle, "Needs Input • Child Session • Codex • gpt-5.4 • reasoning medium • approval needed")
		XCTAssertEqual(presentation?.detailText, "Approve the command?")
	}

	func testPresentationUsesExploreOpOverrideForWaitStatus() throws {
		let presentation = AgentRunCardPresentation(
			resultObject: [
				"status": "running",
				"session": ["name": "Explore Child"],
				"agent": ["name": "Explore"]
			],
			args: nil,
			opOverride: "wait"
		)

		XCTAssertEqual(presentation?.visualStatus, .neutral)
		XCTAssertEqual(presentation?.subtitle, "Still Running • Explore Child • Explore")
	}

	func testPresentationFallsBackToSessionIDWithoutSessionName() throws {
		let sessionID = UUID()
		let args = try makeArgs(op: "wait", sessionID: sessionID)
		let presentation = AgentRunCardPresentation(
			resultObject: [
				"status": "completed",
				"assistant_text": "hello world"
			],
			args: args
		)

		XCTAssertEqual(presentation?.subtitle, "Run Complete • \(sessionID.uuidString)")
		XCTAssertNil(presentation?.detailText)
	}

	private func makeArgs(
		op: String,
		sessionID: UUID
	) throws -> ToolArgsDTOs.AgentRunArgs {
		let object: [String: Any] = ["op": op, "session_id": sessionID.uuidString]
		let data = try JSONSerialization.data(withJSONObject: object)
		return try JSONDecoder().decode(ToolArgsDTOs.AgentRunArgs.self, from: data)
	}
}
