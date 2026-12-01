//
//  CodeMapFixtureLoopTests.swift
//  RepoPromptTests
//
//  Automated test loop that discovers and validates all codemap fixtures.
//  Runs the full pipeline (SyntaxManager → CodeMapGenerator → FileAPI) for each fixture
//  and compares against golden files.
//

import XCTest
@testable import RepoPrompt

final class CodeMapFixtureLoopTests: XCTestCase {
    
    // MARK: - Path Resolution
    
    /// Root of the test fixtures directory
    private var fixturesRoot: URL {
        let testsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CodeMap/
        return testsDir.appendingPathComponent("Fixtures", isDirectory: true)
    }
    
    /// Root of the golden files directory
    private var goldensRoot: URL {
        let testsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CodeMap/
        return testsDir.appendingPathComponent("Goldens", isDirectory: true)
    }
    
    // MARK: - Main Test Loop
    
    /// Discovers all fixtures and runs them through the codemap pipeline.
    /// Each fixture is validated for structural invariants and compared against its golden file.
    func testCodeMapFixtures_GoldenAndValidation() throws {
        let fixtures = try CodeMapFixtureRunner.discoverFixtures(fixturesRoot: fixturesRoot)
        
        XCTAssertFalse(fixtures.isEmpty, "No fixtures found in \(fixturesRoot.path)")
        
        print("🧪 Running codemap tests for \(fixtures.count) fixtures...")
        
        var passedCount = 0
        var failedFixtures: [String] = []
        
        for fixture in fixtures {
            XCTContext.runActivity(named: "Fixture: \(fixture.relativePath)") { _ in
                do {
                    try CodeMapFixtureRunner.runFixture(
                        fixture,
                        goldensRoot: goldensRoot
                    )
                    passedCount += 1
                } catch {
                    failedFixtures.append(fixture.relativePath)
                    XCTFail("[\(fixture.relativePath)] Pipeline error: \(error)")
                }
            }
        }
        
        print("✅ Passed: \(passedCount)/\(fixtures.count)")
        if !failedFixtures.isEmpty {
            print("❌ Failed: \(failedFixtures.joined(separator: ", "))")
        }
    }
}
