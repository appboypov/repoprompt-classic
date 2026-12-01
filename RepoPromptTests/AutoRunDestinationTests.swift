import XCTest
@testable import RepoPrompt

final class AutoRunDestinationTests: XCTestCase {
	func testCheckingAgentReplacesChat() {
		XCTAssertEqual(AutoRunDestination.chat.toggling(.agent), .agent)
	}

	func testUncheckingSelectedDestinationClearsIt() {
		XCTAssertEqual(AutoRunDestination.agent.toggling(.agent), AutoRunDestination.none)
	}

	func testCheckingChatFromNoneSelectsChat() {
		XCTAssertEqual(AutoRunDestination.none.toggling(.chat), .chat)
	}
}
