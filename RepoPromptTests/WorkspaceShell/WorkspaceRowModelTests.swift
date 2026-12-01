import XCTest
@testable import RepoPrompt

final class WorkspaceRowModelTests: XCTestCase {
	func testInitialsFromFirstTwoWords() {
		XCTAssertEqual(WorkspaceRowModel.initials(for: "repo prompt classic"), "RP")
		XCTAssertEqual(WorkspaceRowModel.initials(for: "Solo"), "S")
		XCTAssertEqual(WorkspaceRowModel.initials(for: "  spaced   out "), "SO")
		XCTAssertEqual(WorkspaceRowModel.initials(for: ""), "")
	}
}
