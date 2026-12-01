//
//  MemoryAllocationBridgeTests.swift
//  RepoPromptTests
//
//  Null-input safety tests for C/Swift bridge helpers
//

import XCTest
@testable import RepoPrompt

final class MemoryAllocationBridgeTests: XCTestCase {

    func testNullPointerSafety() throws {
        // Test that C function calls handle null pointers gracefully
        
        // These should not crash when passed null/empty pointers
        XCTAssertEqual(repo_score_match(nil, nil, nil, nil, nil, nil, false, false, 0.85), 0)
        
        "test".withCString { testPtr in
            XCTAssertEqual(repo_score_match(testPtr, nil, testPtr, nil, testPtr, testPtr, false, false, 0.85), 0)
            XCTAssertEqual(repo_score_match(nil, testPtr, nil, testPtr, testPtr, testPtr, false, false, 0.85), 0)
        }
        
        // Wildmatch with nulls - WM_NOMATCH = 1
        XCTAssertEqual(repo_gitignore_match_anchored(nil, nil), 1)
        
        "test".withCString { testPtr in
            XCTAssertEqual(repo_gitignore_match_anchored(testPtr, nil), 1)
            XCTAssertEqual(repo_gitignore_match_anchored(nil, testPtr), 1)
        }
        
        // Parse content with null
        XCTAssertNil(repo_parse_content(nil, nil, 0, true, false))
        
        // String utilities with null
        XCTAssertNil(repo_strip_cdata(nil))
        XCTAssertNil(repo_extract_content(nil, "test", true))
    }
}