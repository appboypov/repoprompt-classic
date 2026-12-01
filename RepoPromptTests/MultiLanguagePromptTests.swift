//
//  MultiLanguagePromptTests.swift
//  RepoPromptTests
//
//  Created by Assistant on 2025-01-14.
//

import XCTest
@testable import RepoPrompt

class MultiLanguagePromptTests: XCTestCase {
	
	func testScopeBasedParsing() {
		// Test Swift scope parsing
		let swiftContent = """
		// REPOMARK:SCOPE: 1 - First test function
		func test() {
			print("Hello")
		}
		
		// ... existing code ...
		
		// REPOMARK:SCOPE: 2 - Second test function
		func test2() {
			print("World")
		}
		"""
		
		let swiftScopes = DiffParserUtils.parseScopeBasedDelegateEdit(swiftContent, language: "swift")
		
		// Add safety checks
		if swiftScopes.isEmpty {
			XCTFail("Swift scope parsing returned empty array")
			return
		}
		
		XCTAssertEqual(swiftScopes.count, 2, "Expected 2 Swift scopes but got \(swiftScopes.count)")
		
		if swiftScopes.count >= 1 {
			XCTAssertEqual(swiftScopes[0].scopeNumber, 1)
			XCTAssertTrue(swiftScopes[0].content.contains("func test()"))
		}
		
		if swiftScopes.count >= 2 {
			XCTAssertEqual(swiftScopes[1].scopeNumber, 2)
			XCTAssertTrue(swiftScopes[1].content.contains("func test2()"))
		}
		
		// Test Python scope parsing
		let pythonContent = """
		# REPOMARK:SCOPE: 1 - First Python function
		def test():
			print("Hello")
		
		# ... existing code ...
		
		# REPOMARK:SCOPE: 2 - Second Python function
		def test2():
			print("World")
		"""
		
		let pythonScopes = DiffParserUtils.parseScopeBasedDelegateEdit(pythonContent, language: "python")
		
		// Add safety checks for Python
		if pythonScopes.isEmpty {
			XCTFail("Python scope parsing returned empty array")
			return
		}
		
		XCTAssertEqual(pythonScopes.count, 2, "Expected 2 Python scopes but got \(pythonScopes.count)")
		
		if pythonScopes.count >= 1 {
			XCTAssertEqual(pythonScopes[0].scopeNumber, 1)
			XCTAssertTrue(pythonScopes[0].content.contains("def test():"))
		}
		
		if pythonScopes.count >= 2 {
			XCTAssertEqual(pythonScopes[1].scopeNumber, 2)
			XCTAssertTrue(pythonScopes[1].content.contains("def test2():"))
		}
	}
}
