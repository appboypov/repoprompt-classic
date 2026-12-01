//
//  CodeMapQueryValidationTests.swift
//  RepoPromptTests
//
//  Validates that all codemap queries compile correctly and follow formatting standards.
//  This is a fast test that catches query syntax errors without needing fixtures.
//

import XCTest
@testable import RepoPrompt

final class CodeMapQueryValidationTests: XCTestCase {

    private struct CaptureSignature: Equatable, Sendable {
        let name: String
        let location: Int
        let length: Int
    }

    // MARK: - Query Compilation Tests

    /// Validates all codemap queries compile and have no tabs
    func testAllCodeMapQueries_CompileSuccessfully() {
        CodeMapQueryValidator.validateAllQueries()
    }

    func testCachedCodeMapQueryReuse_IsSafeUnderConcurrentExecution() async throws {
        let cases: [(name: String, fileExtension: String, content: String)] = [
            (
                name: "Swift",
                fileExtension: "swift",
                content: """
                import Foundation
                public struct ConcurrentCodemapExample {
                    let value: Int
                    func doubled() -> Int { value * 2 }
                }
                """
            ),
            (
                name: "TypeScript",
                fileExtension: "ts",
                content: """
                export interface ConcurrentCodemapUser {
                    id: string
                    name: string
                }
                export class ConcurrentCodemapStore {
                    load(id: string): ConcurrentCodemapUser | undefined { return undefined }
                }
                export const makeUser = (id: string): ConcurrentCodemapUser => ({ id, name: id })
                """
            )
        ]

        for testCase in cases {
            let baseline = try Self.captureSignature(
                content: testCase.content,
                fileExtension: testCase.fileExtension
            )
            XCTAssertFalse(baseline.isEmpty, "\(testCase.name) baseline should produce captures")

            try await withThrowingTaskGroup(of: [CaptureSignature].self) { group in
                for _ in 0..<160 {
                    group.addTask {
                        try Self.captureSignature(
                            content: testCase.content,
                            fileExtension: testCase.fileExtension
                        )
                    }
                }

                for try await signature in group {
                    XCTAssertEqual(signature, baseline, "\(testCase.name) cached query reuse should be deterministic under concurrent execution")
                }
            }
        }
    }

    func testLazySwiftHighlightQueryReuse_IsSafeUnderRepeatedAndConcurrentUse() async throws {
        let content = """
        import Foundation
        public struct ConcurrentHighlightExample {
            let value: Int
            func doubled() -> Int { value * 2 }
        }
        """

        let baseline = try Self.highlightSignature(content: content, fileExtension: "swift")
        let repeated = try Self.highlightSignature(content: content, fileExtension: "swift")
        XCTAssertEqual(repeated, baseline, "Repeated Swift highlight calls should be deterministic")

        try await withThrowingTaskGroup(of: [CaptureSignature].self) { group in
            for _ in 0..<80 {
                group.addTask {
                    try Self.highlightSignature(content: content, fileExtension: "swift")
                }
            }

            for try await signature in group {
                XCTAssertEqual(signature, baseline, "Concurrent Swift highlight calls should be deterministic")
            }
        }
    }

    private static func captureSignature(content: String, fileExtension: String) throws -> [CaptureSignature] {
        try SyntaxManager.shared.codeMap(content: content, fileExtension: fileExtension)
            .map { capture in
                CaptureSignature(
                    name: capture.name,
                    location: capture.range.location,
                    length: capture.range.length
                )
            }
    }

    private static func highlightSignature(content: String, fileExtension: String) throws -> [CaptureSignature] {
        try SyntaxManager.shared.highlight(content: content, fileExtension: fileExtension)
            .map { capture in
                CaptureSignature(
                    name: capture.name,
                    location: capture.range.location,
                    length: capture.range.length
                )
            }
    }
}
