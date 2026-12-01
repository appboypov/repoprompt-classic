import XCTest
@testable import RepoPrompt

final class DiscoverAgentInstructionsAndPlanTests: XCTestCase {
	func testJoinsInstructionsAndPlanWithBlankLine() {
		let text = DiscoverAgentViewModel.composeInstructionsAndPlan(instructions: "Do X", plan: "1. Step")

		XCTAssertEqual(text, "Do X\n\n1. Step")
	}

	func testTrimsSurroundingWhitespace() {
		let text = DiscoverAgentViewModel.composeInstructionsAndPlan(instructions: "  Do X\n\n", plan: "\n1. Step  ")

		XCTAssertEqual(text, "Do X\n\n1. Step")
	}

	func testBlankInstructionsYieldPlanOnly() {
		let text = DiscoverAgentViewModel.composeInstructionsAndPlan(instructions: "  \n", plan: "1. Step")

		XCTAssertEqual(text, "1. Step")
	}

	func testMissingPlanKeepsInstructionsVerbatim() {
		let text = DiscoverAgentViewModel.composeInstructionsAndPlan(instructions: "  Do X\n", plan: nil)

		XCTAssertEqual(text, "  Do X\n")
	}

	func testBlankPlanKeepsInstructionsVerbatim() {
		let text = DiscoverAgentViewModel.composeInstructionsAndPlan(instructions: "  Do X\n", plan: " \n")

		XCTAssertEqual(text, "  Do X\n")
	}
}
