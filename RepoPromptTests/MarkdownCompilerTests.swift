import XCTest
import Markdown
@testable import RepoPrompt

final class MarkdownCompilerTests: XCTestCase {
	func testCodeBlockSourceRangeExcludesLayoutSpacers() {
		let code = "let value = 42"
		let markdown = """
		Before

		```swift
		\(code)
		```

		After
		"""
		var compiler = EnhancedMarkdownCompiler()
		compiler.fontSize = 14

		let rendered = compiler.attributedString(from: Document(parsing: markdown))

		XCTAssertTrue(rendered.string.contains("Before\n\n\(code)"))
		XCTAssertFalse(rendered.string.contains("Before\n\n\n\(code)"))

		var sourceRanges: [NSRange] = []
		rendered.enumerateAttribute(.codeBlockSource, in: NSRange(location: 0, length: rendered.length)) { value, range, _ in
			guard let source = value as? String else { return }
			XCTAssertEqual(source, code)
			sourceRanges.append(range)
		}

		XCTAssertFalse(sourceRanges.isEmpty)
		let sourceText = sourceRanges
			.map { (rendered.string as NSString).substring(with: $0) }
			.joined()
		XCTAssertEqual(sourceText, code)
		XCTAssertFalse(sourceText.hasSuffix("\n"))

		let firstSpacerLocation = sourceRanges.map(NSMaxRange).max() ?? rendered.length
		XCTAssertLessThan(firstSpacerLocation, rendered.length)
		XCTAssertNil(rendered.attribute(.codeBlockSource, at: firstSpacerLocation, effectiveRange: nil))
	}

	func testTableRendersAsInlineTextTableWithoutRowListFallback() {
		let markdown = """
		| Name | Notes |
		| --- | --- |
		| Alpha | A long detail with [docs](docs/table.md) that should wrap inside the normal markdown text view. |
		| Beta | Another value |
		"""
		var compiler = EnhancedMarkdownCompiler()
		compiler.fontSize = 14

		let rendered = compiler.attributedString(from: Document(parsing: markdown))
		let tableBlocks = rendered.textTableBlocks()

		XCTAssertFalse(tableBlocks.isEmpty)
		XCTAssertTrue(tableBlocks.contains { $0.table.numberOfColumns == 2 })
		XCTAssertTrue(rendered.string.contains("Name"))
		XCTAssertTrue(rendered.string.contains("Notes"))
		XCTAssertTrue(rendered.string.contains("Alpha"))
		XCTAssertTrue(rendered.string.contains("A long detail"))
		XCTAssertFalse(rendered.string.contains("Row 1"))
		XCTAssertFalse(rendered.string.contains("• Name:"))
		XCTAssertFalse(rendered.string.contains("| --- |"))
		XCTAssertFalse(rendered.string.contains("| Name |"))
	}

	func testTextTablePreservesMarkdownColumnAlignment() {
		let markdown = """
		| Left | Center | Right |
		| :--- | :----: | ----: |
		| A | B | C |
		"""
		var compiler = EnhancedMarkdownCompiler()
		compiler.fontSize = 14

		let rendered = compiler.attributedString(from: Document(parsing: markdown))
		let alignments = rendered.textTableColumnAlignments(forRow: 1)

		XCTAssertEqual(alignments[0], .left)
		XCTAssertEqual(alignments[1], .center)
		XCTAssertEqual(alignments[2], .right)
	}

	func testTextTablePreservesInlineMarkdownAttributesInCells() {
		let markdown = """
		| Item |
		| --- |
		| **Bold** `code` |
		"""
		var compiler = EnhancedMarkdownCompiler()
		compiler.fontSize = 14

		let rendered = compiler.attributedString(from: Document(parsing: markdown))

		XCTAssertTrue(rendered.font(containing: "Bold")?.hasTrait(.boldFontMask) ?? false)
		XCTAssertTrue(rendered.font(containing: "code")?.fontName.lowercased().contains("mono") ?? false)
	}

	func testTextTablePreservesInlineMarkdownLinksInCells() {
		let markdown = """
		| Name | Notes |
		| --- | --- |
		| Alpha | See [docs](docs/table.md) |
		"""
		var compiler = EnhancedMarkdownCompiler()
		compiler.fontSize = 14

		let rendered = compiler.attributedString(from: Document(parsing: markdown))
		XCTAssertFalse(rendered.textTableBlocks().isEmpty)

		var rawLink: String?
		rendered.enumerateAttribute(.markdownRawLink, in: NSRange(location: 0, length: rendered.length)) { value, _, stop in
			if let value = value as? String {
				rawLink = value
				stop.pointee = true
			}
		}

		XCTAssertEqual(rawLink, "docs/table.md")
	}

	func testLargeTablesUsePlainTextFallback() {
		let body = (1...305)
			.map { "| Row \($0) | Value \($0) |" }
			.joined(separator: "\n")
		let markdown = """
		| Name | Value |
		| --- | --- |
		\(body)
		"""
		var compiler = EnhancedMarkdownCompiler()
		compiler.fontSize = 14

		let rendered = compiler.attributedString(from: Document(parsing: markdown))

		XCTAssertTrue(rendered.textTableBlocks().isEmpty)
		XCTAssertTrue(rendered.string.contains("Name  |  Value"))
		XCTAssertTrue(rendered.string.contains("Row 305  |  Value 305"))
	}
}

private extension NSFont {
	func hasTrait(_ trait: NSFontTraitMask) -> Bool {
		NSFontManager.shared.traits(of: self).contains(trait)
	}
}

private extension NSAttributedString {
	func textTableBlocks() -> [NSTextTableBlock] {
		var blocks: [NSTextTableBlock] = []
		enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: length)) { value, _, _ in
			guard let paragraphStyle = value as? NSParagraphStyle else { return }
			blocks.append(contentsOf: paragraphStyle.textBlocks.compactMap { $0 as? NSTextTableBlock })
		}
		return blocks
	}

	func textTableColumnAlignments(forRow row: Int) -> [Int: NSTextAlignment] {
		var alignments: [Int: NSTextAlignment] = [:]
		enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: length)) { value, _, _ in
			guard let paragraphStyle = value as? NSParagraphStyle else { return }
			for case let block as NSTextTableBlock in paragraphStyle.textBlocks where block.startingRow == row {
				alignments[block.startingColumn] = paragraphStyle.alignment
			}
		}
		return alignments
	}

	func font(containing substring: String) -> NSFont? {
		let range = (string as NSString).range(of: substring)
		guard range.location != NSNotFound else { return nil }
		return attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
	}
}
