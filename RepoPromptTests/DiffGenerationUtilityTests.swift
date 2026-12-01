//
//  DiffGenerationUtilityTests.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-06-30.
//


import XCTest
@testable import RepoPrompt   // adjust to your module name

final class DiffGenerationUtilityTests: XCTestCase {

    // Helpers -------------------------------------------------------------
    private func ld(_ s: String) -> DiffGenerationUtility.LineData {
        DiffGenerationUtility.processLine(s)
    }

    private func fastMatch(selector: [String], file: [String]) throws -> Int? {
        let selData   = selector.map { ld($0) }
        let fileData  = file.map { ld($0) }
        let indexMap  = DiffGenerationUtility.buildLineIndexMapHigh(content: fileData)
        return try DiffGenerationUtility
            .matchSelectorFast(selector: selData,
                               content:  fileData,
                               lineIndex: indexMap)
    }

    // 1) Exact 1‑line selector -------------------------------------------------
    func testOneLineExact() throws {
        let file = ["let a = 1", "let b = 2"]
        let sel  = ["let a = 1"]
        XCTAssertEqual(try fastMatch(selector: sel, file: file), 0)
    }

    // 2) One‑line with trailing ‘=’ divergence ---------------------------------
    func testOneLineTrailingTokenMismatch() throws {
        let file = ["update shared msg model =", "next"]
        let sel  = ["update shared msg model"]      // selector lacks '='
        XCTAssertEqual(try fastMatch(selector: sel, file: file), 0)
    }

    // 3) Two‑line head run with minor typo (fuzzy anchor) ---------------------
    func testTwoLineMinorTypo() throws {
        let file = ["Logout ->", "( model, Cmd.none )"]
        let sel  = ["Loguot ->", "( model, Cmd.none )"] // small typo
        XCTAssertEqual(try fastMatch(selector: sel, file: file), 0)
    }

    // 4) Two‑line LARGE typo (should fail) ------------------------------------
    func testTwoLineBigTypoFails() throws {
        let file = ["Logout ->", "( model, Cmd.none )"]
        let sel  = ["SomethingElse", "( model, Cmd.none )"]
        XCTAssertNil(try fastMatch(selector: sel, file: file))
    }

    // 5) Long selector – head+tail perfect, middle changed --------------------
    func testLongSelectorBoxing() throws {
        let head = ["func foo()", "{"]
        let mid  = (0..<10).map { "    body \($0)" }   // changed later
        let tail = ["}", "// end"]
        let file = head + mid + tail

        var sel  = head + mid + tail
        sel[6]   = "    body CHANGED"
        XCTAssertEqual(try fastMatch(selector: sel, file: file), 0)
    }

    // 6) Long selector – tail mismatch (should fail) --------------------------
    func testLongSelectorTailMismatch() throws {
        let head = ["func foo()", "{"]
        let mid  = (0..<10).map { "    body \($0)" }
        let tail = ["}", "// end"]
        let file = head + mid + tail

        let sel  = head + mid + ["// ENDD"]       // tail differs
        XCTAssertNil(try fastMatch(selector: sel, file: file))
    }

    // 7) Loose‑key map lookup success ----------------------------------------
    func testLooseKeyLookup() throws {
        let file = ["handleKeyPress : Model -> Int -> Msg"]
        let sel  = ["handlekeypress:model->int->msg"]  // punctuation stripped
        XCTAssertEqual(try fastMatch(selector: sel, file: file), 0)
    }

    // 10) processLine trailing token stripping generic -----------------------
    func testTokenStrippingGeneric() {
        let tokens = ["=", ":", "->", "=>", ":="]
        for tok in tokens {
            let line  = "foo bar \(tok)"
            let data  = ld(line)
            XCTAssertFalse(data.cleaned.hasSuffix(tok),
                           "Trailing token \(tok) was not stripped")
        }
    }
	
	/// Helper: makes a long (> 1000 char) deterministic line
	private func longLine(prefix: String, length: Int = 2000) -> String {
		let filler = (0..<(length - prefix.count)).map { _ in "x" }.joined()
		return prefix + filler
	}
	
	/// Ensures that `processLine` never returns a key longer than 150 chars,
	/// no matter how large the source line is.
	func testProcessLineTruncatesTo150() {
		let veryLong = longLine(prefix: "func foo() = ")
		let data     = DiffGenerationUtility.processLine(veryLong, precision: .high)
		XCTAssertLessThanOrEqual(data.removedTagsHigh.count, 150,
									"removedTagsHigh should be truncated to ≤ 150 chars")
		XCTAssertLessThanOrEqual(data.cleaned.count, 150,
									"cleaned should be truncated to ≤ 150 chars")
	}

	// Test that search blocks with escaped leading tabs now match correctly
	func testSearchBlockLeadingEscapedTabMatches() async throws {
		// File content (encoded, space-based)
		let file = [
			"<s0>func f() {",
			"<s4>print(\"Hello\")",
			"<s0>}"
		]
		// Search block with a leading \t escape *after* the tag
		let search = [
			"<s4>\\tprint(\"Hello\")"
		]
		let replacement = [
			"<s4>print(\"World\")"
		]

		let chunks = try await DiffGenerationUtility.generateDiffWithSearchBlock(
			fileContent: file,
			searchBlock: search,
			newContent: replacement,
			diffPrecision: .high,
			lineIndexMap: nil,
			searchStartLine: 0,
			mcpAmbiguityCheck: true,
			replaceAll: false
		)

		XCTAssertFalse(chunks.isEmpty, "Escaped leading \\t in search should not prevent a match.")
		
		// Verify the replacement was actually made
		if !chunks.isEmpty {
			let firstChunk = chunks[0]
			
			// Check that we have both removals and additions in the diff
			let removals = firstChunk.lines.filter { $0.type == .removal }
			let additions = firstChunk.lines.filter { $0.type == .addition }
			
			XCTAssertTrue(removals.count > 0, "Should have removed lines")
			XCTAssertTrue(additions.count > 0, "Should have added lines")
			
			// The additions should contain "World"
			let addedContent = additions.map { $0.content }.joined()
			XCTAssertTrue(addedContent.contains("World"), "Replacement should contain 'World'")
		}
	}

	func testRewriteFromEmptyFileProducesAdditions() {
		let empty: [String] = []
		let new   = ["<s0>line1", "<s0>line2", "<s0>line3"]

		let chunks = DiffGenerationUtility.generateRewriteDiff(fileContent: empty, newContent: new)
		XCTAssertEqual(chunks.count, 1, "Expected a single chunk for full rewrite from empty")

		let first = chunks[0]
		XCTAssertEqual(first.startLine, 0, "Rewrite from empty should start at 0")
		let adds = first.lines.filter { $0.type == .addition }.count
		let rems = first.lines.filter { $0.type == .removal }.count
		let ctx  = first.lines.filter { $0.type == .context }.count
		XCTAssertEqual(adds, new.count, "All new lines should be additions")
		XCTAssertEqual(rems, 0, "No removals expected when original is empty")
		XCTAssertEqual(ctx,  0, "No context expected when original is empty")
	}

	func testBatchRewriteOnEmptyFileApplies() async throws {
		let original: [String] = []
		let edits: [Edit] = [
			Edit(search: [], content: ["<s0>hello", "<s0>world"]) // empty search ⇒ full-file rewrite
		]
		let (chunks, outcomes, _) = try await DiffBatchGenerator.generate(
			originalLines   : original,
			edits           : edits,
			precision       : .high,
			mcpAmbiguityCheck: false
		)

		XCTAssertEqual(outcomes.count, 1)
		XCTAssertEqual(outcomes[0].status, "success", "Rewrite edit should succeed on empty file")
		XCTAssertFalse(chunks.isEmpty, "Should produce diff chunks for rewrite")

		let first = chunks[0]
		let adds = first.lines.filter { $0.type == .addition }.count
		XCTAssertGreaterThan(adds, 0, "Rewrite should yield addition lines on empty original")
	}

}
