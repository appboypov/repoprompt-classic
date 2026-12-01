//
//  StringExtensionsTests.swift
//  RepoPromptTests
//
//  Created by Eric Provencher on 2024-07-25.
//

import XCTest
@testable import RepoPrompt

final class StringExtensionsTests: XCTestCase {
	
	func testIsSimilarWithThreshold() throws {
		let str1 = "   Hello "
		let str2 = "hello"
		XCTAssertTrue(str1.isSimilar(to: str2, threshold: 0.8), "Trimming & case differences should still be considered similar above threshold.")
		
		let str3 = "   Helloz "
		XCTAssertFalse(str1.isSimilar(to: str3, threshold: 0.9), "Extra difference should fail at 0.9 threshold.")
	}
	
	func testSplitIntoLines() throws {
		let sample = " line1\n  line2\n\tline3"
		let lines = sample.splitIntoLines(usesSpaces: true, indentSize: 4)
		
		XCTAssertEqual(lines.count, 3)
		XCTAssertTrue(lines[0].starts(with: "<s1>"), "line1 has 1 leading space so <s1>")
		XCTAssertTrue(lines[1].starts(with: "<s2>"), "line2 has 2 leading spaces so <s2>")
		XCTAssertTrue(lines[2].starts(with: "<s4>"), "line3 has 1 tab, which becomes 4 spaces => <s4>")
	}
	
	func testRangesOfSubstring() throws {
		let sample = "Hello Hello Hello"
		let occurrences = sample.ranges(of: "Hello")
		XCTAssertEqual(occurrences.count, 3, "Should find 3 occurrences of 'Hello'.")
	}
	
	func testIsFuzzyMatch() throws {
		// Test case-insensitive substring matching
		XCTAssertTrue("ViewController".isFuzzyMatch(to: "controller", threshold: 0.5))
		XCTAssertTrue("MainViewController".isFuzzyMatch(to: "viewcontroller", threshold: 0.5))
		
		// Test with length difference > 6
		XCTAssertFalse("abc".isFuzzyMatch(to: "abcdefghijk", threshold: 0.9))
		
		// Test with high threshold
		XCTAssertTrue("hello".isFuzzyMatch(to: "hallo", threshold: 0.5))
		XCTAssertFalse("hello".isFuzzyMatch(to: "world", threshold: 0.65))
	}

}
