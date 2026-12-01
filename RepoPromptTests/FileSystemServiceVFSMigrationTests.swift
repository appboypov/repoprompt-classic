import XCTest
@testable import RepoPrompt

final class FileSystemServiceVFSMigrationTests: XCTestCase {
    
    // MARK: - Test Helpers
    
    private func createTestService(
        visitedPaths: Set<String> = [],
        visitedItems: [String: Bool] = [:],
        ignorePatterns: [String] = [],
        fs: InMemoryFS? = nil
    ) async throws -> FileSystemService {
        let testPath = "/tmp/test"
        
        // Create virtual filesystem if not provided
        let virtualFS = fs ?? InMemoryFS()
        
        // Ensure test directory exists
        virtualFS.addFolder(testPath)
        
        // Create .gitignore with provided patterns
        if !ignorePatterns.isEmpty {
            virtualFS.writeGitignore(at: testPath, ignorePatterns.joined(separator: "\n"))
        }
        
        let service = try await FileSystemService(
            path: testPath,
            respectGitignore: true,
            skipSymlinks: true,
            testVisitedPaths: visitedPaths,
            testVisitedItems: visitedItems,
            testIgnoreRules: nil, // Let it load from virtual FS
            isTestMode: true,
            fileManagerOverride: virtualFS
        )
        
        return service
    }
    
    private func createFSEvent(
        path: String,
        flags: FSEventStreamEventFlags
    ) -> (absolutePath: String, flags: FSEventStreamEventFlags, eventId: FSEventStreamEventId) {
        return (absolutePath: path, flags: flags, eventId: 0)
    }
    
    // MARK: - Migrated Tests
    
    func testIgnoreFileEventsAreAlwaysProcessed() async throws {
        // Setup: .gitignore file in an ignored directory
        let ignoreFile = "build/.gitignore"
        let fs = InMemoryFS()

        // Create structure and add the gitignore file to filesystem
        fs.addFolder("/tmp/test/build")
        fs.addFile("/tmp/test/build/.gitignore")  // File must exist when event fires

        let service = try await createTestService(
            visitedPaths: [],
            visitedItems: [:],
            ignorePatterns: ["build/"],
            fs: fs
        )

        // Create event for .gitignore in ignored directory
        let event = createFSEvent(
            path: "/tmp/test/\(ignoreFile)",
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)
        )

        // Process the event
        let deltas = await service.simulateFSEvents([event])

        // Verify: Ignore files are control metadata - they update caches/filters
        // but do not emit FileSystemDelta entries, even in ignored directories.
        XCTAssertTrue(deltas.isEmpty, "Ignore files are control metadata and should not emit deltas")

        // The event IS processed (triggers parent folder scan), just doesn't produce visible deltas
        let processedFolders = await service.getProcessedFolders()
        XCTAssertTrue(processedFolders.contains("build"), "Ignore file event should trigger parent folder processing")
    }
    
    func testIgnoreRuleTransitions() async throws {
        let fs = InMemoryFS()
        
        // Initial setup without ignore rules
        fs.addFolder("/tmp/test/temp")
        fs.addFile("/tmp/test/temp/file.txt")
        
        var service = try await createTestService(
            visitedPaths: [],
            visitedItems: [:],
            ignorePatterns: [],
            fs: fs
        )
        
        // First event - should be processed (no ignore rules)
        let event1 = createFSEvent(
            path: "/tmp/test/temp/file.txt",
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        )
        
        let deltas1 = await service.simulateFSEvents([event1])
        XCTAssertFalse(deltas1.isEmpty, "Without ignore rules, file should be processed")
        
        // Now add ignore rule
        fs.writeGitignore(at: "/tmp/test", "temp/")
        
        // Recreate service to pick up new ignore rules
        service = try await createTestService(
            visitedPaths: Set(await service.getTrackedPaths()),
            visitedItems: await service.getTestState().visitedItems,
            fs: fs
        )
        
        // Trigger ignore file change event
        let ignoreChangeEvent = createFSEvent(
            path: "/tmp/test/.gitignore",
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        )
        _ = await service.simulateFSEvents([ignoreChangeEvent])
        
        // Second event - new file in now-ignored directory
        let event2 = createFSEvent(
            path: "/tmp/test/temp/newfile.txt",
            flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)
        )
        
        let deltas2 = await service.simulateFSEvents([event2])
        XCTAssertTrue(deltas2.isEmpty, "With new ignore rules, new files in temp/ should be filtered")
    }
}