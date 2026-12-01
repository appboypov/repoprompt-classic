//
//  SecurityObfuscationTests.swift
//  RepoPromptTests
//
//  Tests for XOR-obfuscated string decoding used in security-sensitive code.
//

import XCTest
@testable import RepoPrompt

final class SecurityObfuscationTests: XCTestCase {

	func testDecodeRoundTrip() {
		let original = "test_string_123"
		let encoded = original.utf8.map { $0 ^ SecurityObfuscation.key }
		let decoded = SecurityObfuscation.decode(encoded)
		XCTAssertEqual(decoded, original)
	}
}
