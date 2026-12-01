import XCTest
@testable import RepoPrompt

/// Extended cache tests for FileSystemService
final class FileSystemServiceCacheExtendedTests: XCTestCase {
    
    // MARK: - Test Helpers
    
    private func createTestService(
        fs: SpyFS,
        visitedPaths: Set<String> = [],
        visitedItems: [String: Bool] = [:]
    ) async throws -> FileSystemService {
        let testPath = "/cache/test"
        
        // Ensure root directory exists
        fs.addFolder("/cache")
        fs.addFolder("/cache/test")
        
        let service = try await FileSystemService(
            path: testPath,
            respectGitignore: true,
            skipSymlinks: true,
            testVisitedPaths: visitedPaths,
            testVisitedItems: visitedItems,
            testIgnoreRules: nil,
            isTestMode: true,
            fileManagerOverride: fs
        )
        
        return service
    }

	private func assertEventuallyIgnored(
		_ service: FileSystemService,
		relativePath: String,
		expected: Bool,
		timeout: TimeInterval = 0.5,
		file: StaticString = #filePath,
		line: UInt = #line
	) async {
		let deadline = Date().addingTimeInterval(timeout)
		while Date() < deadline {
			let current = await service.testIsIgnoredPrefixCheck(relativePath: relativePath)
			if current == expected {
				return
			}
			try? await Task.sleep(nanoseconds: 10_000_000)
		}
		let finalValue = await service.testIsIgnoredPrefixCheck(relativePath: relativePath)
		XCTAssertEqual(finalValue, expected, "Ignore result did not converge for \(relativePath)", file: file, line: line)
	}
    
    // MARK: - No Ignore File Cache Tests
    
    func testNoIgnoreFileCacheBehavior() async throws {
        let fs = SpyFS()
        
        // Create directories without ignore files
        for i in 0..<100 {
            fs.addFolder("/cache/test/empty\(i)")
            // No ignore files added
        }
        
        // Create one directory with ignore file
        fs.addFolder("/cache/test/with-ignore")
        fs.writeGitignore(at: "/cache/test/with-ignore", "*.log")
        
        let service = try await createTestService(fs: fs)
        
        // Access directories multiple times
        for _ in 0..<5 {
            for i in 0..<100 {
                _ = await service.testIsIgnoredPrefixCheck(relativePath: "empty\(i)/file.txt")
            }
        }
        
        // The no-ignore cache should prevent repeated directory scans
        // We can verify this by checking SpyFS enumeration count
        fs.resetSpyData()
        
        // Access again - should use cache
        for i in 0..<100 {
            _ = await service.testIsIgnoredPrefixCheck(relativePath: "empty\(i)/file.txt")
        }
        
        // Should not have enumerated any directories (all cached)
        XCTAssertEqual(fs.enumeratedDirsCount(), 0, "Should use no-ignore cache")
        
        // Precondition: ensure this path is not ignored before adding a rule
        let wasIgnored = await service.testIsIgnoredPrefixCheck(relativePath: "empty50/file.log")
        XCTAssertFalse(wasIgnored, "Precondition failed: file.log should not be ignored before adding rules")
        
        // Now add an ignore file to one of the "empty" directories
        fs.writeGitignore(at: "/cache/test/empty50", "*.log")
        
        // Simulate the ignore file creation event
        let event = (
            "/cache/test/empty50/.gitignore",
            FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated),
            FSEventStreamEventId(1)
        )
        
        _ = await service.simulateFSEvents([event])
        
        // The cache for empty50 should be invalidated and rebuilt asynchronously
        await assertEventuallyIgnored(service, relativePath: "empty50/file.log", expected: true, timeout: 1.0)
        let noIgnoreCache = await service.getNoIgnoreFileCache()
        XCTAssertFalse(noIgnoreCache.contains("empty50"), "No-ignore cache should drop the updated directory")
    }
    
    func testChildFolderInheritsParentIgnoreRulesWhenNoLocalFiles() async throws {
        let fs = SpyFS()
        fs.addFolder("/cache/test/parent")
        fs.addFolder("/cache/test/parent/child")
        
        fs.writeGitignore(at: "/cache/test/parent", "ignored.generated")
        fs.addFile("/cache/test/parent/child/ignored.generated")
        fs.addFile("/cache/test/parent/child/keep.txt")
        
        let service = try await createTestService(fs: fs)
        
        let rootURL = URL(fileURLWithPath: "/cache/test")
        let stream = await service.loadContentsInChunks(of: rootURL, chunkSize: 50)
        for try await _ in stream {
            // Drain the stream to ensure caches are populated
        }
        
        let shouldIgnore = await service.testIsIgnoredPrefixCheck(relativePath: "parent/child/ignored.generated")
        XCTAssertTrue(shouldIgnore, "Child directory should inherit parent ignore rules when it has no local ignore files")
        
        let shouldKeep = await service.testIsIgnoredPrefixCheck(relativePath: "parent/child/keep.txt")
        XCTAssertFalse(shouldKeep, "Non-matching paths should remain visible")
    }
    
    // MARK: - Ignore Cache Store Tests
    
    func testIgnoreCacheStoreWithComplexPaths() async throws {
        let fs = SpyFS()
        
        // Create a complex ignore structure
        fs.writeGitignore(at: "/cache/test", """
            # Complex patterns
            *.log
            !important.log
            /build/
            !/build/keep/
            **/temp/
            src/**/*.tmp
            """)
        
        // Create matching structure
        fs.addFolder("/cache/test/src")
        fs.addFolder("/cache/test/src/nested")
        fs.addFolder("/cache/test/build")
        fs.addFolder("/cache/test/build/keep")
        fs.addFolder("/cache/test/anywhere")
        fs.addFolder("/cache/test/anywhere/temp")
        
        let service = try await createTestService(fs: fs)
        
        // Test various paths to populate cache
        let testPaths = [
            ("debug.log", true),              // Ignored by *.log
            ("important.log", false),         // Negated by !important.log
            ("build/output", true),           // Ignored by /build/
            ("build/keep/file.txt", false),   // Negated by !/build/keep/
            ("anywhere/temp/file.txt", true), // Ignored by **/temp/
            ("src/nested/file.tmp", true),    // Ignored by src/**/*.tmp
            ("src/nested/file.txt", false)    // Not ignored
        ]
        
        // First pass - populate cache
        for (path, shouldBeIgnored) in testPaths {
            let ignored = await service.testIsIgnoredPrefixCheck(relativePath: path)
            XCTAssertEqual(ignored, shouldBeIgnored, "Path '\(path)' ignore status incorrect")
        }
        
        // Second pass - should use cache
        let cacheSnapshot1 = await service.snapshotIgnoreCache()
        
        for (path, shouldBeIgnored) in testPaths {
            let ignored = await service.testIsIgnoredPrefixCheck(relativePath: path)
            XCTAssertEqual(ignored, shouldBeIgnored, "Cached result for '\(path)' incorrect")
        }
        
        let cacheSnapshot2 = await service.snapshotIgnoreCache()
        
        // Cache should be unchanged (all hits)
        XCTAssertEqual(cacheSnapshot1.count, cacheSnapshot2.count, "Cache should not grow on hits")
    }
    
    // MARK: - Cache Invalidation Tests
    
    func testFilterHashChangedRebuildsBehavior() async throws {
        let fs = SpyFS()
        
        // Initial setup
        fs.addFolder("/cache/test/src")
        fs.writeGitignore(at: "/cache/test", "*.old")
        
        let service = try await createTestService(fs: fs)
        
        // Check initial state
        let isOldIgnored = await service.testIsIgnoredPrefixCheck(relativePath: "file.old")
        let isNewIgnored = await service.testIsIgnoredPrefixCheck(relativePath: "file.new")
        XCTAssertTrue(isOldIgnored, "Should be ignored initially")
        XCTAssertFalse(isNewIgnored, "Should not be ignored initially")
        
        // Modify ignore file
        fs.writeGitignore(at: "/cache/test", "*.new")  // Changed pattern
        
        // Simulate modification event
        let event = (
            "/cache/test/.gitignore",
            FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified),
            FSEventStreamEventId(1)
        )
        
        _ = await service.simulateFSEvents([event])
        
        // Filter hash should have triggered cache rebuild
        // Note: We can't check filterHashChanged directly as it's reset
        
        // Check new state - patterns should be updated (async rebuild)
        await assertEventuallyIgnored(service, relativePath: "file.old", expected: false)
        await assertEventuallyIgnored(service, relativePath: "file.new", expected: true)
    }

	func testIgnoreChangeAddingUnignoreInvalidatesPrefixAndRuleCaches() async throws {
		let fs = SpyFS()
		fs.addFolder("/cache/test/generated")
		fs.addFile("/cache/test/generated/keep.txt")
		fs.addFile("/cache/test/generated/drop.txt")
		fs.writeGitignore(at: "/cache/test", "generated/")

		let service = try await createTestService(fs: fs)
		let keepInitiallyIgnored = await service.testIsIgnoredPrefixCheck(relativePath: "generated/keep.txt")
		let dropInitiallyIgnored = await service.testIsIgnoredPrefixCheck(relativePath: "generated/drop.txt")
		XCTAssertTrue(keepInitiallyIgnored)
		XCTAssertTrue(dropInitiallyIgnored)

		fs.writeGitignore(at: "/cache/test", """
		generated/
		!generated/keep.txt
		""")
		let event = (
			"/cache/test/.gitignore",
			FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile),
			FSEventStreamEventId(10)
		)
		_ = await service.simulateFSEvents([event])

		await assertEventuallyIgnored(service, relativePath: "generated/keep.txt", expected: false, timeout: 2.0)
		await assertEventuallyIgnored(service, relativePath: "generated/drop.txt", expected: true, timeout: 2.0)
	}

	// MARK: - Root Ignore Change Tests

	func testRootIgnoreChangeInvalidatesDerivedRules() async throws {
		let fs = SpyFS()

		fs.addFolder("/cache/test/dirA")
		fs.addFolder("/cache/test/dirB")

		fs.writeGitignore(at: "/cache/test", "*.old")

		let service = try await createTestService(fs: fs)

		// Populate caches using the old root rules
		_ = await service.testIsIgnoredPrefixCheck(relativePath: "dirA/file.old")
		_ = await service.testIsIgnoredPrefixCheck(relativePath: "dirB/file.old")

		// Update root ignore rules
		fs.writeGitignore(at: "/cache/test", "*.new")
		let event = (
			"/cache/test/.gitignore",
			FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified),
			FSEventStreamEventId(1)
		)
		_ = await service.simulateFSEvents([event])

		// Verify derived behavior reflects new root rules
		await assertEventuallyIgnored(service, relativePath: "dirA/file.old", expected: false, timeout: 2.0)
		await assertEventuallyIgnored(service, relativePath: "dirA/file.new", expected: true, timeout: 2.0)
	}

	// MARK: - Nested Ignore Change Tests

	func testNestedIgnoreChangeInvalidatesSubtreeOnly() async throws {
		let fs = SpyFS()

		fs.addFolder("/cache/test/parent")
		fs.addFolder("/cache/test/parent/child")
		fs.addFolder("/cache/test/parent/sibling")

		fs.writeGitignore(at: "/cache/test/parent", "*.old")

		fs.writeGitignore(at: "/cache/test/parent/child", "*.child")

		let service = try await createTestService(fs: fs)

		// Prime caches
		_ = await service.testIsIgnoredPrefixCheck(relativePath: "parent/child/file.child")
		_ = await service.testIsIgnoredPrefixCheck(relativePath: "parent/child/file.old")
		_ = await service.testIsIgnoredPrefixCheck(relativePath: "parent/sibling/file.old")

		// Change child ignore rules
		fs.writeGitignore(at: "/cache/test/parent/child", "*.new")
		let event = (
			"/cache/test/parent/child/.gitignore",
			FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified),
			FSEventStreamEventId(2)
		)
		_ = await service.simulateFSEvents([event])

		// Child should reflect new rules
		await assertEventuallyIgnored(service, relativePath: "parent/child/file.child", expected: false)
		await assertEventuallyIgnored(service, relativePath: "parent/child/file.new", expected: true)

		// Sibling should still inherit parent rule
		let siblingOldIgnored = await service.testIsIgnoredPrefixCheck(relativePath: "parent/sibling/file.old")
		XCTAssertTrue(siblingOldIgnored, "Sibling should still inherit parent ignore rules")
	}
}
