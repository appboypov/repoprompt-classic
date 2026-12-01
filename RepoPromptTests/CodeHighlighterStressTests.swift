import XCTest
@testable import RepoPrompt
import AppKit

final class CodeHighlighterStressTests: XCTestCase {

	func testChunkedHighlightingColoursKeywordAcrossBoundaries() {
		let sample = PathologicalInputFactory.makeChunkBoundarySource()
		let attributed = Self.makeMutableString(sample.source)
		CodeHighlighter.applyHighlighting(to: attributed, code: sample.source)
		let colour = attributed.attribute(.foregroundColor, at: sample.keywordLocation, effectiveRange: nil) as? NSColor
		XCTAssertNotNil(colour)
		XCTAssertFalse(colour?.isEqual(NSColor.white) ?? true, "Chunked processing should still colour keywords that straddle windows")
	}

	private static func makeMutableString(_ source: String) -> NSMutableAttributedString {
		return NSMutableAttributedString(
			string: source,
			attributes: [
				.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
				.foregroundColor: NSColor.white
			]
		)
	}
}

private enum PathologicalInputFactory {

	static func makeChunkBoundarySource() -> (source: String, keywordLocation: Int) {
		let filler = String(repeating: "let placeholder = 42\n", count: 200)
		let keywordLine = "func acrossChunks() { return placeholder }\n"
		let source = filler + keywordLine + filler
		let nsSource = source as NSString
		let keywordRange = nsSource.range(of: "func acrossChunks()")
		XCTAssertNotEqual(keywordRange.location, NSNotFound)
		return (source, keywordRange.location)
	}
}
