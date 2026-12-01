import XCTest
@testable import RepoPrompt

#if DEBUG
@MainActor
final class AgentModePerfDiagnosticsSnapshotTests: XCTestCase {
	override func setUp() {
		super.setUp()
		// Force-enable diagnostics via the process override so the helper records
		// snapshots regardless of the user's UserDefaults / environment state.
		AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(true)
		AgentModePerfDiagnostics.clearRecentMetrics()
	}

	override func tearDown() {
		AgentModePerfDiagnostics.clearRecentMetrics()
		AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(nil)
		super.tearDown()
	}

	func testInactiveScopedRuntimeRefreshDoesNotEnqueuePendingRefresh() async {
		let vm = AgentModeViewModel(
			testWindowID: 1,
			testWorkspacePath: FileManager.default.currentDirectoryPath
		) { _, _, _, _, _, _ in
			PerfDiagnosticsFakeCodexController()
		}
		let activeTabID = UUID()
		let inactiveTabID = UUID()
		vm.test_setCurrentTabIDOverride(activeTabID)
		defer { vm.test_setCurrentTabIDOverride(nil) }
		_ = await vm.ensureSessionReady(tabID: activeTabID)
		_ = await vm.ensureSessionReady(tabID: inactiveTabID)
		AgentModePerfDiagnostics.clearRecentMetrics()

		vm.requestUIRefresh(tabID: inactiveTabID, scope: .transcriptPresentation)
		vm.requestUIRefresh(tabID: inactiveTabID, scope: .transcriptRuntime)
		vm.requestUIRefresh(tabID: inactiveTabID, scope: .runtimeMetrics)

		XCTAssertEqual(vm.test_pendingUIRefreshScopeCount, 0)
		XCTAssertFalse(vm.test_hasPendingUIRefreshTask)
		let skippedPayload = AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 20)
		let skippedCounters = skippedPayload["counters"] as? [String: Int] ?? [:]
		XCTAssertEqual(skippedCounters["ui.refresh.request.skippedInactiveScoped"], 3)
		XCTAssertEqual(skippedCounters["ui.refresh.request.skippedInactiveScoped.scope.transcriptPresentation"], 1)
		XCTAssertEqual(skippedCounters["ui.refresh.request.skippedInactiveScoped.scope.transcriptRuntime"], 1)
		XCTAssertEqual(skippedCounters["ui.refresh.request.skippedInactiveScoped.scope.runtimeMetrics"], 1)

		vm.requestUIRefresh(tabID: activeTabID, scope: .transcriptPresentation)

		XCTAssertEqual(vm.test_pendingUIRefreshScopeCount, 1)
		XCTAssertEqual(vm.test_pendingUIRefreshScopes(for: activeTabID), [.transcriptPresentation])
		XCTAssertTrue(vm.test_hasPendingUIRefreshTask)
		vm.removePendingUIRefresh(for: activeTabID)

		vm.requestUIRefresh(tabID: activeTabID, scope: .transcriptRuntime)

		XCTAssertEqual(vm.test_pendingUIRefreshScopeCount, 1)
		XCTAssertEqual(vm.test_pendingUIRefreshScopes(for: activeTabID), [.transcriptRuntime])
		XCTAssertTrue(vm.test_hasPendingUIRefreshTask)
		vm.removePendingUIRefresh(for: activeTabID)

		vm.requestUIRefresh(tabID: activeTabID, scope: .runtimeMetrics)

		XCTAssertEqual(vm.test_pendingUIRefreshScopeCount, 1)
		XCTAssertEqual(vm.test_pendingUIRefreshScopes(for: activeTabID), [.runtimeMetrics])
		XCTAssertTrue(vm.test_hasPendingUIRefreshTask)
		vm.requestUIRefresh(tabID: activeTabID, scope: .transcriptPresentation)
		XCTAssertEqual(vm.test_pendingUIRefreshScopes(for: activeTabID), [.runtimeMetrics, .transcriptPresentation])
		vm.requestUIRefresh(tabID: activeTabID)
		XCTAssertEqual(vm.test_pendingUIRefreshScopes(for: activeTabID), [.full])
		vm.removePendingUIRefresh(for: activeTabID)
	}
}

private final class PerfDiagnosticsFakeCodexController: CodexSessionControlling {
	var hasActiveThread: Bool = false
	var events: AsyncStream<CodexNativeSessionController.Event> { AsyncStream { continuation in continuation.finish() } }

	func ensureEventsStreamReady() {}

	func startOrResume(
		existing _: CodexNativeSessionController.SessionRef?,
		baseInstructions _: String
	) async throws -> CodexNativeSessionController.SessionRef {
		hasActiveThread = true
		return CodexNativeSessionController.SessionRef(
			conversationID: "test-thread",
			rolloutPath: nil,
			model: "gpt-5.2-codex",
			reasoningEffort: "medium"
		)
	}

	func readThreadSnapshot(
		includeTurns _: Bool,
		timeout _: TimeInterval?
	) async throws -> CodexNativeSessionController.ThreadSnapshot {
		CodexNativeSessionController.ThreadSnapshot(
			conversationID: "test-thread",
			rolloutPath: nil,
			model: "gpt-5.2-codex",
			reasoningEffort: "medium",
			runtimeStatus: .idle,
			currentTurnID: nil,
			activeTurnIDs: [],
			latestTurnStatus: nil
		)
	}

	func sendUserMessage(_: String) async throws {}
	func sendUserTurn(text _: String, images _: [AgentImageAttachment]) async throws {}
	func sendUserTurn(text _: String, images _: [AgentImageAttachment], model _: String?, reasoningEffort _: String?) async throws {}
	func compactThread() async throws {}
	func cancelCurrentTurn() async {}
	func shutdown() async { hasActiveThread = false }
	func respondToServerRequest(id _: CodexAppServerRequestID, result _: [String: Any]) async {}
}
#endif
