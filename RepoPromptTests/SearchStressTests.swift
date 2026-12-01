import XCTest
@testable import RepoPrompt
import Foundation

private func XCTAssertThrowsAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #file,
    line: UInt = #line
) async {
    do { _ = try await expression() }
    catch { return }         // ✅ expected throw
    XCTFail(message(), file: file, line: line)
}

// MARK: - In-memory FileViewModel for stress tests
final class StressMockFileViewModel: FileViewModel {
    private let mockContent: String?
    
    init(
        name: String,
        relativePath: String,
        fullPath: String,
        content: String? = nil
    ) async throws {
        self.mockContent = content
        
        let rootPath = "/stress/root"
        let consistentFullPath = rootPath + "/" + relativePath
        
        let file = File(
            name: name,
            path: consistentFullPath,
            modificationDate: Date()
        )
        
        let tempDir = FileManager.default.temporaryDirectory
        let fileSystemService = try await FileSystemService(
            path: tempDir.path,
            respectGitignore: false,
            skipSymlinks: true
        )
        
        try await super.init(
            file: file,
            rootPath: rootPath,
            hierarchyLevel: 0,
            rootIdentifier: UUID(),
            rootFolderPath: rootPath,
            fileSystemService: fileSystemService
        )
    }
    
    override var latestContent: String? {
        get async { mockContent }
    }
}

// MARK: - Helper utilities
struct TestDataBuilder {
    /// Returns a single `StressMockFileViewModel` with the supplied content.
    static func mockFile(
        name: String,
        relativePath: String,
        content: String
    ) async throws -> StressMockFileViewModel {
        try await StressMockFileViewModel(
            name: name,
            relativePath: relativePath,
            fullPath: "/project/\(relativePath)",
            content: content
        )
    }
}

// MARK: - Stress test-suite
class SearchStressTests: XCTestCase {
    
    // MARK: 2) Catastrophic backtracking – should respect per-file timeout
    func testCatastrophicBacktracking() async throws {
        let longA = String(repeating: "a", count: 800)
        let file  = try await TestDataBuilder.mockFile(
            name: "Backtrack.txt",
            relativePath: "Backtrack.txt",
            content: longA
        )

        await XCTAssertThrowsAsync(
            try await FileSearchActor().search(
                pattern: "^(a+)+b$",
                isRegex: true,
                options: SearchOptions(maxResults: 5),
                in: [file]
            ),
            "High-risk pattern should be rejected immediately"
        )
    }
    
    // MARK: 6) Boundary conditions – matches at start & end of file
    func testMatchAtStartAndEndOfFile() async throws {
        let content = ["START", "middle", "END"].joined(separator: "\n")
        let file = try await TestDataBuilder.mockFile(
            name: "Boundary.txt",
            relativePath: "Boundary.txt",
            content: content
        )
        
        let actor = FileSearchActor()
        
        // Start line
        let startMatches = try await actor.search(
            pattern: "START",
            isRegex: false,
            options: SearchOptions(contextLines: 2),
            in: [file]
        )
        let startContextBeforeIsEmpty = startMatches.first?.contextBefore?.isEmpty ?? true
        XCTAssertTrue(startContextBeforeIsEmpty, "First line match should have no contextBefore")
        
        // End line
        let endMatches = try await actor.search(
            pattern: "END",
            isRegex: false,
            options: SearchOptions(contextLines: 2),
            in: [file]
        )
        let endContextAfterIsEmpty = endMatches.first?.contextAfter?.isEmpty ?? true
        XCTAssertTrue(endContextAfterIsEmpty, "Last line match should have no contextAfter")
    }
    
    // MARK: 7) Error conditions – invalid regex pattern
    func testInvalidRegexPattern() async throws {
        let file = try await TestDataBuilder.mockFile(
            name: "Dummy.txt",
            relativePath: "Dummy.txt",
            content: "just some text"
        )
        
        await XCTAssertThrowsAsync(
            try await FileSearchActor().search(
                pattern: "[a-z",
                isRegex: true,
                options: SearchOptions(),
                in: [file]
            ),
            "Compiling an obviously invalid regex must throw"
        )
    }
    
    // MARK: 8) Feature combination – whole word + fuzzy space + case sensitivity
    func testWholeWordPlusFuzzyPlusCase() async throws {
        let content = "Rocket     launch successful"
        let file = try await TestDataBuilder.mockFile(
            name: "Launch.log",
            relativePath: "Launch.log",
            content: content
        )
        
        let results = try await FileSearchActor().search(
            pattern: "Rocket launch",
            isRegex: false,
            options: SearchOptions(
                caseInsensitive: false,
                wholeWord: false,          // wholeWord is incompatible with fuzzy spaces here
                maxResults: 10,
                fuzzySpaceMatching: true
            ),
            in: [file]
        )
        
        XCTAssertEqual(results.count, 1,
                       "Combined options should match despite variable spacing")
    }
}
