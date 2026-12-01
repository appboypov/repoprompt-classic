import XCTest
@testable import RepoPrompt

final class CodeScanActorLifecycleTests: XCTestCase {
	private typealias ScanState = (
		acceptedAPIFileIDCount: Int,
		latestFileModDateCount: Int,
		trackedRoots: [String: Int],
		queueCount: Int,
		activeScanCount: Int,
		outstandingScanCount: Int
	)

	private func makeRequest(
		fileID: UUID = UUID(),
		rootFolderPath: String,
		relativePath: String,
		content: String = "struct Sample { func run() {} }\n",
		modificationDate: Date = Date()
	) -> CodeScanActor.ScanRequest {
		CodeScanActor.ScanRequest(
			fileID: fileID,
			modificationDate: modificationDate,
			content: content,
			fileExtension: "swift",
			relativePath: relativePath,
			fullPath: "\(rootFolderPath)/\(relativePath)",
			rootFolderPath: rootFolderPath
		)
	}

	private func waitForState(
		of actor: CodeScanActor,
		timeout: TimeInterval = 5,
		file: StaticString = #filePath,
		line: UInt = #line,
		until predicate: @escaping (ScanState) -> Bool
	) async -> ScanState {
		let deadline = Date().addingTimeInterval(timeout)
		while Date() < deadline {
			let state = await actor.scanStateForTesting()
			if predicate(state) {
				return state
			}
			try? await Task.sleep(nanoseconds: 50_000_000)
		}

		let finalState = await actor.scanStateForTesting()
		XCTFail("Timed out waiting for CodeScanActor state: \(finalState)", file: file, line: line)
		return finalState
	}

	private func waitForResultContinuation(
		of actor: CodeScanActor,
		minimumCount: Int = 1,
		timeout: TimeInterval = 2,
		file: StaticString = #filePath,
		line: UInt = #line
	) async {
		let deadline = Date().addingTimeInterval(timeout)
		while Date() < deadline {
			if await actor.resultContinuationCountForTesting() >= minimumCount {
				return
			}
			try? await Task.sleep(nanoseconds: 10_000_000)
		}
		let finalCount = await actor.resultContinuationCountForTesting()
		XCTFail("Timed out waiting for result continuation; count=\(finalCount)", file: file, line: line)
	}

	private func collectScanResults(
		from stream: AsyncStream<[CodeScanActor.ScanResult]>,
		expectedCount: Int,
		timeout: TimeInterval = 5,
		file: StaticString = #filePath,
		line: UInt = #line
	) async -> [CodeScanActor.ScanResult] {
		await withTaskGroup(of: [CodeScanActor.ScanResult]?.self) { group in
			group.addTask {
				var iterator = stream.makeAsyncIterator()
				var results: [CodeScanActor.ScanResult] = []
				while results.count < expectedCount {
					guard let batch = await iterator.next() else { break }
					results.append(contentsOf: batch)
				}
				return results
			}
			group.addTask {
				try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
				return nil
			}

			guard let first = await group.next() else {
				XCTFail("Timed out waiting for \(expectedCount) scan results", file: file, line: line)
				return []
			}
			group.cancelAll()

			guard let results = first else {
				XCTFail("Timed out waiting for \(expectedCount) scan results", file: file, line: line)
				return []
			}
			if results.count < expectedCount {
				XCTFail("Expected \(expectedCount) scan results, got \(results.count)", file: file, line: line)
			}
			return results
		}
	}

	private func makeCacheEntry(
		rootFolderPath: String,
		relativePath: String,
		content: String,
		modificationDate: Date,
		typeName: String
	) -> CodeMapCacheFileEntry {
		let fullPath = "\(rootFolderPath)/\(relativePath)"
		let cachedAPI = FileAPI(
			filePath: fullPath,
			imports: [],
			classes: [ClassInfo(name: typeName, methods: [], properties: [])],
			functions: [],
			enums: [],
			globalVars: [],
			macros: [],
			referencedTypes: []
		)
		return CodeMapCacheFileEntry(
			modificationDate: modificationDate,
			contentFingerprint: CodeMapContentFingerprint(content: content),
			fileAPI: cachedAPI
		)
	}

	func testCancelAndUnloadScansRemovesTrackedEntriesForRoot() async {
		let actor = CodeScanActor()
		let root = "/tmp/rootA"
		let canonicalRoot = (root as NSString).standardizingPath

		await actor.requestScans([
			makeRequest(rootFolderPath: root, relativePath: "A.swift"),
			makeRequest(rootFolderPath: root, relativePath: "B.swift")
		])

		let loadedState = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 2 && state.outstandingScanCount == 0
		}
		XCTAssertEqual(loadedState.trackedRoots[canonicalRoot], 2)

		await actor.cancelAndUnloadScans(forRootFolder: root)

		let unloadedState = await actor.scanStateForTesting()
		XCTAssertEqual(unloadedState.acceptedAPIFileIDCount, 0)
		XCTAssertEqual(unloadedState.latestFileModDateCount, 0)
		XCTAssertNil(unloadedState.trackedRoots[canonicalRoot])
	}

	func testCancelAndUnloadScansForRootFoldersPreservesOtherRoots() async {
		let actor = CodeScanActor()
		let rootA = "/tmp/rootA"
		let rootB = "/tmp/rootB"
		let canonicalRootA = (rootA as NSString).standardizingPath
		let canonicalRootB = (rootB as NSString).standardizingPath

		await actor.requestScans([
			makeRequest(rootFolderPath: rootA, relativePath: "A.swift"),
			makeRequest(rootFolderPath: rootB, relativePath: "B.swift")
		])

		let loadedState = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 2 && state.outstandingScanCount == 0
		}
		XCTAssertEqual(loadedState.trackedRoots[canonicalRootA], 1)
		XCTAssertEqual(loadedState.trackedRoots[canonicalRootB], 1)

		await actor.cancelAndUnloadScans(forRootFolders: [rootA])

		let remainingState = await actor.scanStateForTesting()
		XCTAssertEqual(remainingState.acceptedAPIFileIDCount, 1)
		XCTAssertEqual(remainingState.latestFileModDateCount, 1)
		XCTAssertNil(remainingState.trackedRoots[canonicalRootA])
		XCTAssertEqual(remainingState.trackedRoots[canonicalRootB], 1)
	}

	func testCancelAndUnloadScansDropsBufferedResultsForUnloadedRoots() async {
		let actor = CodeScanActor()
		let rootA = "/tmp/rootA"
		let rootB = "/tmp/rootB"

		await actor.appendBufferedResultForTesting(
			makeRequest(rootFolderPath: rootA, relativePath: "A.swift"),
			fileAPI: nil
		)
		let initialSingleRootBufferedCount = await actor.resultBatchBufferCountForTesting()
		XCTAssertEqual(initialSingleRootBufferedCount, 1)

		await actor.cancelAndUnloadScans(forRootFolder: rootA)
		let afterSingleUnloadCount = await actor.resultBatchBufferCountForTesting()
		XCTAssertEqual(afterSingleUnloadCount, 0)

		await actor.appendBufferedResultForTesting(
			makeRequest(rootFolderPath: rootA, relativePath: "A.swift"),
			fileAPI: nil
		)
		await actor.appendBufferedResultForTesting(
			makeRequest(rootFolderPath: rootB, relativePath: "B.swift"),
			fileAPI: nil
		)
		let initialMultiRootBufferedCount = await actor.resultBatchBufferCountForTesting()
		XCTAssertEqual(initialMultiRootBufferedCount, 2)

		await actor.cancelAndUnloadScans(forRootFolders: [rootA, rootB])
		let afterMultiUnloadCount = await actor.resultBatchBufferCountForTesting()
		XCTAssertEqual(afterMultiUnloadCount, 0)
	}

	func testConcurrentScansCompleteThroughTreeSitterLimiter() async {
		let actor = CodeScanActor(maxConcurrentScans: 6)
		let root = FileManager.default.temporaryDirectory
			.appendingPathComponent("CodeScanActorLimiterTests-\(UUID().uuidString)", isDirectory: true)
			.path
		await actor.clearAllCaches(rootFolders: [root])

		let requests = (0..<12).map { index in
			makeRequest(
				fileID: UUID(),
				rootFolderPath: root,
				relativePath: "Concurrent\(index).swift",
				content: """
				final class ConcurrentType\(index) {
					func run\(index)() -> Int { \(index) }
				}
				""",
				modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(index))
			)
		}

		let stream = actor.subscribeToScanResults()
		await waitForResultContinuation(of: actor)
		await actor.requestScans(requests)

		_ = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == requests.count &&
				state.outstandingScanCount == 0 &&
				state.activeScanCount == 0
		}
		let maxObservedTreeSitterPermits = await actor.treeSitterParseLimiterMaxObservedPermitsForTesting()
		XCTAssertEqual(maxObservedTreeSitterPermits, 1)

		let results = await collectScanResults(from: stream, expectedCount: requests.count)
		let resultsByFileID = Dictionary(uniqueKeysWithValues: results.map { ($0.fileID, $0) })
		for request in requests {
			let apiDescription = resultsByFileID[request.fileID]?.fileAPI?.getFullAPIDescription() ?? ""
			XCTAssertTrue(apiDescription.contains((request.relativePath as NSString).deletingPathExtension.replacingOccurrences(of: "Concurrent", with: "ConcurrentType")))
		}

		await actor.clearAllCaches(rootFolders: [root])
	}

	func testDiskCacheContentFingerprintRegeneratesWhenMTimeIsBackdatedAndRootPathReused() async {
		let actor = CodeScanActor(maxConcurrentScans: 1)
		let root = FileManager.default.temporaryDirectory
			.appendingPathComponent("CodeScanActorLifecycleTests-\(UUID().uuidString)", isDirectory: true)
			.path
		let relativePath = "A.swift"
		let originalModDate = Date(timeIntervalSince1970: 1_700_000_000)
		let oldContent = """
		final class OldType {
			func oldMethod() {}
		}
		"""
		let newContent = """
		final class NewType {
			func newMethod() {}
		}
		"""

		await actor.clearAllCaches(rootFolders: [root])

		let oldID = UUID()
		let oldStream = actor.subscribeToScanResults()
		await waitForResultContinuation(of: actor)
		let oldRequest = makeRequest(
			fileID: oldID,
			rootFolderPath: root,
			relativePath: relativePath,
			content: oldContent,
			modificationDate: originalModDate
		)
		await actor.requestScans([oldRequest])

		_ = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 1 && state.outstandingScanCount == 0 && state.activeScanCount == 0
		}
		let oldResults = await collectScanResults(from: oldStream, expectedCount: 1)
		XCTAssertTrue(oldResults.first?.fileAPI?.getFullAPIDescription().contains("OldType") == true)

		await actor.cancelAndUnloadScans(forRootFolder: root)

		let newID = UUID()
		let previousContinuationCount = await actor.resultContinuationCountForTesting()
		let newStream = actor.subscribeToScanResults()
		await waitForResultContinuation(of: actor, minimumCount: previousContinuationCount + 1)
		_ = oldStream // Keep the first stream alive until the second continuation has registered.
		let newRequest = makeRequest(
			fileID: newID,
			rootFolderPath: root,
			relativePath: relativePath,
			content: newContent,
			modificationDate: originalModDate.addingTimeInterval(-60)
		)
		await actor.requestScans([newRequest])

		_ = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 1 && state.outstandingScanCount == 0 && state.activeScanCount == 0
		}
		let newResults = await collectScanResults(from: newStream, expectedCount: 1)
		let newDescription = newResults.first?.fileAPI?.getFullAPIDescription() ?? ""
		XCTAssertFalse(newDescription.contains("OldType"))
		XCTAssertTrue(newDescription.contains("NewType"))

		await actor.clearAllCaches(rootFolders: [root])
	}

	func testCleanRootCacheEvictedAfterFlushAndCachedAPIReloadsFromDisk() async {
		let actor = CodeScanActor(maxConcurrentScans: 1)
		let root = FileManager.default.temporaryDirectory
			.appendingPathComponent("CodeScanActorRootCacheEvictionTests-\(UUID().uuidString)", isDirectory: true)
			.path
		let relativePath = "Cached.swift"
		let fullPath = "\(root)/\(relativePath)"
		let modDate = Date(timeIntervalSince1970: 1_700_000_000)
		let content = """
		final class CachedType {
			func cachedMethod() {}
		}
		"""
		let cachedAPI = FileAPI(
			filePath: fullPath,
			imports: [],
			classes: [ClassInfo(name: "CachedType", methods: [], properties: [])],
			functions: [],
			enums: [],
			globalVars: [],
			macros: [],
			referencedTypes: []
		)
		let cacheEntry = CodeMapCacheFileEntry(
			modificationDate: modDate,
			contentFingerprint: CodeMapContentFingerprint(content: content),
			fileAPI: cachedAPI
		)

		await actor.clearAllCaches(rootFolders: [root])
		await actor.installCacheEntryForTesting(
			rootFolderPath: root,
			relativePath: relativePath,
			entry: cacheEntry
		)

		let dirtyCounters = await actor.codemapMemoryCounters()
		XCTAssertEqual(dirtyCounters.rootCacheFileEntryCount, 1)
		XCTAssertEqual(dirtyCounters.dirtyRootCount, 1)

		await actor.flushCachesForTesting()

		let flushedCounters = await actor.codemapMemoryCounters()
		XCTAssertEqual(flushedCounters.rootCacheFileEntryCount, 0)
		XCTAssertEqual(flushedCounters.rootCacheRootCount, 0)
		XCTAssertEqual(flushedCounters.dirtyRootCount, 0)

		let fileID = UUID()
		let stream = actor.subscribeToScanResults()
		await waitForResultContinuation(of: actor)
		let request = makeRequest(
			fileID: fileID,
			rootFolderPath: root,
			relativePath: relativePath,
			content: content,
			modificationDate: modDate
		)
		await actor.requestScans([request])

		_ = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 1 && state.outstandingScanCount == 0 && state.activeScanCount == 0
		}
		let results = await collectScanResults(from: stream, expectedCount: 1)
		let reloadedAPI = results.first?.fileAPI
		XCTAssertEqual(StandardizedPath.absolute(reloadedAPI?.filePath ?? ""), StandardizedPath.absolute(fullPath))
		XCTAssertTrue(reloadedAPI?.getFullAPIDescription().contains("CachedType") == true)

		let finalCounters = await actor.codemapMemoryCounters()
		XCTAssertEqual(finalCounters.rootCacheFileEntryCount, 0)
		XCTAssertEqual(finalCounters.dirtyRootCount, 0)

		await actor.clearAllCaches(rootFolders: [root])
	}

	func testInitialRootLoadCacheHitDoesNotDirtyOrSaveCleanRootCache() async {
		let actor = CodeScanActor(maxConcurrentScans: 1)
		let root = FileManager.default.temporaryDirectory
			.appendingPathComponent("CodeScanActorInitialRootCleanHitTests-\(UUID().uuidString)", isDirectory: true)
			.path
		let relativePath = "Sources/Cached.swift"
		let modDate = Date(timeIntervalSince1970: 1_700_000_000)
		let content = """
		final class CachedType {
			func cachedMethod() {}
		}
		"""

		await actor.clearAllCaches(rootFolders: [root])
		await actor.installCacheEntryForTesting(
			rootFolderPath: root,
			relativePath: relativePath,
			entry: makeCacheEntry(
				rootFolderPath: root,
				relativePath: relativePath,
				content: content,
				modificationDate: modDate,
				typeName: "CachedType"
			)
		)
		await actor.flushCachesForTesting()
		await actor.cancelAndUnloadScans(forRootFolder: root)
		await actor.resetRootCacheDiskLoadCountersForTesting()
		await actor.resetRootCacheDiskSaveCountersForTesting()

		let stream = actor.subscribeToScanResults()
		await waitForResultContinuation(of: actor)
		let request = makeRequest(
			rootFolderPath: root,
			relativePath: relativePath,
			content: content,
			modificationDate: modDate
		)
		await actor.requestScans([request], purpose: .initialRootLoad, rootFolderPaths: [root])

		_ = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 1 && state.outstandingScanCount == 0 && state.activeScanCount == 0
		}
		let results = await collectScanResults(from: stream, expectedCount: 1)
		XCTAssertTrue(results.first?.fileAPI?.getFullAPIDescription().contains("CachedType") == true)

		let loadCounters = await actor.rootCacheDiskLoadCountersForTesting()
		let saveCounters = await actor.rootCacheDiskSaveCountersForTesting()
		let memoryCounters = await actor.codemapMemoryCounters()
		XCTAssertEqual(loadCounters.count, 1)
		XCTAssertEqual(saveCounters.count, 0)
		XCTAssertEqual(memoryCounters.dirtyRootCount, 0)

		let diskCache = await CodeMapCacheManager().loadRootFolderCacheAsync(rootFolderPath: root)
		XCTAssertEqual(diskCache?.files.count, 1)
		XCTAssertNotNil(diskCache?.files[relativePath])

		await actor.clearAllCaches(rootFolders: [root])
	}

	func testInitialRootLoadPrunesRemovedCacheEntriesAndSavesOnlyWhenNeeded() async {
		let actor = CodeScanActor(maxConcurrentScans: 1)
		let root = FileManager.default.temporaryDirectory
			.appendingPathComponent("CodeScanActorInitialRootPruneTests-\(UUID().uuidString)", isDirectory: true)
			.path
		let keptRelativePath = "Sources/Kept.swift"
		let removedRelativePath = "Sources/Removed.swift"
		let modDate = Date(timeIntervalSince1970: 1_700_000_000)
		let keptContent = """
		final class KeptType {
			func keptMethod() {}
		}
		"""
		let removedContent = """
		final class RemovedType {
			func removedMethod() {}
		}
		"""

		await actor.clearAllCaches(rootFolders: [root])
		await actor.installCacheEntryForTesting(
			rootFolderPath: root,
			relativePath: keptRelativePath,
			entry: makeCacheEntry(
				rootFolderPath: root,
				relativePath: keptRelativePath,
				content: keptContent,
				modificationDate: modDate,
				typeName: "KeptType"
			)
		)
		await actor.installCacheEntryForTesting(
			rootFolderPath: root,
			relativePath: removedRelativePath,
			entry: makeCacheEntry(
				rootFolderPath: root,
				relativePath: removedRelativePath,
				content: removedContent,
				modificationDate: modDate,
				typeName: "RemovedType"
			)
		)
		await actor.flushCachesForTesting()
		await actor.cancelAndUnloadScans(forRootFolder: root)
		await actor.resetRootCacheDiskSaveCountersForTesting()

		let stream = actor.subscribeToScanResults()
		await waitForResultContinuation(of: actor)
		let keptRequest = makeRequest(
			rootFolderPath: root,
			relativePath: keptRelativePath,
			content: keptContent,
			modificationDate: modDate
		)
		await actor.requestScans([keptRequest], purpose: .initialRootLoad, rootFolderPaths: [root])

		_ = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 1 && state.outstandingScanCount == 0 && state.activeScanCount == 0
		}
		let results = await collectScanResults(from: stream, expectedCount: 1)
		XCTAssertTrue(results.first?.fileAPI?.getFullAPIDescription().contains("KeptType") == true)

		var saveCounters = await actor.rootCacheDiskSaveCountersForTesting()
		XCTAssertEqual(saveCounters.count, 1)
		XCTAssertEqual(saveCounters.savedFileEntryCount, 1)

		var diskCache = await CodeMapCacheManager().loadRootFolderCacheAsync(rootFolderPath: root)
		XCTAssertEqual(Set(diskCache?.files.keys.map { $0 } ?? []), [keptRelativePath])

		await actor.cancelAndUnloadScans(forRootFolder: root)
		await actor.resetRootCacheDiskSaveCountersForTesting()

		let secondStream = actor.subscribeToScanResults()
		await waitForResultContinuation(of: actor, minimumCount: 2)
		let secondRequest = makeRequest(
			rootFolderPath: root,
			relativePath: keptRelativePath,
			content: keptContent,
			modificationDate: modDate
		)
		await actor.requestScans([secondRequest], purpose: .initialRootLoad, rootFolderPaths: [root])

		_ = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 1 && state.outstandingScanCount == 0 && state.activeScanCount == 0
		}
		_ = await collectScanResults(from: secondStream, expectedCount: 1)

		saveCounters = await actor.rootCacheDiskSaveCountersForTesting()
		XCTAssertEqual(saveCounters.count, 0)
		diskCache = await CodeMapCacheManager().loadRootFolderCacheAsync(rootFolderPath: root)
		XCTAssertEqual(Set(diskCache?.files.keys.map { $0 } ?? []), [keptRelativePath])

		await actor.clearAllCaches(rootFolders: [root])
	}

	func testInitialRootLoadRegeneratesAndSavesStaleRequestedCacheEntry() async {
		let actor = CodeScanActor(maxConcurrentScans: 1)
		let root = FileManager.default.temporaryDirectory
			.appendingPathComponent("CodeScanActorInitialRootStaleEntryTests-\(UUID().uuidString)", isDirectory: true)
			.path
		let relativePath = "Sources/Changed.swift"
		let modDate = Date(timeIntervalSince1970: 1_700_000_000)
		let oldContent = """
		final class OldType {
			func oldMethod() {}
		}
		"""
		let newContent = """
		final class NewType {
			func newMethod() {}
		}
		"""

		await actor.clearAllCaches(rootFolders: [root])
		await actor.installCacheEntryForTesting(
			rootFolderPath: root,
			relativePath: relativePath,
			entry: makeCacheEntry(
				rootFolderPath: root,
				relativePath: relativePath,
				content: oldContent,
				modificationDate: modDate,
				typeName: "OldType"
			)
		)
		await actor.flushCachesForTesting()
		await actor.cancelAndUnloadScans(forRootFolder: root)
		await actor.resetRootCacheDiskSaveCountersForTesting()

		let stream = actor.subscribeToScanResults()
		await waitForResultContinuation(of: actor)
		let request = makeRequest(
			rootFolderPath: root,
			relativePath: relativePath,
			content: newContent,
			modificationDate: modDate
		)
		await actor.requestScans([request], purpose: .initialRootLoad, rootFolderPaths: [root])

		_ = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 1 && state.outstandingScanCount == 0 && state.activeScanCount == 0
		}
		let results = await collectScanResults(from: stream, expectedCount: 1)
		let regeneratedDescription = results.first?.fileAPI?.getFullAPIDescription() ?? ""
		XCTAssertFalse(regeneratedDescription.contains("OldType"))
		XCTAssertTrue(regeneratedDescription.contains("NewType"))

		let saveCounters = await actor.rootCacheDiskSaveCountersForTesting()
		XCTAssertEqual(saveCounters.count, 1)
		XCTAssertEqual(saveCounters.savedFileEntryCount, 1)

		let diskCache = await CodeMapCacheManager().loadRootFolderCacheAsync(rootFolderPath: root)
		let diskDescription = diskCache?.files[relativePath]?.fileAPI.getFullAPIDescription() ?? ""
		XCTAssertFalse(diskDescription.contains("OldType"))
		XCTAssertTrue(diskDescription.contains("NewType"))

		await actor.clearAllCaches(rootFolders: [root])
	}

	func testCachedAPIWithDifferentAbsolutePathIsRejectedAndRegenerated() async {
		let actor = CodeScanActor(maxConcurrentScans: 1)
		let root = FileManager.default.temporaryDirectory
			.appendingPathComponent("CodeScanActorPathProvenanceTests-\(UUID().uuidString)", isDirectory: true)
			.path
		let relativePath = "A.swift"
		let currentPath = "\(root)/\(relativePath)"
		let oldPath = "\(root)-old/\(relativePath)"
		let modDate = Date(timeIntervalSince1970: 1_700_000_000)
		let content = """
		final class NewType {
			func newMethod() {}
		}
		"""
		let mismatchedCachedAPI = FileAPI(
			filePath: oldPath,
			imports: [],
			classes: [ClassInfo(name: "OldType", methods: [], properties: [])],
			functions: [],
			enums: [],
			globalVars: [],
			macros: [],
			referencedTypes: []
		)
		let cacheEntry = CodeMapCacheFileEntry(
			modificationDate: modDate.addingTimeInterval(60),
			contentFingerprint: CodeMapContentFingerprint(content: content),
			fileAPI: mismatchedCachedAPI
		)

		await actor.clearAllCaches(rootFolders: [root])
		await actor.installCacheEntryForTesting(
			rootFolderPath: root,
			relativePath: relativePath,
			entry: cacheEntry
		)
		await actor.flushCachesForTesting()
		await actor.cancelAndUnloadScans(forRootFolder: root)

		let fileID = UUID()
		let stream = actor.subscribeToScanResults()
		await waitForResultContinuation(of: actor)
		let request = makeRequest(
			fileID: fileID,
			rootFolderPath: root,
			relativePath: relativePath,
			content: content,
			modificationDate: modDate
		)
		await actor.requestScans([request])

		_ = await waitForState(of: actor) { state in
			state.acceptedAPIFileIDCount == 1 && state.outstandingScanCount == 0 && state.activeScanCount == 0
		}
		let results = await collectScanResults(from: stream, expectedCount: 1)
		let regeneratedAPI = results.first?.fileAPI
		let regeneratedDescription = regeneratedAPI?.getFullAPIDescription() ?? ""
		XCTAssertEqual(StandardizedPath.absolute(regeneratedAPI?.filePath ?? ""), StandardizedPath.absolute(currentPath))
		XCTAssertFalse(regeneratedDescription.contains("OldType"))
		XCTAssertTrue(regeneratedDescription.contains("NewType"))

		await actor.clearAllCaches(rootFolders: [root])
	}
}
