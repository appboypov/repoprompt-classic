import XCTest
@_spi(TestSupport) @testable import RepoPrompt

final class RecommendationProfilesTests: XCTestCase {
	private var temporaryDirectories: [URL] = []
	private var userDefaultsSuites: [String] = []
	private var retainedAPISettings: [APISettingsViewModel] = []

	override func setUp() {
		super.setUp()
		AgentACPModelRegistry.shared.test_reset(providerID: .antigravity)
	}

	override func tearDown() {
		AgentACPModelRegistry.shared.test_reset(providerID: .antigravity)
		for directory in temporaryDirectories {
			try? FileManager.default.removeItem(at: directory)
		}
		for suite in userDefaultsSuites {
			UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
		}
		temporaryDirectories = []
		userDefaultsSuites = []
		retainedAPISettings = []
		super.tearDown()
	}

	func testExploreTaskLabelPrefersCodexGPT55LowBeforeClaudeSonnetHigh() throws {
		let availability = AgentModelCatalog.AvailabilityContext(
			claudeCodeAvailable: true,
			codexAvailable: true,
			antigravityAvailable: false,
			openCodeAvailable: false,
			cursorAvailable: false,
			zaiConfigured: false
		)

		let resolved = try XCTUnwrap(AgentModelCatalog.resolveTaskLabelKind(.explore, availability: availability))

		XCTAssertEqual(resolved.agent, .codexExec)
		XCTAssertEqual(resolved.modelRaw, AgentModel.gpt55CodexLow.rawValue)
	}

	func testExploreTaskLabelUsesAntigravityWhenAntigravityIsOnlyAvailable() throws {
		let availability = AgentModelCatalog.AvailabilityContext(
			claudeCodeAvailable: false,
			codexAvailable: false,
			antigravityAvailable: true,
			openCodeAvailable: false,
			cursorAvailable: false,
			zaiConfigured: false
		)

		let resolved = try XCTUnwrap(AgentModelCatalog.resolveTaskLabelKind(.explore, availability: availability))

		XCTAssertEqual(resolved.agent, .antigravity)
		XCTAssertEqual(resolved.modelRaw, AgentModelCatalog.defaultModelRaw(for: .antigravity))
	}

	func testRecommendationProviderFilteringKeepsCursorAndOpenAIOnlyFromAPIProviders() {
		let status = ProviderStatusSnapshot(
			claudeCodeCLI: .notConfigured,
			codexCLI: .notConfigured,
			antigravity: .notConfigured,
			cursorCLI: .ready,
			openAI: .ready
		)

		let filtered = status.filtered(to: Set(RecommendationProviderKind.allCases))

		XCTAssertEqual(filtered.cursorCLI, .ready)
		XCTAssertEqual(filtered.openAI, .ready)
	}

	@MainActor
	func testOpenAIAPIRecommendationUsesGPT55ProWhenCodexUnavailable() throws {
		let workspaceID = UUID()
		let (engine, store) = try makeRecommendationHarness()
		engine.apiSettingsViewModel?.isCodexConnected = false
		engine.apiSettingsViewModel?.isAntigravityConnected = false
		engine.apiSettingsViewModel?.isClaudeCodeConnected = false
		engine.apiSettingsViewModel?.isOpenAIKeyValid = true
		engine.apiSettingsViewModel?.openAIApiKey = "test-openai-key"
		store.setPreferredComposeModelRaw(AIModel.antigravityCustom(name: "gemini-3.0-flash-high").rawValue, commit: true)
		store.setPlanningModelRaw(AIModel.antigravityCustom(name: "gemini-3.0-flash-high").rawValue, commit: true)

		let chat = try XCTUnwrap(
			engine.computeRecommendations(for: workspaceID, enabledProviders: [.openAI]).chatModel
		)

		XCTAssertEqual(chat.defaultBackend, .openAI)
		XCTAssertEqual(chat.openAIOption?.modelString, AIModel.gpt54Pro.rawValue)
		XCTAssertEqual(chat.openAIOption?.modelString, "gpt-5.5-pro")
		XCTAssertTrue(chat.openAIOption?.description.contains("API-backed") == true)
		XCTAssertFalse(chat.openAIOption?.tradeoffs.joined(separator: " ").contains("unavailable through OpenAI API") == true)
	}

	@MainActor
	func testAntigravityOracleRecommendationBecomesUnsatisfiedWhenCodexConnects() throws {
		let workspaceID = UUID()
		let (engine, store) = try makeRecommendationHarness()
		store.setPreferredComposeModelRaw(AIModel.antigravityCustom(name: "gemini-3.0-flash-high").rawValue, commit: true)
		store.setPlanningModelRaw(AIModel.antigravityCustom(name: "gemini-3.0-flash-high").rawValue, commit: true)

		let recommendations = engine.computeRecommendations(for: workspaceID)
		let chat = try XCTUnwrap(recommendations.chatModel)

		XCTAssertEqual(chat.defaultBackend, .codex)
		XCTAssertEqual(chat.codexOption?.modelString, AIModel.codexCliGpt55CodexHigh.rawValue)
		XCTAssertFalse(chat.alreadySatisfied)

		engine.applyChatModelRecommendation(chat, backend: chat.defaultBackend, workspaceID: workspaceID)
		XCTAssertEqual(store.planningModelRaw(), AIModel.codexCliGpt55CodexHigh.rawValue)
		XCTAssertEqual(store.preferredComposeModelRaw(), AIModel.codexCliGpt55CodexHigh.rawValue)

		let recomputedChat = try XCTUnwrap(engine.computeRecommendations(for: workspaceID).chatModel)
		XCTAssertEqual(recomputedChat.defaultBackend, .codex)
		XCTAssertTrue(recomputedChat.alreadySatisfied)
	}

	@MainActor
	func testStrongerGPT55CodexEffortSatisfiesChatRecommendation() throws {
		let workspaceID = UUID()
		let (engine, store) = try makeRecommendationHarness()
		store.setPreferredComposeModelRaw(AIModel.codexCliGpt55CodexXHigh.rawValue, commit: true)
		store.setPlanningModelRaw(AIModel.codexCliGpt55CodexXHigh.rawValue, commit: true)

		let chat = try XCTUnwrap(engine.computeRecommendations(for: workspaceID).chatModel)

		XCTAssertEqual(chat.defaultBackend, .codex)
		XCTAssertEqual(chat.codexOption?.modelString, AIModel.codexCliGpt55CodexHigh.rawValue)
		XCTAssertTrue(chat.alreadySatisfied)
		XCTAssertEqual(engine.inferCurrentChatBackend(from: chat), .codex)
	}

	@MainActor
	func testWeakerGPT55CodexEffortDoesNotSatisfyChatRecommendation() throws {
		let workspaceID = UUID()
		let (engine, store) = try makeRecommendationHarness()
		store.setPreferredComposeModelRaw(AIModel.codexCliGpt55CodexMedium.rawValue, commit: true)
		store.setPlanningModelRaw(AIModel.codexCliGpt55CodexMedium.rawValue, commit: true)

		let chat = try XCTUnwrap(engine.computeRecommendations(for: workspaceID).chatModel)

		XCTAssertEqual(chat.defaultBackend, .codex)
		XCTAssertFalse(chat.alreadySatisfied)
	}

	@MainActor
	func testRecommendationApplyHonorsSyncWithSinglePlanningWrite() throws {
		let workspaceID = UUID()
		let (engine, store) = try makeRecommendationHarness()
		store.setPreferredComposeModelRaw(AIModel.antigravityCustom(name: "gemini-3.0-flash-high").rawValue, commit: true)
		store.setPlanningModelRaw(AIModel.antigravityCustom(name: "gemini-3.0-flash-high").rawValue, commit: true)
		store.setSyncChatModelWithOracle(true)
		let chat = try XCTUnwrap(engine.computeRecommendations(for: workspaceID).chatModel)

		engine.applyChatModelRecommendation(chat, backend: chat.defaultBackend, workspaceID: workspaceID)

		XCTAssertEqual(store.planningModelRaw(), AIModel.codexCliGpt55CodexHigh.rawValue)
		XCTAssertEqual(store.preferredComposeModelRaw(), AIModel.codexCliGpt55CodexHigh.rawValue)
		let diagnostics = store.recentSettingsWriteDiagnostics()
		XCTAssertTrue(diagnostics.contains { $0.key == "planningModelRaw" && $0.reason == "recommendations.chat_model.codex.planning" })
		XCTAssertTrue(diagnostics.contains { $0.key == "preferredComposeModelRaw" && $0.reason == "recommendations.chat_model.codex.planning.sync_sibling" })
	}

	@MainActor
	func testCodexOnlyProEditRecommendationUsesGPT55Medium() throws {
		let workspaceID = UUID()
		let (engine, store) = try makeRecommendationHarness()
		engine.apiSettingsViewModel?.isCodexConnected = true
		engine.apiSettingsViewModel?.isClaudeCodeConnected = false
		engine.apiSettingsViewModel?.isAntigravityConnected = false
		engine.apiSettingsViewModel?.isOpenAIKeyValid = false

		let proEdit = try XCTUnwrap(engine.computeRecommendations(for: workspaceID, enabledProviders: [.codex]).proEdit)

		XCTAssertEqual(proEdit.recommendedAgent, .codexExec)
		XCTAssertEqual(proEdit.recommendedAgentModel, .gpt55CodexMedium)

		engine.applyProEditRecommendation(proEdit, workspaceID: workspaceID)
		let settings = store.proEditSettings()
		XCTAssertTrue(settings.agentMode)
		XCTAssertEqual(settings.agentKindRaw, DiscoverAgentKind.codexExec.rawValue)
		XCTAssertEqual(settings.agentModelRaw, AgentModel.gpt55CodexMedium.rawValue)
	}

	@MainActor
	func testProviderFilterExcludingCodexKeepsAntigravityOracleSatisfied() throws {
		let workspaceID = UUID()
		let (engine, store) = try makeRecommendationHarness()
		_ = AgentACPModelRegistry.shared.updateDiscoveredModels(
			ACPDiscoveredSessionModels(
				options: [
					AgentModelOption(
						rawValue: "gemini-3.0-flash-high",
						displayName: "Gemini 3 Flash (High)",
						description: nil,
						isPlaceholderDefault: false,
						isProviderDefault: true
					)
				],
				currentModelRaw: "gemini-3.0-flash-high"
			),
			for: .antigravity
		)
		store.setPreferredComposeModelRaw(AIModel.antigravityCustom(name: "gemini-3.0-flash-high").rawValue, commit: true)
		store.setPlanningModelRaw(AIModel.antigravityCustom(name: "gemini-3.0-flash-high").rawValue, commit: true)

		let recommendations = engine.computeRecommendations(
			for: workspaceID,
			enabledProviders: [.antigravity]
		)
		let chat = try XCTUnwrap(recommendations.chatModel)

		XCTAssertEqual(chat.defaultBackend, .antigravity)
		XCTAssertTrue(chat.alreadySatisfied)
	}

	@MainActor
	func testLegacyAllRecommendationProviderFilterIncludesCursor() {
		let normalized = GlobalSettingsStore.normalizedRecommendationProviderFilter(raw: [
			RecommendationProviderKind.claudeCode.rawValue,
			RecommendationProviderKind.codex.rawValue,
			RecommendationProviderKind.openAI.rawValue,
			"anthropic",
			RecommendationProviderKind.antigravity.rawValue,
		])

		XCTAssertEqual(normalized, Set(RecommendationProviderKind.allCases))
		XCTAssertTrue(normalized.contains(.cursor))
	}

	func testRecommendationSetActionableCountIgnoresSatisfiedAgentDefaultsStep() {
		let roleDefault = MCPAgentRoleDefault(
			role: .explore,
			roleLabel: "Explore",
			roleDescription: "Inspect code",
			agent: .codexExec,
			model: .gpt55CodexLow,
			modelDisplayName: "GPT-5.5 Low",
			selectionIDRaw: "codexExec:gpt-5.5-low"
		)
		var recommendations = RecommendationSet()
		recommendations.contextBuilder = ContextBuilderRecommendation(
			recommendedAgent: .codexExec,
			recommendedModel: .gpt55CodexLow,
			rationale: "Use Codex for context building"
		)
		recommendations.mcpAgentDefaults = MCPAgentDefaultsRecommendation(
			alreadySatisfied: true,
			currentRoleDefaults: [roleDefault],
			recommendedRoleDefaults: [roleDefault],
			upgradeHint: nil
		)

		XCTAssertEqual(recommendations.actionableUnsatisfiedCount, 1)
		XCTAssertTrue(recommendations.hasUnsatisfied)
	}

	@MainActor
	private func makeRecommendationHarness() throws -> (AutoRecommendationEngine, GlobalSettingsStore) {
		let suite = "RepoPrompt.RecommendationProfilesTests.\(UUID().uuidString)"
		userDefaultsSuites.append(suite)
		let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
		defaults.removePersistentDomain(forName: suite)
		let directory = FileManager.default.temporaryDirectory
			.appendingPathComponent("RepoPrompt-RecommendationProfilesTests-\(UUID().uuidString)", isDirectory: true)
		temporaryDirectories.append(directory)

		let fileURL = directory
			.appendingPathComponent("Settings", isDirectory: true)
			.appendingPathComponent("globalSettings.json")
		let store = GlobalSettingsStore(
			defaults: defaults,
			fileStore: GlobalSettingsFileStore(fileURL: fileURL)
		)
		let keyManager = KeyManager()
		let apiSettings = APISettingsViewModel(
			aiQueriesService: AIQueriesService(keyManager: keyManager),
			keyManager: keyManager,
			loadStoredDataOnInit: false
		)
		apiSettings.isCodexConnected = true
		apiSettings.isAntigravityConnected = true
		apiSettings.isClaudeCodeConnected = false
		apiSettings.isCursorConnected = false
		apiSettings.isOpenAIKeyValid = false
		apiSettings.openAIApiKey = ""
		retainedAPISettings.append(apiSettings)

		return (AutoRecommendationEngine(settingsStore: store, apiSettingsViewModel: apiSettings), store)
	}

	func testCodexOnlyTaskLabelDefaultsUseCurrentRecommendations() throws {
		let availability = AgentModelCatalog.AvailabilityContext(
			claudeCodeAvailable: false,
			codexAvailable: true,
			antigravityAvailable: false,
			openCodeAvailable: false,
			cursorAvailable: false,
			zaiConfigured: false
		)

		let explore = try XCTUnwrap(AgentModelCatalog.resolveTaskLabelKind(.explore, availability: availability))
		let engineer = try XCTUnwrap(AgentModelCatalog.resolveTaskLabelKind(.engineer, availability: availability))
		let pair = try XCTUnwrap(AgentModelCatalog.resolveTaskLabelKind(.pair, availability: availability))
		let design = try XCTUnwrap(AgentModelCatalog.resolveTaskLabelKind(.design, availability: availability))

		XCTAssertEqual(explore.agent, .codexExec)
		XCTAssertEqual(explore.modelRaw, AgentModel.gpt55CodexLow.rawValue)
		XCTAssertEqual(engineer.agent, .codexExec)
		XCTAssertEqual(engineer.modelRaw, AgentModel.gpt55CodexMedium.rawValue)
		XCTAssertEqual(pair.agent, .codexExec)
		XCTAssertEqual(pair.modelRaw, AgentModel.gpt55CodexHigh.rawValue)
		XCTAssertEqual(design.agent, .codexExec)
		XCTAssertEqual(design.modelRaw, AgentModel.gpt55CodexMedium.rawValue)
	}
}
