import XCTest
@testable import RepoPrompt

final class FilePreviewLineIndexTests: XCTestCase {
	private func lines(_ count: Int) -> [DisplayLine] {
		(0..<count).map { n in
			DisplayLine(
				id: .content(n),
				lineNumber: n,
				content: "",
				change: FileChange.dummy,
				changeLineIndex: nil,
				changeState: .pending,
				showSummary: false
			)
		}
	}

	func testPicksTheRowUnderTheYAcrossAWrappedRow() {
		let frames: [DisplayLine.Key: Range<CGFloat>] = [
			.content(0): 0..<20,
			.content(1): 20..<80,
			.content(2): 80..<100,
		]
		let displayLines = lines(3)

		XCTAssertEqual(FilePreviewView.lineIndex(atY: 50, rowFrames: frames, lines: displayLines), 1)
		XCTAssertEqual(FilePreviewView.lineIndex(atY: 80, rowFrames: frames, lines: displayLines), 2)
		XCTAssertEqual(FilePreviewView.lineIndex(atY: 140, rowFrames: frames, lines: displayLines), 2)
		XCTAssertEqual(FilePreviewView.lineIndex(atY: -5, rowFrames: frames, lines: displayLines), 0)
	}

	func testUsesOnlyTheRenderedRows() {
		let frames: [DisplayLine.Key: Range<CGFloat>] = [
			.content(5): 100..<120,
			.content(6): 120..<160,
			.content(7): 160..<180,
		]

		XCTAssertEqual(FilePreviewView.lineIndex(atY: 130, rowFrames: frames, lines: lines(10)), 6)
	}

	func testReturnsNilWhenNoRowIsRendered() {
		XCTAssertNil(FilePreviewView.lineIndex(atY: 10, rowFrames: [:], lines: lines(3)))
	}
}
