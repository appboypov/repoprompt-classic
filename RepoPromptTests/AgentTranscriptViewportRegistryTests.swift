import XCTest
@testable import RepoPrompt

@MainActor
final class AgentTranscriptViewportRegistryTests: XCTestCase {
	func testDetachedViewportTrackingModeContainsOnlyTargetedRows() {
		let targeted = AgentDetachedViewportTrackingMode.targetedRows(["block-a", "block-b"])

		XCTAssertTrue(targeted.shouldTrackCandidates)
		XCTAssertTrue(targeted.containsRowTracking(for: "block-a"))
		XCTAssertFalse(targeted.containsRowTracking(for: "block-c"))
		XCTAssertFalse(AgentDetachedViewportTrackingMode.blockOnly.containsRowTracking(for: "block-a"))
		XCTAssertFalse(AgentDetachedViewportTrackingMode.off.shouldTrackCandidates)
	}
}
