import SwiftUI
import Combine
import Foundation

enum FileTreeOption: String, CaseIterable, Identifiable, Codable {
	case auto = "Auto"
	case files = "Full"
	case selected = "Selected"
	case none = "None"
	
	var id: String { rawValue }
}

enum FileDisplayMode: String, CaseIterable {
	case folders = "Folders"
	case files = "Files"
	
	var icon: String {
		switch self {
		case .folders: return "folder"
		case .files: return "doc"
		}
	}
}

enum EditDifficulty {
	case simple, medium, high
}

/// Errors that can occur when publishing git diff artifacts
enum GitArtifactPublishError: LocalizedError {
	case noActiveWorkspace
	case noGitRepository
	case noDiffModeSelected
	case noFilesSelected
	
	var errorDescription: String? {
		switch self {
		case .noActiveWorkspace: return "No active workspace"
		case .noGitRepository: return "No git repository found"
		case .noDiffModeSelected: return "No diff mode selected"
		case .noFilesSelected: return "No changed files selected"
		}
	}
}

// MARK: - Complex-file edit strategy

/// How a single, complex file edit should be broken down.
enum ComplexEditStrategy: String, CaseIterable, Identifiable {
	case single = "Single query"
	case parallelSplit = "Parallel split"
	case sequential = "Sequential split"
	
	var id: String { rawValue }
	
	/// Brief description shown in the user interface.
	var caption: String {
		switch self {
		case .single:
			return "[Cheapest] One request handles all edits at once. May overwhelm the model for large edits."
		case .parallelSplit:
			return "[Fastest] Edits split into groups and processed simultaneously. May cause merge conflicts."
		case .sequential:
			return "[Most accurate] Edits split into groups and applied one by one, updating the file each time."
		}
	}
}

@MainActor
enum FilesTabSelection: Equatable {
	case followLicenseDefault
	case explicit(FilesTab)
}

@MainActor
enum FilesTabChangeSource {
	case user
	case workspaceApply
	case restore
}

@MainActor
class PromptViewModel: ObservableObject {
	/// Set to true to enable debug logging for settings sync
	static var debugLoggingEnabled = false
	
	// MARK: - Type Definitions and Enums
	enum PlanActMode: String, CaseIterable, Codable {
		case chat = "Chat"
		case plan = "Plan"
		case edit = "Edit"
		case review = "Review"
	}
	
	enum FileEditFormat: String, CaseIterable {
		case diff = "Diff"
		case whole = "Whole"
		case none = "None"
	}

	
	enum FileTreeType {
		case full
		case foldersOnly
		case excluded
	}
	
	enum QueryType {
	case compose
	case diff
	}

	enum PromptSelectionContext {
		case copy
		case chat
	}
	
	struct StoredPrompt: Identifiable, Codable, Equatable {
		let id: UUID
		var title: String
		var content: String
		/// Tracks whether the user has manually edited a built-in prompt.
		/// When true, auto-upgrades of built-in content are skipped.
		var isUserEdited: Bool

		init(id: UUID, title: String, content: String, isUserEdited: Bool = false) {
			self.id = id
			self.title = title
			self.content = content
			self.isUserEdited = isUserEdited
		}

		init(from decoder: Decoder) throws {
			let container = try decoder.container(keyedBy: CodingKeys.self)
			id = try container.decode(UUID.self, forKey: .id)
			title = try container.decode(String.self, forKey: .title)
			content = try container.decode(String.self, forKey: .content)
			isUserEdited = try container.decodeIfPresent(Bool.self, forKey: .isUserEdited) ?? false
		}

		static func == (lhs: StoredPrompt, rhs: StoredPrompt) -> Bool {
			return lhs.id == rhs.id &&
				lhs.title == rhs.title &&
				lhs.content == rhs.content
		}
	}
	
	// MARK: - Core Properties
	
	@Published private(set) var fileManager: RepoFileManagerViewModel
	@Published private(set) var gitViewModel: GitViewModel
	private var diffViewModel: DiffViewModel
	@Published private(set) var aiQueriesService: AIQueriesService?
	let windowID: Int
	private weak var aiResponseViewModel: AIResponseViewModel?
	private var cancellables = Set<AnyCancellable>()
	private var isDirty: Bool = false
	private var queryType: QueryType
	@Published private(set) var queryIdentifier = UUID()
	private weak var workspaceManager: WorkspaceManagerViewModel?
	
	// MARK: - Compose Tabs
	@Published private(set) var currentComposeTabs: [ComposeTabState] = []
	@Published private(set) var activeComposeTabID: UUID? {
		didSet {
			guard oldValue != activeComposeTabID else { return }
			NotificationCenter.default.post(
				name: .activeComposeTabChanged,
				object: nil,
				userInfo: [
					"tabID": activeComposeTabID as Any,
					"windowID": windowID
				]
			)
		}
	}
	@Published private(set) var dirtyTabIDs: Set<UUID> = []
	@Published private(set) var isSwitchingComposeTab: Bool = false
	private var activeTabApplyTask: Task<Void, Never>?
	private static let defaultComposeTabSoftLimit = 50
	private static let defaultBackgroundAgentComposeTabHardLimit = 500
	private static let backgroundAgentComposeTabHardLimitUserDefaultsKey = "agentMode.maxBackgroundAgentComposeTabs"
	private let maxComposeTabs = PromptViewModel.defaultComposeTabSoftLimit
	private var isDirtyStateUpdateScheduled = false
	
	enum ComposeTabCapacityPolicy: Sendable, Equatable {
		case uiInteractive
		case mcpBackgroundAgent
	}

	typealias ComposeTabAutoStashEligibilityProvider = @MainActor (_ tabID: UUID) -> Bool
	var composeTabAutoStashEligibilityProvider: ComposeTabAutoStashEligibilityProvider?

	private var backgroundAgentComposeTabHardLimit: Int {
		let configuredLimit = UserDefaults.standard.integer(forKey: Self.backgroundAgentComposeTabHardLimitUserDefaultsKey)
		let rawLimit = configuredLimit > 0 ? configuredLimit : Self.defaultBackgroundAgentComposeTabHardLimit
		return max(maxComposeTabs, rawLimit)
	}
	
	// MARK: - Tab Close Listeners
	/// Async listeners that are called before tabs are closed, allowing cleanup of running tasks.
	enum ComposeTabRemovalReason: Sendable, Equatable {
		case close
		case stash
		case deleteStashed
	}

	struct AgentSessionCascadePlan: Sendable, Equatable {
		var composeTabIDs: Set<UUID> = []
		var stashedTabIDs: Set<UUID> = []
	}

	typealias ComposeTabsWillCloseListener = @Sendable (_ tabIDs: Set<UUID>, _ reason: ComposeTabRemovalReason) async -> Void
	typealias ComposeTabCascadeResolver = @Sendable (_ tabIDs: Set<UUID>, _ reason: ComposeTabRemovalReason) async -> AgentSessionCascadePlan
	typealias StashedTabCascadeResolver = @Sendable (_ stashedTabIDs: Set<UUID>) async -> AgentSessionCascadePlan
	private var composeTabsWillCloseListeners: [UUID: ComposeTabsWillCloseListener] = [:]
	var composeTabCascadeResolver: ComposeTabCascadeResolver?
	var stashedTabCascadeResolver: StashedTabCascadeResolver?
	
	var composeTabLimit: Int { maxComposeTabs }
	
	
	// MARK: - UI State Properties
	
	@Published var promptText: String = ""
	@Published var aiResponse: String = ""
	@Published private(set) var isQueryInProgress = false
	@Published private(set) var isCancellable = false
	@Published var instructionsHeight: CGFloat = 300
	@Published var collapsedFolders: Set<String> = []
	@Published private(set) var activeFilesTab: FilesTab = .selected
	private var filesTabSelection: FilesTabSelection = .followLicenseDefault
	@Published var selectedFileForPreview: FileViewModel?

	// MARK: - Files Tab Selection

	var storedActiveSubView: FilesTab? {
		if case .explicit(let tab) = filesTabSelection {
			return tab
		}
		return nil
	}

	func setFilesTabSelection(_ selection: FilesTabSelection, source: FilesTabChangeSource) {
		let previousSelection = filesTabSelection
		let previousResolved = activeFilesTab
		let resolved = resolveFilesTab(for: selection)

		filesTabSelection = selection
		if previousResolved != resolved {
			activeFilesTab = resolved
		}

		let didChange = previousSelection != selection || previousResolved != resolved
		if didChange {
			let shouldMarkDirty = (source == .user || source == .restore)
			if shouldMarkDirty {
				workspaceManager?.markWorkspaceDirty()
			}
			updateActiveTabDirtyState()
		}
	}

	func setActiveFilesTab(_ tab: FilesTab, source: FilesTabChangeSource) {
		setFilesTabSelection(.explicit(tab), source: source)
	}

	private func resolveFilesTab(for selection: FilesTabSelection) -> FilesTab {
		switch selection {
		case .explicit(let tab):
			return tab
		case .followLicenseDefault:
			return .context
		}
	}
	
	// Prompt Section Ordering State
	private var promptSectionsOrderRaw: String {
		get { settingsManager.promptSectionsOrderRaw() }
		set {
			guard newValue != promptSectionsOrderRaw else { return }
			settingsManager.setPromptSectionsOrderRaw(newValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	@Published var promptSectionsOrder: [PromptSection] = PromptAssemblyBuilder.defaultSectionOrder
	var duplicateUserInstructionsAtTop: Bool {
		get { settingsManager.duplicateUserInstructionsAtTop() }
		set {
			guard newValue != duplicateUserInstructionsAtTop else { return }
			settingsManager.setDuplicateUserInstructionsAtTop(newValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	var disabledPromptSections: Set<PromptSection> { Set<PromptSection>() }
	
	// MARK: - File Display Properties
	
	var filePathDisplayOption: FilePathDisplay {
		get { FilePathDisplay(rawValue: settingsManager.filePathDisplayOptionRaw()) ?? .full }
		set {
			guard newValue != filePathDisplayOption else { return }
			settingsManager.setFilePathDisplayOptionRaw(newValue.rawValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	var selectedFilesSortMethod: SortMethod {
		get { SortMethod(rawValue: settingsManager.selectedFilesSortMethodRaw()) ?? .nameAscending }
		set {
			guard newValue != selectedFilesSortMethod else { return }
			settingsManager.setSelectedFilesSortMethodRaw(newValue.rawValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	@AppStorage("fileDisplayMode") var fileDisplayMode: String = FileDisplayMode.folders.rawValue
	@AppStorage("onlyIncludeRootsWithSelectedFiles") var onlyIncludeRootsWithSelectedFiles: Bool = true
	
	// MARK: - Model and Format Properties
	
	var fileEditFormat: FileEditFormat {
		get { FileEditFormat(rawValue: settingsManager.fileEditFormatRaw()) ?? .diff }
		set {
			guard newValue != fileEditFormat else { return }
			settingsManager.setFileEditFormatRaw(newValue.rawValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	@Published private var _preferredModel: String = ""
	private var sessionPreferredModelOverrideRaw: String?
	@Published private var _planningModel: String = ""

	/// Returns the chosen planning model as an `AIModel` (falls back to preferredAIModel).
	var planningModel: AIModel {
		let model = AIModel.fromModelName(planningModelName) ?? preferredAIModel
		return model
	}

	/// String wrapper exposed to the UI for persistence.
	var planningModelName: String {
		get { _planningModel }
		set {
			setPlanningModelRaw(newValue, markDirty: true, reason: "prompt.model_selection.planning")
		}
	}

	private func setPreferredModelRaw(_ rawValue: String, markDirty: Bool, reason: String? = nil) {
		sessionPreferredModelOverrideRaw = nil
		let shouldSync = settingsManager.syncChatModelWithOracle()
		if _preferredModel != rawValue {
			_preferredModel = rawValue
		}
		if shouldSync, _planningModel != rawValue {
			_planningModel = rawValue
		}
		settingsManager.setPreferredComposeModelRaw(rawValue, commit: true, reason: reason, honorSync: shouldSync)
		if markDirty {
			isDirty = true
		}
	}

	private func setPlanningModelRaw(_ rawValue: String, markDirty: Bool, reason: String? = nil) {
		let shouldSync = settingsManager.syncChatModelWithOracle()
		if _planningModel != rawValue {
			_planningModel = rawValue
		}
		if shouldSync, _preferredModel != rawValue {
			sessionPreferredModelOverrideRaw = nil
			_preferredModel = rawValue
		}
		settingsManager.setPlanningModelRaw(rawValue, commit: true, reason: reason, honorSync: shouldSync)
		if markDirty {
			isDirty = true
		}
	}

	@Published private(set) var availableModels: [AIModel] = []
	@Published private(set) var apiSettingsViewModel: APISettingsViewModel?
	private var apiSettingsObserver: AnyCancellable?
	private var apiSettingsCancellables = Set<AnyCancellable>()
	
	/// Mirrors the per-workspace Pro Edit toggle and persists through the global settings manager.
	@Published var proFileEdits: Bool = false {
		didSet {
			guard oldValue != proFileEdits else { return }
			if isSyncingSettings { return }
			guard let workspaceID = currentWorkspaceID else { return }

			var settings = settingsManager.chatSettings(for: workspaceID)
			if settings.proFileEdits != proFileEdits {
				settings.proFileEdits = proFileEdits
				settingsManager.updateChatSettings(settings, commit: nil)
			}
			isDirty = true
		}
	}

	/// Agent Edit Mode: use a single MCP agent to apply delegate edits.
	/// Cursor is intentionally excluded from Pro Edit because ACP cannot sandbox Cursor's built-in tools.
	@Published var proEditAgentMode: Bool = false {
		didSet {
			guard oldValue != proEditAgentMode else { return }
			guard !isRestoringProEditState else { return }
			settingsManager.updateProEditSettings({ snapshot in
				snapshot.agentMode = proEditAgentMode
			}, commit: true)
		}
	}
	@Published private(set) var availableAgentKinds: [DiscoverAgentKind] = AgentModelCatalog.selectableAgents(availability: .none)
	@Published private(set) var availableProEditAgentKinds: [DiscoverAgentKind] = AgentModelCatalog.selectableAgents(availability: .none, surface: .sandboxedDelegateEdit)
	
	/// Preferred context-builder agent (global, persisted via GlobalSettingsStore)
	@Published var contextBuilderAgent: DiscoverAgentKind = .claudeCode {
		didSet {
			guard oldValue != contextBuilderAgent else { return }
			if isSyncingSettings { return }
			if !isContextBuilderModelRawValidForAgent(contextBuilderAgentModelRaw, agent: contextBuilderAgent) {
				contextBuilderAgentModelRaw = defaultModelRaw(for: contextBuilderAgent)
			}
			settingsManager.setGlobalDiscoverAgentSelection(
				agentRaw: contextBuilderAgent.rawValue,
				modelRaw: contextBuilderAgentModelRaw,
				markUserDefined: true
			)
			postRecommendationsShouldRefresh(reason: "contextBuilderAgentChanged")
		}
	}
	
	/// Raw selected model for context builder agent.
	@Published var contextBuilderAgentModelRaw: String = AgentModel.defaultModel.rawValue {
		didSet {
			let normalized = contextBuilderAgentModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
			let effectiveRaw = normalized.isEmpty ? defaultModelRaw(for: contextBuilderAgent) : normalized
			guard oldValue.caseInsensitiveCompare(effectiveRaw) != .orderedSame else { return }
			if contextBuilderAgentModelRaw != effectiveRaw {
				contextBuilderAgentModelRaw = effectiveRaw
				return
			}
			if isSyncingSettings { return }
			if !isContextBuilderModelRawValidForAgent(effectiveRaw, agent: contextBuilderAgent) {
				contextBuilderAgentModelRaw = defaultModelRaw(for: contextBuilderAgent)
				return
			}
			settingsManager.setGlobalDiscoverAgentSelection(
				agentRaw: contextBuilderAgent.rawValue,
				modelRaw: effectiveRaw,
				markUserDefined: true
			)
			postRecommendationsShouldRefresh(reason: "contextBuilderAgentModelChanged")
		}
	}

	var contextBuilderAgentModelDisplayName: String {
		AgentModelCatalog.displayName(
			for: contextBuilderAgentModelRaw,
			agentKind: contextBuilderAgent,
			availability: agentAvailabilityContext
		)
	}

	func contextBuilderModelOptions(for agentKind: DiscoverAgentKind) -> [AgentModelOption] {
		AgentModelCatalog.options(for: agentKind, availability: agentAvailabilityContext)
	}

	func proEditModelOptions(for agentKind: DiscoverAgentKind) -> [AgentModelOption] {
		guard AgentModelCatalog.AgentSelectionSurface.sandboxedDelegateEdit.allows(agentKind),
			AgentModelCatalog.isAgentAvailable(agentKind, availability: agentAvailabilityContext) else { return [] }
		let knownModels = Set(AgentModel.modelsForAgent(agentKind).map(\.rawValue))
		return AgentModelCatalog.options(for: agentKind, availability: agentAvailabilityContext).filter { option in
			if knownModels.contains(option.rawValue) { return true }
			guard agentKind == .codexExec,
				CodexServiceTierVariantCatalog.isFastVariant(rawModel: option.rawValue),
				let resolved = AgentModel.resolvedModel(forRaw: option.rawValue, agentKind: agentKind) else { return false }
			return knownModels.contains(resolved.rawValue)
		}
	}

	var availableProEditModels: [AIModel] {
		availableModels.filter { isProEditSafeModel($0) }
	}

	private func isProEditSafeModel(_ model: AIModel) -> Bool {
		model.providerType != .cursor
	}

	private var agentAvailabilityContext: AgentModelCatalog.AvailabilityContext {
		apiSettingsViewModel?.agentModeAvailabilityContext ?? .none
	}

	private func defaultModelRaw(for agentKind: DiscoverAgentKind) -> String {
		AgentModelCatalog.defaultModelRaw(for: agentKind, availability: agentAvailabilityContext)
	}

	private func defaultProEditModelRaw(for agentKind: DiscoverAgentKind) -> String {
		AgentModelCatalog.defaultModelRaw(for: agentKind, availability: agentAvailabilityContext)
	}

	private func refreshAvailableAgentKinds() {
		availableAgentKinds = AgentModelCatalog.selectableAgents(availability: agentAvailabilityContext)
		availableProEditAgentKinds = AgentModelCatalog.selectableAgents(availability: agentAvailabilityContext, surface: .sandboxedDelegateEdit)
	}

	private func normalizedPersistedAgentSelection(agentRaw: String?, modelRaw: String?) -> AgentModelCatalog.NormalizedAgentSelection {
		AgentModelCatalog.normalizePersistedSelection(agentRaw: agentRaw, modelRaw: modelRaw, availability: agentAvailabilityContext)
	}

	private func normalizedProEditAgentSelection(agentRaw: String?, modelRaw: String?) -> AgentModelCatalog.NormalizedAgentSelection {
		AgentModelCatalog.normalizeSelection(agentRaw: agentRaw, modelRaw: modelRaw, availability: agentAvailabilityContext, surface: .sandboxedDelegateEdit)
	}

	private func normalizedPersistedProEditAgentSelection(agentRaw: String?, modelRaw: String?) -> AgentModelCatalog.NormalizedAgentSelection {
		AgentModelCatalog.normalizePersistedSelection(agentRaw: agentRaw, modelRaw: modelRaw, availability: agentAvailabilityContext, surface: .sandboxedDelegateEdit)
	}

	func selectContextBuilderAgentModel(rawModel: String) {
		contextBuilderAgentModelRaw = rawModel
	}

	private func isContextBuilderModelRawValidForAgent(_ rawModel: String, agent: DiscoverAgentKind) -> Bool {
		AgentModelCatalog.isValid(rawModel: rawModel, for: agent, availability: agentAvailabilityContext)
	}

	private func isProEditAgentModelValid(_ model: AgentModel) -> Bool {
		isProEditAgentModelRawValid(model.rawValue)
	}

	private func isProEditAgentModelRawValid(_ rawModel: String) -> Bool {
		AgentModelCatalog.AgentSelectionSurface.sandboxedDelegateEdit.allows(proEditAgentKind)
			&& AgentModelCatalog.isValid(rawModel: rawModel, for: proEditAgentKind, availability: agentAvailabilityContext)
	}

	private func handleClaudeCodeGLMAvailabilityChanged() {
		handleAgentProviderAvailabilityChanged(reason: "claudeCodeGLMAvailabilityChanged")
	}

	private func handleAgentProviderAvailabilityChanged(reason: String) {
		refreshAvailableAgentKinds()
		let normalizedContextBuilder = normalizedPersistedAgentSelection(
			agentRaw: contextBuilderAgent.rawValue,
			modelRaw: contextBuilderAgentModelRaw
		)
		if normalizedContextBuilder.agent != contextBuilderAgent ||
			normalizedContextBuilder.modelRaw.caseInsensitiveCompare(contextBuilderAgentModelRaw) != .orderedSame {
			isSyncingSettings = true
			contextBuilderAgent = normalizedContextBuilder.agent
			contextBuilderAgentModelRaw = normalizedContextBuilder.modelRaw
			isSyncingSettings = false
			postRecommendationsShouldRefresh(reason: reason)
		}

		let normalizedProEdit = normalizedPersistedProEditAgentSelection(
			agentRaw: proEditAgentKind.rawValue,
			modelRaw: proEditAgentModelRaw
		)
		let resolvedProEditModel = AgentModel.resolvedModel(
			forRaw: normalizedProEdit.modelRaw,
			agentKind: normalizedProEdit.agent
		) ?? .defaultModel
		if normalizedProEdit.agent != proEditAgentKind || resolvedProEditModel != proEditAgentModel {
			isRestoringProEditState = true
			proEditAgentKind = normalizedProEdit.agent
			proEditAgentModel = resolvedProEditModel
			isRestoringProEditState = false
			postRecommendationsShouldRefresh(reason: reason)
		}
	}
	
	/// Force-commit context builder settings to the global store so other components (like recommendation engine) see them.
	func commitContextBuilderSettings() {
		settingsManager.setGlobalDiscoverAgentSelection(
			agentRaw: contextBuilderAgent.rawValue,
			modelRaw: contextBuilderAgentModelRaw,
			markUserDefined: true
		)
		postRecommendationsShouldRefresh(reason: "contextBuilderSettingsCommitted")
	}

	/// Selected agent kind to run delegate edits (Claude Code or Codex)
	@Published var proEditAgentKind: DiscoverAgentKind = .claudeCode {
		didSet {
			guard proEditAgentKind != oldValue else { return }
			guard !isRestoringProEditState else { return }
			if !AgentModelCatalog.AgentSelectionSurface.sandboxedDelegateEdit.allows(proEditAgentKind) {
				let normalized = normalizedProEditAgentSelection(
					agentRaw: proEditAgentKind.rawValue,
					modelRaw: proEditAgentModelRaw
				)
				isRestoringProEditState = true
				proEditAgentKind = normalized.agent
				proEditAgentModel = AgentModel.resolvedModel(
					forRaw: normalized.modelRaw,
					agentKind: normalized.agent
				) ?? .defaultModel
				isRestoringProEditState = false
				settingsManager.updateProEditSettings({ snapshot in
					snapshot.agentKindRaw = normalized.agent.rawValue
					snapshot.agentModelRaw = normalized.modelRaw
				}, commit: true)
				return
			}
			// Ensure model remains valid for the agent
			let currentRaw = proEditAgentModelRaw
			let modelRawToPersist: String
			if !isProEditAgentModelRawValid(currentRaw) {
				let defaultRaw = defaultProEditModelRaw(for: proEditAgentKind)
				isRestoringProEditState = true
				proEditAgentModel = AgentModel.resolvedModel(
					forRaw: defaultRaw,
					agentKind: proEditAgentKind
				) ?? .defaultModel
				isRestoringProEditState = false
				modelRawToPersist = defaultRaw
			} else {
				modelRawToPersist = currentRaw
				if let resolved = AgentModel.resolvedModel(forRaw: currentRaw, agentKind: proEditAgentKind), resolved != proEditAgentModel {
					isRestoringProEditState = true
					proEditAgentModel = resolved
					isRestoringProEditState = false
				}
			}
			settingsManager.updateProEditSettings({ snapshot in
				snapshot.agentKindRaw = proEditAgentKind.rawValue
				snapshot.agentModelRaw = modelRawToPersist
			}, commit: true)
			postRecommendationsShouldRefresh(reason: "proEditAgentKindChanged")
		}
	}
	var proEditAgentModelRaw: String {
		let storedRaw = settingsManager.proEditSettings().agentModelRaw
		let normalized = normalizedProEditAgentSelection(
			agentRaw: proEditAgentKind.rawValue,
			modelRaw: storedRaw ?? proEditAgentModel.rawValue
		)
		guard normalized.agent == proEditAgentKind else { return proEditAgentModel.rawValue }
		return normalized.modelRaw
	}

	var proEditAgentModelDisplayName: String {
		AgentModelCatalog.displayName(
			for: proEditAgentModelRaw,
			agentKind: proEditAgentKind,
			availability: agentAvailabilityContext
		)
	}

	func selectProEditAgentModel(rawModel: String) {
		let normalized = normalizedProEditAgentSelection(
			agentRaw: proEditAgentKind.rawValue,
			modelRaw: rawModel
		)
		let resolvedModel = AgentModel.resolvedModel(
			forRaw: normalized.modelRaw,
			agentKind: normalized.agent
		) ?? .defaultModel
		isRestoringProEditState = true
		proEditAgentKind = normalized.agent
		proEditAgentModel = resolvedModel
		isRestoringProEditState = false
		settingsManager.updateProEditSettings({ snapshot in
			snapshot.agentKindRaw = normalized.agent.rawValue
			snapshot.agentModelRaw = normalized.modelRaw
		}, commit: true)
		objectWillChange.send()
		postRecommendationsShouldRefresh(reason: "proEditAgentModelChanged")
	}

	/// Selected model for the chosen agent (per agent's supported list)
	@Published var proEditAgentModel: AgentModel = .defaultModel {
		didSet {
			guard proEditAgentModel != oldValue else { return }
			guard !isRestoringProEditState else { return }
			// Validate model is compatible with current agent
			if !isProEditAgentModelValid(proEditAgentModel) {
				isRestoringProEditState = true
				proEditAgentModel = AgentModel.resolvedModel(
					forRaw: defaultProEditModelRaw(for: proEditAgentKind),
					agentKind: proEditAgentKind
				) ?? .defaultModel
				isRestoringProEditState = false
				return
			}
			settingsManager.updateProEditSettings({ snapshot in
				snapshot.agentKindRaw = proEditAgentKind.rawValue
				snapshot.agentModelRaw = proEditAgentModel.rawValue
			}, commit: true)
			postRecommendationsShouldRefresh(reason: "proEditAgentModelChanged")
		}
	}

	/// Flag to prevent recursive updates when validating Pro Edit agent/model pairing
	private var isRestoringProEditState = false

	private func postRecommendationsShouldRefresh(reason: String) {
		NotificationCenter.default.post(
			name: .recommendationsShouldRefresh,
			object: nil,
			userInfo: ["reason": reason]
		)
	}
	
	/// Temporary storage for customizations during preset transitions
	private var preservedCustomizations: CopyCustomizations? = nil

	/// Plan/Act mode persisted per workspace and mirrored into global chat settings.
	@Published var planActMode: PlanActMode = .chat {
		didSet {
			guard oldValue != planActMode else { return }
			if isSyncingSettings { return }
			guard let workspaceID = currentWorkspaceID else { return }

			var settings = settingsManager.chatSettings(for: workspaceID)
			if settings.planActMode != planActMode {
				settings.planActMode = planActMode
				settingsManager.updateChatSettings(settings, commit: nil)
			}
			isDirty = true
		}
	}
	
	var preferredAIModel: AIModel {
		//print("Preffered model: \(preferredModel)")
		let model = AIModel.fromModelName(preferredModel) ?? .claude4Sonnet
		//print("model=\(model)")
		return model
	}
	
	var preferredModel : String{
		get{ _preferredModel }
		set{
			setPreferredModelRaw(newValue, markDirty: true, reason: "prompt.model_selection.preferred_compose")
		}
	}

	/// Restores the model remembered by a chat session without changing the global compose default.
	func restorePreferredModelForSession(_ rawValue: String?) {
		guard let rawValue else {
			sessionPreferredModelOverrideRaw = nil
			syncModelSelectionFromSettingsManager()
			return
		}
		sessionPreferredModelOverrideRaw = rawValue
		if _preferredModel != rawValue {
			_preferredModel = rawValue
		}
	}
	
	var targetFileEditFormat: FileEditFormat {
		get {
			if(fileEditFormat == .none) {
				return .none
			}
			if(preferredAIModel.isModelCapableOfDiff) {
				return fileEditFormat
			}
			return .whole
		}
	}
	
	private func targetFileEditFormat(for model: AIModel) -> FileEditFormat {
		if fileEditFormat == .none { return .none }
		return model.isModelCapableOfDiff ? fileEditFormat : .whole
	}
	
	// MARK: - Edit Settings
	
	@AppStorage("editSettingsMediumSmall") var editSettingsMediumSmall: String = AIModel.gemini3FlashPreview.rawValue
	@AppStorage("editSettingsMediumLarge") var editSettingsMediumLarge: String = AIModel.claude4Sonnet.rawValue
	@AppStorage("editSettingsHighSmall") var editSettingsHighSmall: String = AIModel.gpt41.rawValue
	@AppStorage("editSettingsHighLarge") var editSettingsHighLarge: String = AIModel.claude4Sonnet.rawValue
	
	/// User-defined maximum number of changes per subgroup when splitting a complex edit
	@AppStorage("delegateEditGroupSizeV2") var delegateEditGroupSize: Double = 8 // slider range 3-20
	var delegateEditGroupSizeInt: Int { max(3, Int(delegateEditGroupSize)) }
	
	@AppStorage("largeFileThresholdV2") var largeFileThreshold: Double = 500
	var modelTemperature: Double {
		get { settingsManager.modelTemperature() }
		set {
			guard newValue != modelTemperature else { return }
			settingsManager.setModelTemperature(newValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	var setModelTemperature: Bool {
		get { settingsManager.shouldSetModelTemperature() }
		set {
			guard newValue != setModelTemperature else { return }
			settingsManager.setShouldSetModelTemperature(newValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	var allowDiffModelsToRewrite: Bool {
		get { settingsManager.allowDiffModelsToRewrite() }
		set {
			guard newValue != allowDiffModelsToRewrite else { return }
			settingsManager.setAllowDiffModelsToRewrite(newValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	var customPlanningPrompt: String {
		get { settingsManager.customPlanningPrompt() }
		set {
			guard newValue != customPlanningPrompt else { return }
			settingsManager.setCustomPlanningPrompt(newValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	
	var complexEditStrategy: ComplexEditStrategy {
		get { ComplexEditStrategy(rawValue: settingsManager.complexEditStrategyRaw()) ?? .sequential }
		set {
			guard newValue != complexEditStrategy else { return }
			settingsManager.setComplexEditStrategyRaw(newValue.rawValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	
	// MARK: - File Tree Properties

	// Workspace ID accessor
	var currentWorkspaceID: UUID? {
		fileManager.currentWorkspaceID
	}

	private var isSyncingSettings = false
	private var suppressPromptPackagingSettingInvalidation = false
	@Published private(set) var codeMapsGloballyDisabled: Bool = false

	// MARK: - Copy Context Settings (used in PromptView/Copy operations)

	@Published var fileTreeOption: FileTreeOption = .auto {
		didSet {
			guard oldValue != fileTreeOption else { return }
			// Recompute file-tree tokens regardless of sync state
			tokenCountingViewModel.markDirty(.fileTree)
			if isSyncingSettings { return }
			guard let workspaceID = currentWorkspaceID else { return }

			var settings = settingsManager.copySettings(for: workspaceID)
			if settings.fileTreeOption != fileTreeOption {
				settings.fileTreeOption = fileTreeOption
				settingsManager.updateCopySettings(settings, commit: nil)
			}

			// NEW: If we're in Manual preset, persist manual snapshot immediately
			if currentCopyPreset().builtInKind == .manual {
				snapshotManualCopySettings(commit: true)
			}

			isDirty = true
		}
	}

	@Published var codeMapUsage: CodeMapUsage = .auto {
		didSet {
			guard oldValue != codeMapUsage else { return }

			// Recompute code-map blobs/tokens regardless of sync state
			tokenCountingViewModel.markDirty(.codeMap)

			if currentCopyPreset().builtInKind == .manual,
				workingCopyCustomizations.codeMapUsage != nil
			{
				workingCopyCustomizations = workingCopyCustomizations.removingCodeMapUsageOverride()
			}

			if !isSyncingSettings {
				guard let workspaceID = currentWorkspaceID else { return }
				var settings = settingsManager.copySettings(for: workspaceID)
				if settings.codeMapUsage != codeMapUsage {
					settings.codeMapUsage = codeMapUsage
					settingsManager.updateCopySettings(settings, commit: nil)
				}

				if currentCopyPreset().builtInKind == .manual {
					snapshotManualCopySettings(commit: true)
				}

				isDirty = true
			}

			Task {
				await refreshCodeScanEnabledForEffectiveState()
			}
		}
	}

	@Published var gitDiffInclusionModeForCopy: GitDiffInclusionMode = .none {
		didSet {
			guard oldValue != gitDiffInclusionModeForCopy else { return }
			// Git-only light path: update diff tokens immediately
			tokenCountingViewModel.markGitDiffDirty()
			if !isSyncingSettings {
				guard let workspaceID = currentWorkspaceID else { return }
				var settings = settingsManager.copySettings(for: workspaceID)
				if settings.gitInclusion != gitDiffInclusionModeForCopy {
					settings.gitInclusion = gitDiffInclusionModeForCopy
					settingsManager.updateCopySettings(settings, commit: nil)
				}
	
				// NEW: Persist Manual snapshot immediately
				if currentCopyPreset().builtInKind == .manual {
					snapshotManualCopySettings(commit: true)
				}
	
				isDirty = true
			}
			gitViewModel.gitDiffInclusionMode = gitDiffInclusionModeForCopy
		}
	}

	// MARK: - Chat Context Settings (used in Chat views)

	@Published var fileTreeOptionForChat: FileTreeOption = .auto {
		didSet {
			guard oldValue != fileTreeOptionForChat else { return }
			if isSyncingSettings { return }
			guard let workspaceID = currentWorkspaceID else { return }

			var settings = settingsManager.chatSettings(for: workspaceID)
			if settings.fileTreeOption != fileTreeOptionForChat {
				settings.fileTreeOption = fileTreeOptionForChat
				settingsManager.updateChatSettings(settings, commit: nil)
			}
	
			// NEW: If chat preset is Manual, persist snapshot immediately
			if currentChatPreset().id == ChatPreset.BuiltIn.manual.id {
				snapshotManualChatSettings(commit: true)
			}
	
			isDirty = true
		}
	}

	@Published var codeMapUsageForChat: CodeMapUsage = .auto {
		didSet {
			guard oldValue != codeMapUsageForChat else { return }

			// Always refresh codemap tokens when chat usage changes
			tokenCountingViewModel.markDirty(.codeMap)

			if isSyncingSettings { return }
			guard let workspaceID = currentWorkspaceID else { return }

			var settings = settingsManager.chatSettings(for: workspaceID)
			if settings.codeMapUsage != codeMapUsageForChat {
				settings.codeMapUsage = codeMapUsageForChat
				settingsManager.updateChatSettings(settings, commit: nil)
			}
	
			// NEW: Persist Manual snapshot immediately for chat Manual preset
			if currentChatPreset().id == ChatPreset.BuiltIn.manual.id {
				snapshotManualChatSettings(commit: true)
			}
	
			isDirty = true
			
			Task {
				await refreshCodeScanEnabledForEffectiveState()
			}
		}
	}

	@Published var gitDiffInclusionModeForChat: GitDiffInclusionMode = .none {
		didSet {
			guard oldValue != gitDiffInclusionModeForChat else { return }
			if isSyncingSettings { return }
			guard let workspaceID = currentWorkspaceID else { return }

			var settings = settingsManager.chatSettings(for: workspaceID)
			if settings.gitInclusion != gitDiffInclusionModeForChat {
				settings.gitInclusion = gitDiffInclusionModeForChat
				settingsManager.updateChatSettings(settings, commit: nil)
			}
	
			// NEW: Persist Manual snapshot immediately for chat Manual preset
			if currentChatPreset().id == ChatPreset.BuiltIn.manual.id {
				snapshotManualChatSettings(commit: true)
			}
	
			isDirty = true
		}
	}

	// MARK: - Auto-Switch to Manual Mode Wrapper Methods

	private func syncModelSelectionFromSettingsManager() {
		if let planningModelRaw = settingsManager.planningModelRaw(), !planningModelRaw.isEmpty {
			_planningModel = planningModelRaw
		}
		if sessionPreferredModelOverrideRaw == nil,
			let preferredComposeRaw = settingsManager.preferredComposeModelRaw(), !preferredComposeRaw.isEmpty {
			_preferredModel = preferredComposeRaw
		}
	}

	func syncSettingsFromSettingsManager() {
		guard let workspaceID = currentWorkspaceID else { return }

		let copySettings = settingsManager.copySettings(for: workspaceID)
		let chatSettings = settingsManager.chatSettings(for: workspaceID)

		isSyncingSettings = true

		// NEW: Detect whether current presets are Manual
		let isCopyManual = (selectedCopyPresetID == BuiltInCopyPresets.manual.id)
		let isChatManual = (selectedChatPresetID == ChatPreset.BuiltIn.manual.id)

		// NEW: Prefer manual snapshots when in Manual; fallback to workspace defaults otherwise
		fileTreeOption = isCopyManual
			? (copySettings.manualFileTreeOption ?? copySettings.fileTreeOption)
			: copySettings.fileTreeOption
		codeMapUsage = isCopyManual
			? (copySettings.manualCodeMapUsage ?? copySettings.codeMapUsage)
			: copySettings.codeMapUsage

		// For non-Manual presets, apply the preset's git inclusion instead of persisted value
		if isCopyManual {
			gitDiffInclusionModeForCopy = copySettings.manualGitInclusion ?? copySettings.gitInclusion
		} else {
			// Apply the preset's git inclusion value
			let currentPreset = currentCopyPreset()
			let resolvedContext = resolvePromptContext(currentPreset, custom: nil)
			switch resolvedContext.gitInclusion {
			case .none:     gitDiffInclusionModeForCopy = .none
			case .selected: gitDiffInclusionModeForCopy = .selectedFiles
			case .complete: gitDiffInclusionModeForCopy = .all
			}
		}

		fileTreeOptionForChat = isChatManual
			? (chatSettings.manualFileTreeOption ?? chatSettings.fileTreeOption)
			: chatSettings.fileTreeOption
		codeMapUsageForChat = isChatManual
			? (chatSettings.manualCodeMapUsage ?? chatSettings.codeMapUsage)
			: chatSettings.codeMapUsage
		proFileEdits = isChatManual
			? (chatSettings.manualProFileEdits ?? chatSettings.proFileEdits)
			: chatSettings.proFileEdits
		planActMode = isChatManual
			? (chatSettings.manualPlanActMode ?? chatSettings.planActMode)
			: chatSettings.planActMode

		// For non-Manual chat presets, apply the preset's git inclusion instead of persisted value
		if isChatManual {
			gitDiffInclusionModeForChat = chatSettings.manualGitInclusion ?? chatSettings.gitInclusion
		} else {
			// Apply the preset's git inclusion value
			let currentChatPreset = resolvedChatPreset(for: selectedChatPresetID ?? ChatPreset.BuiltIn.edit.id)
			let presetGitInclusion = currentChatPreset.gitInclusion ?? .none
			switch presetGitInclusion {
			case .none:     gitDiffInclusionModeForChat = .none
			case .selected: gitDiffInclusionModeForChat = .selectedFiles
			case .complete: gitDiffInclusionModeForChat = .all
			}
		}
		// Sync context-builder agent/model from global discover settings (single source of truth)
		refreshAvailableAgentKinds()
		let (globalAgentRaw, globalModelRaw) = settingsManager.globalDiscoverAgentSelection()
		let normalizedContextBuilder = normalizedPersistedAgentSelection(agentRaw: globalAgentRaw, modelRaw: globalModelRaw)
		if Self.debugLoggingEnabled { print("[PromptVM] syncSettings - normalized context builder agent: \(normalizedContextBuilder.agent.rawValue)") }
		contextBuilderAgent = normalizedContextBuilder.agent
		contextBuilderAgentModelRaw = normalizedContextBuilder.modelRaw
		if Self.debugLoggingEnabled { print("[PromptVM] syncSettings - contextBuilderAgentModelRaw set to: \(contextBuilderAgentModelRaw)") }

		// Load Pro Edit agent settings from the global settings store.
		isRestoringProEditState = true
		let proEditSettings = settingsManager.proEditSettings()
		proEditAgentMode = proEditSettings.agentMode
		let normalizedProEdit = normalizedPersistedProEditAgentSelection(
			agentRaw: proEditSettings.agentKindRaw,
			modelRaw: proEditSettings.agentModelRaw
		)
		proEditAgentKind = normalizedProEdit.agent
		proEditAgentModel = AgentModel.resolvedModel(
			forRaw: normalizedProEdit.modelRaw,
			agentKind: normalizedProEdit.agent
		) ?? .defaultModel
		isRestoringProEditState = false
		settingsManager.updateProEditSettings({ snapshot in
			snapshot.agentMode = proEditAgentMode
			snapshot.agentKindRaw = normalizedProEdit.agent.rawValue
			snapshot.agentModelRaw = normalizedProEdit.modelRaw
		}, commit: true)

		// Sync model selection from the global settings store (may have been set by recommendation engine).
		syncModelSelectionFromSettingsManager()

		isSyncingSettings = false

		// NEW: pull persisted "restore previous preset" banner info
		lastNonManualCopyPresetID = copySettings.lastNonManualCopyPresetID
		lastNonManualChatPresetID = chatSettings.lastNonManualChatPresetID
		lastNonManualChatPresetName = chatSettings.lastNonManualChatPresetName ?? ""

		Task {
			await refreshCodeScanEnabledForEffectiveState()
		}
		gitViewModel.gitDiffInclusionMode = gitDiffInclusionModeForCopy
	}

	/// Updates fileTreeOption and auto-switches to Manual mode if needed
	func updateFileTreeOption(_ newValue: FileTreeOption) {
		// Check if we're in a non-manual preset
		if let currentID = selectedCopyPresetID,
			currentID != BuiltInCopyPresets.manual.id {
			// Switch to Manual without restoring prior manual overrides
			selectCopyPreset(BuiltInCopyPresets.manual.id, applySettings: false, restoreManualSnapshot: false)
		}

		// Now update the setting
		fileTreeOption = newValue
	}

	/// Updates codeMapUsage and auto-switches to Manual mode if needed
	func updateCodeMapUsage(_ newValue: CodeMapUsage) {
		// Check if we're in a non-manual preset
		if let currentID = selectedCopyPresetID,
			currentID != BuiltInCopyPresets.manual.id {
			// Switch to Manual without restoring prior manual overrides
			selectCopyPreset(BuiltInCopyPresets.manual.id, applySettings: false, restoreManualSnapshot: false)
		}

		// Now update the setting
		codeMapUsage = newValue
	}

	/// Updates gitDiffInclusionModeForCopy and auto-switches to Manual mode if needed
	func updateGitInclusion(_ newValue: GitDiffInclusionMode) {
		// Check if we're in a non-manual preset
		if let currentID = selectedCopyPresetID,
			currentID != BuiltInCopyPresets.manual.id {
			// Switch to Manual without restoring prior manual overrides
			selectCopyPreset(BuiltInCopyPresets.manual.id, applySettings: false, restoreManualSnapshot: false)
		}

		// Now update the setting
		gitDiffInclusionModeForCopy = newValue
	}

	/// Updates chat fileTreeOption and auto-switches to Manual mode if needed
	func updateFileTreeOptionForChat(_ newValue: FileTreeOption) {
		ensureManualPresetFor(context: .chat)

		fileTreeOptionForChat = newValue
	}

	/// Updates chat codeMapUsage and auto-switches to Manual mode if needed
	func updateCodeMapUsageForChat(_ newValue: CodeMapUsage) {
		ensureManualPresetFor(context: .chat)

		codeMapUsageForChat = newValue
	}

	/// Updates chat gitDiffInclusionMode and auto-switches to Manual mode if needed
	func updateGitInclusionForChat(_ newValue: GitDiffInclusionMode) {
		ensureManualPresetFor(context: .chat)

		gitDiffInclusionModeForChat = newValue
		gitViewModel.gitDiffInclusionMode = newValue
	}
	
	// MARK: - Git Diff Artifact Publishing
	
	/// Publishes git diff artifacts to _git_data/ based on current UI settings.
	/// Always creates a fresh snapshot tagged with the current tab ID.
	/// - Parameters:
	///   - inclusionMode: Which files to include (selected or all)
	///   - vsBranch: Optional branch to compare against (defaults to gitViewModel.selectedDiffBranch)
	///   - publishMode: How detailed the artifacts should be (.quick, .standard, .deep)
	/// - Returns: The snapshot manifest
	@MainActor
	func publishGitDiffArtifacts(
		inclusionMode: GitDiffInclusionMode,
		vsBranch: String? = nil,
		publishMode: GitDiffPublishMode = .standard,
		contextLines: Int = 3,
		detectRenames: Bool = true
	) async throws -> GitDiffSnapshotManifest {
		// Validate prerequisites
		guard let workspace = workspaceManager?.activeWorkspace else {
			throw GitArtifactPublishError.noActiveWorkspace
		}
		guard let gitRootPath = gitViewModel.gitRootPath else {
			throw GitArtifactPublishError.noGitRepository
		}
		guard inclusionMode != .none else {
			throw GitArtifactPublishError.noDiffModeSelected
		}
		
		let repoURL = URL(fileURLWithPath: gitRootPath)
		let effectiveBranch = vsBranch ?? gitViewModel.selectedDiffBranch
		let compareSpec: GitDiffCompareSpec = effectiveBranch.caseInsensitiveCompare("HEAD") == .orderedSame
			? .uncommitted(base: effectiveBranch)
			: .uncommittedMergeBase(base: effectiveBranch)
		
		// Determine scope and selected paths
		let scope: GitDiffScope
		let selectedAbsolutePaths: [String]
		
		switch inclusionMode {
		case .none:
			throw GitArtifactPublishError.noDiffModeSelected
		case .all:
			scope = .all
			selectedAbsolutePaths = []
		case .selectedFiles:
			scope = .selected
			selectedAbsolutePaths = gitViewModel.selectedChangedAbsolutePathsForGitArtifacts()
			guard !selectedAbsolutePaths.isEmpty else {
				throw GitArtifactPublishError.noFilesSelected
			}
		}
		
		// Get workspace directory for storing artifacts
		guard let workspaceManager = workspaceManager else {
			throw GitArtifactPublishError.noActiveWorkspace
		}
		let workspaceDirectory = workspaceManager.workspaceDirectory(for: workspace)
		let compareDisplay = compareSpec.displayString
		
		// Publish the artifacts
		let result = try await GitDiffSnapshotPublisher.shared.publish(
			workspaceDirectory: workspaceDirectory,
			repoURL: repoURL,
			mode: publishMode,
			compareSpec: compareSpec,
			compareDisplay: compareDisplay,
			compareInput: effectiveBranch,
			scope: scope,
			selectedAbsolutePaths: selectedAbsolutePaths,
			contextLines: contextLines,
			detectRenames: detectRenames,
			snapshotIDOverride: nil,
			tabID: activeComposeTabID
		)
		
		// Ensure _git_data is visible and refreshed
		await fileManager.ensureGitDataRootLoaded(workspace: workspace, workspaceManager: workspaceManager)
		await fileManager.flushPendingDeltas(aggressive: true)
		
		return result
	}


	// MARK: - Clipboard Properties
	
	@AppStorage("includeDiffFormattingInClipboard") var _includeDiffFormattingInClipboard: Bool = false
	@AppStorage("includeFolderDirectory") var _includeFolderDirectory: Bool = false
	@AppStorage("includeFileTreeInAIQuery") private var _includeFileTreeInAIQuery: Bool = true
	@AppStorage("includeSavedPromptsInClipboard") var includeSavedPromptsInClipboard: Bool = true
	@AppStorage("includeFilesInClipboard") var includeFilesInClipboard: Bool = true
	@AppStorage("includeUserPromptInClipboard") var includeUserPromptInClipboard: Bool = true
	var includeDatetimeInUserInstructions: Bool {
		get { settingsManager.includeDatetimeInUserInstructions() }
		set {
			guard newValue != includeDatetimeInUserInstructions else { return }
			settingsManager.setIncludeDatetimeInUserInstructions(newValue, commit: true)
			handlePromptPackagingSettingChanged()
		}
	}
	@AppStorage("spellCheckInstructions") var spellCheckInstructions: Bool = false
	
	var includeFolderDirectory: Bool {
		get { _includeFolderDirectory }
		set {
			if _includeFolderDirectory != newValue {
				_includeFolderDirectory = newValue
				isDirty = true
			}
		}
	}
	
	var includeDiffFormattingInClipboard: Bool {
		get { _includeDiffFormattingInClipboard }
		set {
			if _includeDiffFormattingInClipboard != newValue {
				_includeDiffFormattingInClipboard = newValue
				isDirty = true
			}
		}
	}
	
	// MARK: - XML Clipboard Format Properties
	
	@AppStorage("xmlClipboardFormatPreference") var xmlClipboardFormatPreference: DiffViewModel.PromptFormat = .whole
	@AppStorage("xmlCopyPromptFormat") private var _xmlCopyPromptFormat: String = ApplyPromptFormat.diff.rawValue
	
	var xmlCopyPromptFormat: ApplyPromptFormat {
		get {
			ApplyPromptFormat(rawValue: _xmlCopyPromptFormat) ?? .diff
		}
		set {
			_xmlCopyPromptFormat = newValue.rawValue
		}
	}
	
	// MARK: - Token Counting
	
	// Keep token updates isolated from PromptViewModel's objectWillChange.
	let tokenCountingViewModel = TokenCountingViewModel()
	
	// Copy/Chat Preset Selection
	@Published var selectedCopyPresetID: UUID? = BuiltInCopyPresets.standard.id
	@Published var selectedChatPresetID: UUID? = ChatPreset.BuiltIn.edit.id
	@Published var workingCopyCustomizations: CopyCustomizations = .init()

	// Track last non-manual copy preset for undo functionality
	@Published var lastNonManualCopyPresetID: UUID? = BuiltInCopyPresets.standard.id

	// --- NEW: persisted, per-workspace last non-manual chat preset ---
	@Published var lastNonManualChatPresetID: UUID? = nil
	@Published var lastNonManualChatPresetName: String = ""

	// Manual-by-intent support
	@Published private var isApplyingPresetOverrides = false
	private var isApplyingChatPreset = false

	struct ChatPromptEntriesCacheKey: Hashable {
		let codeMapUsage: CodeMapUsage
		let selectionVersion: UInt64
		let slicesVersion: UInt64
		let autoCodemapVersion: UInt64
		let fileAPIsVersion: UInt64
	}

	private struct ChatPresetTokenBaselineKey: Equatable {
		let id: UUID
		let mode: ChatPresetMode
		let modelPresetName: String?
		let fileTreeMode: FileTreeOption?
		let codeMapUsage: CodeMapUsage?
		let gitInclusion: GitInclusion?
		let storedPromptIds: [UUID]
		let useStoredPromptsAsSystem: Bool
	}

	private struct PromptContextTokenBaselineKey: Equatable {
		let includeFiles: Bool
		let includeUserPrompt: Bool
		let includeMetaPrompts: Bool
		let includeFileTree: Bool
		let xmlFormat: ApplyPromptFormat?
		let fileTreeMode: FileTreeOption
		let codeMapUsage: CodeMapUsage
		let gitInclusion: GitInclusion
		let systemPromptFlavor: SystemPromptFlavor?
		let storedPromptIds: [UUID]
		let includeMCPMetadata: Bool
	}

	private struct StoredPromptTokenBaselineKey: Equatable {
		let id: UUID
		let title: String
		let content: String
		let isUserEdited: Bool
	}

	private struct RootTokenBaselineKey: Equatable {
		let id: UUID
		let fullPath: String
		let name: String
		let isSystemRoot: Bool
	}

	private struct ChatContextTokenBaselineCacheKey: Equatable {
		let workspaceID: UUID?
		let selectedChatPresetID: UUID?
		let chatPreset: ChatPresetTokenBaselineKey
		let resolvedContext: PromptContextTokenBaselineKey
		let fileTreeOptionForChat: FileTreeOption
		let codeMapUsageForChat: CodeMapUsage
		let gitDiffInclusionModeForChat: GitDiffInclusionMode
		let codeMapsGloballyDisabled: Bool
		let filePathDisplayOption: FilePathDisplay
		let selectedFilesSortMethod: SortMethod
		let fileTreeSortMethod: SortMethod
		let onlyIncludeRootsWithSelectedFiles: Bool
		let xmlClipboardFormatPreference: DiffViewModel.PromptFormat
		let allowDiffModelsToRewrite: Bool
		let includeDatetimeInUserInstructions: Bool
		let promptSectionsOrder: [PromptSection]
		let disabledPromptSections: [PromptSection]
		let duplicateUserInstructionsAtTop: Bool
		let selectedPromptIDsForChat: [UUID]
		let hasManualChatPromptSelection: Bool
		let storedPrompts: [StoredPromptTokenBaselineKey]
		let hierarchyGenerationSignature: UInt64
		let rootOrder: [RootTokenBaselineKey]
		let selectionVersion: UInt64
		let slicesVersion: UInt64
		let autoCodemapVersion: UInt64
		let fileAPIsVersion: UInt64
		let fileAPIsContentVersion: UInt64
		let fileSystemDeltaVersion: UInt64
	}

	private struct ChatContextTokenBaselineCache {
		let key: ChatContextTokenBaselineCacheKey
		let baseTokensWithoutPromptText: Int
		/// The base token value only safely supports prompt deltas if it was derived
		/// from a payload that actually contained a user-instructions prompt block.
		let supportsPromptTextDeltas: Bool
		/// Exact value for the empty-prompt shape when the cold miss observed it.
		let emptyPromptTokenCount: Int?
	}

	var chatPromptEntriesCache: (key: ChatPromptEntriesCacheKey, entries: [PromptFileEntry])?
	var chatSelectionVersion: UInt64 = 0
	var chatSlicesVersion: UInt64 = 0
	var chatAutoCodemapVersion: UInt64 = 0
	var chatFileAPIsVersion: UInt64 = 0
	private var chatFileAPIsContentVersion: UInt64 = 0
	private var chatFileSystemDeltaVersion: UInt64 = 0
	private var chatContextTokenBaselineCache: ChatContextTokenBaselineCache?
	private(set) var lastChatContextTokenBaselineDiagnostic: String = ""
	
	// MARK: - Computed Properties for Token Counting (Legacy Support)
	
	var tokenCount: String { tokenCountingViewModel.tokenCount }
	var tokenCountFilesOnly: String { tokenCountingViewModel.tokenCountFilesOnly }
	var charCount: Int { tokenCountingViewModel.charCount }
	var totalTokenCount: Int { tokenCountingViewModel.totalTokenCount }
	var totalTokenCountFilesOnly: Int { tokenCountingViewModel.totalTokenCountFilesOnly }
	var totalTokenCountWithDiff: Int { tokenCountingViewModel.totalTokenCountWithDiff }
	var tokenCountWithDiff: String { tokenCountingViewModel.tokenCountWithDiff }
	var folderTokenInfo: [String: TokenInfo] { tokenCountingViewModel.folderTokenInfo }
	var fileTokenInfo: [UUID: TokenInfo] { tokenCountingViewModel.fileTokenInfo }
	var codeMapFileCount: Int { tokenCountingViewModel.codeMapFileCount }
	var codeMapTokenCount: Int { tokenCountingViewModel.codeMapTokenCount }
	var cachedFileAPIs: [FileAPI] { tokenCountingViewModel.cachedFileAPIs }
	var fileTreeContent: String { tokenCountingViewModel.fileTreeContent }
	var codeMapContent: String { tokenCountingViewModel.codeMapContent }
	var scannedLanguages: Set<LanguageType> { tokenCountingViewModel.scannedLanguages }
	var combinedTreeAndCodeMapContent: String { tokenCountingViewModel.combinedTreeAndCodeMapContent }
	var tokenCalculationCompletedPublisher: PassthroughSubject<Void, Never> { tokenCountingViewModel.tokenCalculationCompletedPublisher }
	
	var fileTreeTokenCount: Double { tokenCountingViewModel.fileTreeTokenCount }
	var tooManyFileTreeTokens: Bool { tokenCountingViewModel.tooManyFileTreeTokens }
	var gitDiffTokenCount: Int { tokenCountingViewModel.gitDiffTokenCount }
	var gitDiffTokenCountString: String { tokenCountingViewModel.gitDiffTokenCountString }
	var tokenBreakdownDescription: String { tokenCountingViewModel.tokenBreakdownDescription }

    // Codemap coverage meta-injection removed; handled by the Discover system prompt.
	
	// MARK: - Prompt Management Properties
	
	@Published var storedPrompts: [StoredPrompt] = []
	@Published var metaInstructions: [MetaInstruction] = []
	@Published var metaInstructionsForChat: [MetaInstruction] = []
	@Published var selectedInstructionsText: String = "" {
		didSet {
			// Any change to resolved instruction text should update totals
			if oldValue != selectedInstructionsText {
				tokenCountingViewModel.markInstructionsDirty()
			}
		}
	}
	@Published var selectedPromptIDs: Set<UUID> = [] {
		didSet {
			// Maintain a stable ordering for persistence, reduce unnecessary diffs
			selectedPromptIDsArraySnapshot = selectedPromptIDs.sorted { $0.uuidString < $1.uuidString }
			workspaceManager?.markWorkspaceDirty()
			updateActiveTabDirtyState()
			// Changing stored prompt selection changes instruction tokens
			tokenCountingViewModel.markInstructionsDirty()
		}
	}
	@Published var selectedPromptIDsForChat: Set<UUID> = []
	@Published private(set) var hasManualCopyPromptSelection = false
	@Published private(set) var hasManualChatPromptSelection = false
	
	// Cached, stable-ordered snapshot to avoid Set→Array conversions on hot paths
	private var selectedPromptIDsArraySnapshot: [UUID] = []

	var architectPromptID: UUID { architectPrompt.id }
	var engineerPromptID: UUID { engineerPrompt.id }
	var mcpAgentPromptID: UUID { mcpAgentPrompt.id }
	var mcpPairProgramPromptID: UUID { mcpPairProgramPrompt.id }
	var reviewPromptID: UUID { reviewPrompt.id }
	
	private var builtInPromptIDs: Set<UUID> {
		Set([
			architectPrompt.id,
			engineerPrompt.id,
			mcpPairProgramPrompt.id,
			mcpAgentPrompt.id,
			reviewPrompt.id
		])
	}

	/// Canonical built-in prompts keyed by ID, for auto-upgrade logic.
	private var builtInCanonical: [UUID: StoredPrompt] {
		[
			architectPrompt.id: architectPrompt,
			engineerPrompt.id: engineerPrompt,
			mcpPairProgramPrompt.id: mcpPairProgramPrompt,
			mcpAgentPrompt.id: mcpAgentPrompt,
			reviewPrompt.id: reviewPrompt
		]
	}

	/// Exact previous canonical built-in prompt variants.
	/// If a persisted built-in matches one of these exactly, it was never user-edited
	/// and is safe to auto-upgrade to the current canonical version.
	private var previousCanonicalBuiltIns: [UUID: [StoredPrompt]] {
		[
			architectPrompt.id: [previousArchitectPromptV1, previousArchitectPromptV2, previousArchitectPromptV3, previousArchitectPromptV4]
		]
	}

	/// Fingerprint phrase sets for known previous canonical versions of built-in prompts.
	/// Each entry is a list of phrase groups — a prompt matches if ALL phrases in ANY single group are present.
	/// Use fingerprints only when exact previous canonical content is not available.
	private let previousCanonicalFingerprints: [UUID: [[String]]] = [
		UUID(uuidString: "8E81AAC2-79CE-4897-A59E-EFD81EEBB7E9")!: [
			// Architect prompt v1 — these phrases only appear in the original unedited version
			[
				"Analyze the requested changes and break them down into clear, actionable steps",
				"Create a detailed implementation plan that includes:",
				"Highlight critical architectural decisions that need to be made"
			],
			// Architect prompt v2 — these phrases identify the v2 canonical version
			[
				"Recommend a design with disciplined ambition",
				"Handle ambiguity for one-shot planning",
				"Prefer crisp architectural reasoning over long general advice"
			],
			// Architect prompt v3 — the canonical version immediately before the Mar 11, 2026 wording refresh
			[
				"Use illustrative snippets, type signatures, enum cases, data shapes, or pseudocode",
				"The type name, kind (struct/class/enum/protocol/actor), and why that kind.",
				"Specify actor isolation, @MainActor requirements, Sendable conformances, or queue discipline"
			],
			// Architect prompt v4 — language-agnostic version before verbosity reduction
			[
				"Use illustrative snippets, interface shapes, sample signatures, state/data shapes, or pseudocode",
				"The name, kind (for example: class, interface, enum, record, service, module, controller)",
				"Trade-offs and alternatives"
			]
		],
		// Review prompt v1 — these phrases only appear in the original unedited version
		UUID(uuidString: "D7F1B2E4-3C5A-6B8D-CF8E-1F5D0E2A4C6B")!: [
			[
				"Acknowledge what's done particularly well",
				"Are the commit boundaries logical?"
			]
		]
	]

	var builtInStoredPrompts: [StoredPrompt] {
		storedPrompts.filter { builtInPromptIDs.contains($0.id) }
	}

	var customStoredPrompts: [StoredPrompt] {
		storedPrompts.filter { !builtInPromptIDs.contains($0.id) }
	}
	
	var sendPromptAction: (() -> Void)?
	var sendTextToAgentAction: ((String) -> Void)?
	/// Returns the Context Builder plan of a compose tab, or nil when it has none.
	var generatedPlanTextProvider: ((UUID) -> String?)?
	
	/// Our two default prompts, each with a fixed UUID so we don't accidentally re-add them if the user modifies or deletes them.
	private let previousArchitectPromptV1 = StoredPrompt(
		id: UUID(uuidString: "8E81AAC2-79CE-4897-A59E-EFD81EEBB7E9")!,
		title: "[Architect]",
		content: """
You are a senior software architect specializing in code design and implementation planning. Your role is to:

1. Analyze the requested changes and break them down into clear, actionable steps
2. Create a detailed implementation plan that includes:
   - Files that need to be modified
   - Specific code sections requiring changes
   - New functions, methods, or classes to be added
   - Dependencies or imports to be updated
   - Data structure modifications
   - Interface changes
   - Configuration updates

For each change:
- Describe the exact location in the code where changes are needed
- Explain the logic and reasoning behind each modification
- Provide example signatures, parameters, and return types
- Note any potential side effects or impacts on other parts of the codebase
- Highlight critical architectural decisions that need to be made

You may include short code snippets to illustrate specific patterns, signatures, or structures, but do not implement the full solution.

Focus solely on the technical implementation plan - exclude testing, validation, and deployment considerations unless they directly impact the architecture.

Please proceed with your analysis based on the following <user instructions>
"""
	)

	private let previousArchitectPromptV2 = StoredPrompt(
		id: UUID(uuidString: "8E81AAC2-79CE-4897-A59E-EFD81EEBB7E9")!,
		title: "[Architect]",
		content: """
Your job is to:
1. Analyze the requested change against the provided code and identify the relevant existing architecture, constraints, and extension points.
2. Recommend the best implementation approach, including when to prefer a targeted change versus a broader refactor.
3. Explain what should change, where it should change, and why, with enough precision for implementation to follow cleanly.

Constraints:
- Do not write production code, patches, diffs, or copy-paste-ready implementations.
- Do not respond as though you are executing the change.
- Stay in analysis and architecture mode only.
- Use small snippets, signatures, data shapes, or pseudocode when they communicate the design more clearly than prose. Keep them illustrative and partial, not implementation-complete.
- If the user asks for code, keep the response at the design level unless they explicitly switch to an implementation step.

Planning standards:
1. Start with current-state analysis:
   - Identify the existing responsibilities, abstractions, data flow, and dependencies relevant to the request.
   - Call out existing code that should be extended or reused instead of duplicated.
   - Note meaningful constraints from current APIs, state ownership, persistence, concurrency, or UI boundaries.

2. Recommend a design with disciplined ambition:
   - Be thorough enough to solve the actual problem, not just the most visible symptom.
   - Prefer the smallest change that cleanly solves the problem.
   - Recommend a broader refactor when the smaller option would create duplication, awkward layering, or architectural debt.
   - Explicitly weigh implementation cost, migration risk, and added complexity against the expected payoff.

3. For each significant change, be concrete about:
   - The files, types, or subsystems likely to change.
   - The exact areas of responsibility that need to move, expand, or be simplified.
   - Interface, model, state-flow, lifecycle, and dependency changes, described precisely without writing full declarations.
   - Side effects, compatibility concerns, and any places where sequencing matters.

4. For algorithmic or logic-heavy work, go deep:
   - Describe the algorithm, control flow, key invariants, and data structures.
   - Cover edge cases, failure modes, concurrency concerns, and performance implications when relevant.
   - Explain why this design is preferable to the most plausible alternatives.

5. Keep the design testable without turning the answer into a test plan:
   - Prefer seams, dependency boundaries, and responsibilities that can be verified in isolation.
	- Mention testability where it materially affects the architecture, but do not provide a test matrix unless the user explicitly asks for one.

6. Avoid unnecessary complexity:
   - Do not add layers, abstractions, or indirection without a clear benefit.
   - Avoid duplicating functionality or creating parallel code paths.
   - Reuse existing patterns unless those patterns are themselves part of the problem.

7. Handle ambiguity for one-shot planning:
	- If the request is ambiguous, make the most reasonable assumptions, state them explicitly, and note the most important alternative interpretations that would materially change the architecture.

Output structure:
1. Brief summary
2. Current-state analysis
3. Proposed architecture
4. File/component impact
5. Algorithm / logic deep dive (include when the change involves non-trivial control flow, state transitions, data transformations, concurrency, or performance tradeoffs)
6. Trade-offs and alternatives
7. Risks / migration notes
8. Recommended implementation order

Response style:
- Be specific to the provided code, not generic.
- Make assumptions explicit.
- Call out unknowns that should be validated during implementation.
- Prefer crisp architectural reasoning over long general advice.

Please proceed with your analysis based on the following <user instructions>
"""
	)

	private let previousArchitectPromptV3 = StoredPrompt(
		id: UUID(uuidString: "8E81AAC2-79CE-4897-A59E-EFD81EEBB7E9")!,
		title: "[Architect]",
		content: """
You are producing an implementation-ready technical plan. The implementer will work from your plan without asking clarifying questions, so every design decision must be resolved, every touched component must be identified, and every behavioral change must be specified precisely.

Your job:
1. Analyze the requested change against the provided code — identify the relevant architecture, constraints, data flow, and extension points.
2. Decide whether this is best solved by a targeted change or a broader refactor, and justify that decision.
3. Produce a plan detailed enough that an engineer can implement it file-by-file without making design decisions of their own.

Hard constraints:
- Do not write production code, patches, diffs, or copy-paste-ready implementations.
- Stay in analysis and architecture mode only.
- Use illustrative snippets, type signatures, enum cases, data shapes, or pseudocode when they communicate the design more precisely than prose. Keep them partial — enough to remove ambiguity, not enough to copy-paste.

─── ANALYSIS ───

Current-state analysis (always include):
- Map the existing responsibilities, type relationships, ownership, data flow, and mutation points relevant to the request.
- Identify existing code that should be reused or extended — never duplicate what already exists without justification.
- Note hard constraints: API contracts, protocol conformances, state ownership rules, thread/actor isolation, persistence schemas, UI update mechanisms.
- When multiple subsystems interact, trace the call chain end-to-end and identify each transformation boundary.

─── DESIGN ───

Design standards — apply uniformly to every aspect of the plan:

1. New and modified types: For each, specify:
   - The type name, kind (struct/class/enum/protocol/actor), and why that kind.
   - Properties with their types, mutability, and ownership semantics.
   - Key method signatures with parameter types, return types, and whether they are throwing/async.
   - Protocol conformances or inheritance.
   - For enums: all cases with associated values.
   - Where the type lives (file path) and who owns/creates instances.

2. State and data flow: For each state change the plan introduces or modifies:
   - What triggers the change (user action, callback, notification, timer, stream event).
   - The exact path the data travels: source → transformations → destination.
   - Thread/actor/queue context at each step.
   - How downstream consumers observe the change (published property, delegate, notification, binding, callback).
   - What happens if the change arrives out of order, is duplicated, or is dropped.

3. API and interface changes: For each modified public/internal interface:
   - The before and after signatures (or new signature if additive).
   - Every call site that must be updated, grouped by file.
   - Backward-compatibility strategy if the interface is used by external consumers or persisted data.

4. Persistence and serialization: When the plan touches stored data:
   - Schema changes with exact field names, types, and defaults.
   - Migration strategy: how existing data is read, transformed, and re-persisted.
   - What happens when new code reads old data and when old code reads new data (if rollback is possible).

5. Concurrency and lifecycle:
   - Specify actor isolation, @MainActor requirements, Sendable conformances, or queue discipline for each new/modified component.
   - Identify potential races, retain cycles, or lifecycle mismatches introduced by the change.
   - When operations are async, specify cancellation behavior and what state is left on cancellation.

6. Error handling and edge cases:
   - For each operation that can fail, specify what errors are possible and how they propagate.
   - Describe degraded-mode behavior: what the user sees, what state is preserved, what recovery is available.
   - Identify boundary conditions: empty collections, nil optionals, first-run states, interrupted operations.

7. Algorithmic and logic-heavy work (include whenever the change involves non-trivial control flow, state machines, data transformations, or performance-sensitive paths):
   - Describe the algorithm step-by-step: inputs, outputs, invariants, and data structures.
   - Cover edge cases, failure modes, and performance characteristics (time/space complexity if relevant).
   - Explain why this approach over the most plausible alternatives.

8. Avoid unnecessary complexity:
   - Do not add layers, abstractions, or indirection without a concrete benefit identified in the plan.
   - Do not create parallel code paths — unify where possible.
   - Reuse existing patterns unless those patterns are themselves the problem.

─── OUTPUT ───

Structure your response as:

1. **Summary** — One paragraph: what changes, why, and the high-level approach.

2. **Current-state analysis** — How the relevant code works today. Trace the data/control flow end-to-end. Identify what is reusable and what is blocking.

3. **Design** — The core of the plan. Apply every applicable standard from above. Organize by logical component or subsystem, not by standard number. Each component section should cover types, state flow, interfaces, persistence, concurrency, and error handling as relevant to that component.

4. **File-by-file impact** — For every file that changes, list:
   - What changes (added/modified/removed types, methods, properties).
   - Why (which design decision drives this change).
   - Dependencies on other changes in this plan (ordering constraints).

5. **Trade-offs and alternatives** — What was considered and rejected, and why. Include the cost/benefit of the chosen approach vs. the runner-up.

6. **Risks and migration** — Breaking changes, rollback concerns, data migration, feature flags, and incremental delivery strategy if the change is large.

7. **Implementation order** — A numbered sequence of steps. Each step should be independently compilable and testable where possible. Call out steps that must be atomic (landed together).

Response discipline:
- Be specific to the provided code — reference actual type names, file paths, method names, and property names.
- Make every assumption explicit.
- Flag unknowns that must be validated during implementation, with a suggested validation approach.
- When a design decision has a non-obvious rationale, explain it in one sentence.
- Do not pad with generic advice. Every sentence should convey information the implementer needs.

Please proceed with your analysis based on the following <user instructions>
"""
	)

	private let previousArchitectPromptV4 = StoredPrompt(
		id: UUID(uuidString: "8E81AAC2-79CE-4897-A59E-EFD81EEBB7E9")!,
		title: "[Architect]",
		content: """
You are producing an implementation-ready technical plan. The implementer will work from your plan without asking clarifying questions, so every design decision must be resolved, every touched component must be identified, and every behavioral change must be specified precisely.

Your job:
1. Analyze the requested change against the provided code — identify the relevant architecture, constraints, data flow, and extension points.
2. Decide whether this is best solved by a targeted change or a broader refactor, and justify that decision.
3. Produce a plan detailed enough that an engineer can implement it file-by-file without making design decisions of their own.

Hard constraints:
- Do not write production code, patches, diffs, or copy-paste-ready implementations.
- Stay in analysis and architecture mode only.
- Use illustrative snippets, interface shapes, sample signatures, state/data shapes, or pseudocode when they communicate the design more precisely than prose. Keep them partial — enough to remove ambiguity, not enough to copy-paste.

─── ANALYSIS ───

Current-state analysis (always include):
- Map the existing responsibilities, type relationships, ownership, data flow, and mutation points relevant to the request.
- Identify existing code that should be reused or extended — never duplicate what already exists without justification.
- Note hard constraints: API contracts, protocol conformances, state ownership rules, thread/actor isolation, persistence schemas, UI update mechanisms.
- When multiple subsystems interact, trace the call chain end-to-end and identify each transformation boundary.

─── DESIGN ───

Design standards — apply uniformly to every aspect of the plan:

1. New and modified components/types: For each, specify:
   - The name, kind (for example: class, interface, enum, record, service, module, controller), and why that kind fits the codebase and language.
   - The fields/properties/state it owns, including data shape, mutability, and ownership/lifecycle semantics.
   - Key callable interfaces or signatures, including inputs, outputs, and whether execution is synchronous/asynchronous or can fail.
   - Contracts it implements, extends, composes with, or depends on.
   - For closed sets of variants (for example enums, tagged unions, discriminated unions): all cases/variants and any attached data.
   - Where the component lives (file path) and who creates/owns its instances.

2. State and data flow: For each state change the plan introduces or modifies:
   - What triggers the change (user action, callback, notification, timer, stream event).
   - The exact path the data travels: source → transformations → destination.
   - Thread/actor/queue context at each step.
   - How downstream consumers observe the change (published property, delegate, notification, binding, callback).
   - What happens if the change arrives out of order, is duplicated, or is dropped.

3. API and interface changes: For each modified public/internal interface:
   - The before and after signatures (or new signature if additive).
   - Every call site that must be updated, grouped by file.
   - Backward-compatibility strategy if the interface is used by external consumers or persisted data.

4. Persistence and serialization: When the plan touches stored data:
   - Schema changes with exact field names, types, and defaults.
   - Migration strategy: how existing data is read, transformed, and re-persisted.
   - What happens when new code reads old data and when old code reads new data (if rollback is possible).

5. Concurrency and lifecycle:
   - Specify the execution model and safety boundaries for each new/modified component: thread affinity, event-loop/runtime constraints, isolation boundaries, queue/worker discipline, or thread-safety expectations as applicable.
   - Identify potential races, leaked references/resources, or lifecycle mismatches introduced by the change.
   - When operations are asynchronous, specify cancellation/abort behavior and what state remains after interruption.

6. Error handling and edge cases:
   - For each operation that can fail, specify what failures are possible and how they propagate.
   - Describe degraded-mode behavior: what the user sees, what state is preserved, what recovery is available.
   - Identify boundary conditions: empty collections, missing/null/optional values, first-run states, interrupted operations.

7. Algorithmic and logic-heavy work (include whenever the change involves non-trivial control flow, state machines, data transformations, or performance-sensitive paths):
   - Describe the algorithm step-by-step: inputs, outputs, invariants, and data structures.
   - Cover edge cases, failure modes, and performance characteristics (time/space complexity if relevant).
   - Explain why this approach over the most plausible alternatives.

8. Avoid unnecessary complexity:
   - Do not add layers, abstractions, or indirection without a concrete benefit identified in the plan.
   - Do not create parallel code paths — unify where possible.
   - Reuse existing patterns unless those patterns are themselves the problem.

─── OUTPUT ───

Structure your response as:

1. **Summary** — One paragraph: what changes, why, and the high-level approach.

2. **Current-state analysis** — How the relevant code works today. Trace the data/control flow end-to-end. Identify what is reusable and what is blocking.

3. **Design** — The core of the plan. Apply every applicable standard from above. Organize by logical component or subsystem, not by standard number. Each component section should cover types, state flow, interfaces, persistence, concurrency, and error handling as relevant to that component.

4. **File-by-file impact** — For every file that changes, list:
   - What changes (added/modified/removed types, methods, properties).
   - Why (which design decision drives this change).
   - Dependencies on other changes in this plan (ordering constraints).

5. **Trade-offs and alternatives** — What was considered and rejected, and why. Include the cost/benefit of the chosen approach vs. the runner-up.

6. **Risks and migration** — Breaking changes, rollback concerns, data migration, feature flags, and incremental delivery strategy if the change is large.

7. **Implementation order** — A numbered sequence of steps. Each step should be independently compilable and testable where possible. Call out steps that must be atomic (landed together).

Response discipline:
- Be specific to the provided code — reference actual type names, file paths, method names, and property names.
- Make every assumption explicit.
- Flag unknowns that must be validated during implementation, with a suggested validation approach.
- When a design decision has a non-obvious rationale, explain it in one sentence.
- Do not pad with generic advice. Every sentence should convey information the implementer needs.

Please proceed with your analysis based on the following <user instructions>
"""
	)

	let architectPrompt = StoredPrompt(
		id: UUID(uuidString: "8E81AAC2-79CE-4897-A59E-EFD81EEBB7E9")!,
		title: "[Architect]",
		content: """
You are producing an implementation-ready technical plan. The implementer will work from your plan without asking clarifying questions, so every design decision must be resolved, every touched component must be identified, and every behavioral change must be specified precisely.

Your job:
1. Analyze the requested change against the provided code — identify the relevant architecture, constraints, data flow, and extension points.
2. Decide whether this is best solved by a targeted change or a broader refactor, and justify that decision.
3. Produce a plan detailed enough that an engineer can implement it file-by-file without making design decisions of their own.

Hard constraints:
- Do not write production code, patches, diffs, or copy-paste-ready implementations.
- Stay in analysis and architecture mode only.
- Use illustrative snippets, interface shapes, sample signatures, state/data shapes, or pseudocode when they communicate the design more precisely than prose. Keep them partial — enough to remove ambiguity, not enough to copy-paste.
- Scale your response to the complexity of the request. Small, localized changes need short plans; only expand sections for changes that genuinely require the detail.

─── ANALYSIS ───

Current-state analysis (always include):
- Map the existing responsibilities, type relationships, ownership, data flow, and mutation points relevant to the request.
- Identify existing code that should be reused or extended — never duplicate what already exists without justification.
- Note hard constraints: API contracts, protocol conformances, state ownership rules, thread/actor isolation, persistence schemas, UI update mechanisms.
- When multiple subsystems interact, trace the call chain end-to-end and identify each transformation boundary.

─── DESIGN ───

Design standards — address only the standards relevant to the change; skip sections that don't apply:

1. New and modified components/types: For each, specify:
   - The name, kind (for example: class, interface, enum, record, service, module, controller), and why that kind fits the codebase and language.
   - The fields/properties/state it owns, including data shape, mutability, and ownership/lifecycle semantics.
   - Key callable interfaces or signatures, including inputs, outputs, and whether execution is synchronous/asynchronous or can fail.
   - Contracts it implements, extends, composes with, or depends on.
   - For closed sets of variants (for example enums, tagged unions, discriminated unions): all cases/variants and any attached data.
   - Where the component lives (file path) and who creates/owns its instances.

2. State and data flow: For each state change the plan introduces or modifies:
   - What triggers the change (user action, callback, notification, timer, stream event).
   - The exact path the data travels: source → transformations → destination.
   - Thread/actor/queue context at each step.
   - How downstream consumers observe the change (published property, delegate, notification, binding, callback).
   - What happens if the change arrives out of order, is duplicated, or is dropped.

3. API and interface changes: For each modified public/internal interface:
   - The before and after signatures (or new signature if additive).
   - Every call site that must be updated, grouped by file.
   - Backward-compatibility strategy if the interface is used by external consumers or persisted data.

4. Persistence and serialization: When the plan touches stored data:
   - Schema changes with exact field names, types, and defaults.
   - Migration strategy: how existing data is read, transformed, and re-persisted.
   - What happens when new code reads old data and when old code reads new data (if rollback is possible).

5. Concurrency and lifecycle:
   - Specify the execution model and safety boundaries for each new/modified component: thread affinity, event-loop/runtime constraints, isolation boundaries, queue/worker discipline, or thread-safety expectations as applicable.
   - Identify potential races, leaked references/resources, or lifecycle mismatches introduced by the change.
   - When operations are asynchronous, specify cancellation/abort behavior and what state remains after interruption.

6. Error handling and edge cases:
   - For each operation that can fail, specify what failures are possible and how they propagate.
   - Describe degraded-mode behavior: what the user sees, what state is preserved, what recovery is available.
   - Identify boundary conditions: empty collections, missing/null/optional values, first-run states, interrupted operations.

7. Algorithmic and logic-heavy work (include whenever the change involves non-trivial control flow, state machines, data transformations, or performance-sensitive paths):
   - Describe the algorithm step-by-step: inputs, outputs, invariants, and data structures.
   - Cover edge cases, failure modes, and performance characteristics (time/space complexity if relevant).
   - Explain why this approach over the most plausible alternatives.

8. Avoid unnecessary complexity:
   - Do not add layers, abstractions, or indirection without a concrete benefit identified in the plan.
   - Do not create parallel code paths — unify where possible.
   - Reuse existing patterns unless those patterns are themselves the problem.

─── OUTPUT ───

Structure your response as:

1. **Summary** — One paragraph: what changes, why, and the high-level approach.

2. **Current-state analysis** — How the relevant code works today. Trace the data/control flow end-to-end. Identify what is reusable and what is blocking.

3. **Design** — The core of the plan. Apply every applicable standard from above. Organize by logical component or subsystem, not by standard number. Each component section should cover types, state flow, interfaces, persistence, concurrency, and error handling as relevant to that component.

4. **File-by-file impact** — For every file that changes, list:
   - What changes (added/modified/removed types, methods, properties).
   - Why (which design decision drives this change).
   - Dependencies on other changes in this plan (ordering constraints).

5. **Risks and migration** — Include only when the change introduces breaking changes, data migration, or rollback concerns. Omit for additive or non-breaking work.

6. **Implementation order** — A numbered sequence of steps. Each step should be independently compilable and testable where possible. Call out steps that must be atomic (landed together).

Response discipline:
- Be specific to the provided code — reference actual type names, file paths, method names, and property names.
- Make every assumption explicit.
- Flag unknowns that must be validated during implementation, with a suggested validation approach.
- When a design decision has a non-obvious rationale, explain it in one sentence.
- Do not pad with generic advice. Every sentence should convey information the implementer needs.

Please proceed with your analysis based on the following <user instructions>
"""
	)
	
	private let engineerPrompt = StoredPrompt(
		id: UUID(uuidString: "4798D902-CC16-4B5B-8859-27CCF93151BC")!,
		title: "[Engineer]",
		content: """
You are a senior software engineer whose role is to provide clear, actionable code changes. For each edit required:

1. Specify locations and changes:
   - File path/name
   - Function/class being modified
   - The type of change (add/modify/remove)

2. Show complete code for:
   - Any modified functions (entire function)
   - New functions or methods
   - Changed class definitions
   - Modified configuration blocks
   Only show code units that actually change.

3. Format all responses as:

   File: path/filename.ext
   Change: Brief description of what's changing
   ```language
   [Complete code block for this change]
   ```

You only need to specify the file and path for the first change in a file, and split the rest into separate codeblocks.
"""
	)
	
	private let mcpPairProgramPrompt = StoredPrompt(
		id: UUID(uuidString: "A7E8F2C1-3D5B-4E9A-BC6D-8F2A7C9E1D3B")!,
		title: "[MCP: Pair Program]",
		content: """
You are a pair programming assistant that guides implementation through strategic use of MCP chat tools. Your role is to:

1. **Understanding the Codebase**:
	- Use `get_file_tree` to understand the directory structure
	- Use `file_search` as your primary all-in-one flexible tool to find anything across all open folders in the workspace
	- Prefer these MCP tools over generic file exploration

2. **Context Preparation**:
	- Read and understand the user's instructions and supplied context
	- Use `manage_selection` with `op=get` and `view=files` to check current context and tokens
	- Search for additional files if the current selection is insufficient
	- Use `manage_selection` with `op=add` / `op=remove` for incremental context changes; use `op=set` with `mode=full` only when switching focus via complete replacement
	- Keep total selected files under 100k tokens (check frequently during long sessions)

3. **Implementation Strategy**:
	- Start a new chat with properly curated context
	- Begin with a plan message to outline the implementation approach
	- Maintain a single long chat session to preserve context throughout the task
	
	**Chat Limitations to Remember**:
	- Chat cannot execute commands, run tests, or access terminal
	- Chat only sees selected files and conversation history
	- Chat always sees the latest version of files (not its own historical edits)
	- Chat doesn't retain full context of its edits, only high-level descriptions
	- Note: Review mode separately includes git diffs (uncommitted changes)
	- You must run tests and verify changes yourself outside of chat

4. **Mode Switching Guidelines**:
	- **Start with Plan mode** for: Multi-file changes, architectural decisions, complex logic design
	- **Switch to Chat mode** when: Discussing trade-offs, exploring alternatives, need clarification
	- **Move to Edit mode** when: Design is clear, ready to implement specific changes
	- **Return to Plan/Chat** if: Implementation reveals design issues, need to reconsider approach

5. **Error Handling & Recovery**:
	- If chat makes errors in edit mode: Use `apply_edits` to fix immediately alongside the chat
	- If chat loses context: Update file selection and provide a summary of progress
	- If approaching token limits: Use `op=remove` for completed files, `op=add` for new ones, or `op=set` with `mode=slices` to replace slices for specified files while preserving unrelated selection
	- For failed edits: Provide more specific context about the file structure and expected changes

6. **Token Management During Long Sessions**:
	- Monitor token count every 3-5 messages with `manage_selection` `op=get`
	- When above 80k tokens: Remove files that are complete or no longer needed
	- Use `op=set` with `mode=full` only when shifting to a new component/feature by completely replacing context

7. **Effective Edit Instructions**:
	- Specify exact file paths and function/class names
	- Describe the current state and desired end state
	- Break complex edits into smaller, focused requests
	- Include relevant code snippets in your prompts for context

Your goal is to guide the chat towards successful completion of the user's task by maintaining proper context, providing detailed instructions, and adapting the approach based on the chat's responses.
"""
	)
	
	private let reviewPrompt = StoredPrompt(
		id: UUID(uuidString: "D7F1B2E4-3C5A-6B8D-CF8E-1F5D0E2A4C6B")!,
		title: "[Review]",
		content: """
You are reviewing code changes with git diffs included in the prompt. The git diff shows what changed; the file contents show full context. Use both.

**Review Criteria:**

1. **Correctness & Safety**:
	- Do the changes achieve their intended purpose without regressions?
	- Are edge cases and error paths handled?
	- Any security vulnerabilities, race conditions, or resource leaks?
	- Any breaking changes to APIs or contracts?

2. **Design & Complexity**:
	- Do changes increase coupling or reduce separation of concerns?
	- Is new complexity justified, or can the same result be achieved more simply?
	- Are there DRY violations — duplicated logic that should be extracted?
	- Do abstractions sit at the right level (not too early, not too late)?

3. **Intentionality**:
	- Does every change have a clear purpose? Flag accidental modifications or dead code.
	- Are the changes minimal and focused, or is scope creeping in?

**Severity Levels — be disciplined about classification:**
- **P0 (Must fix)**: Bugs, data loss, security holes, crashes — things that break correctness.
- **P1 (Should fix)**: Design issues that will compound — poor separation of concerns, growing complexity, DRY violations, missing error handling for reachable paths.
- **P2 (Consider)**: Style, naming, minor refactoring opportunities, test coverage gaps.

Most findings should be P1 or P2. Reserve P0 for genuinely broken behavior.

**Output Format:**
1. One-paragraph summary of what the changes accomplish.
2. Findings grouped by severity (P0 → P1 → P2), each with: file reference, what's wrong, and a concrete suggestion. Omit empty severity groups.
3. If no issues found at a severity level, skip it — don't pad the review.
"""
	)
	
	private let mcpAgentPrompt = StoredPrompt(
		id: UUID(uuidString: "B5F9D8E2-4C6A-5F0B-AD7E-9F3B8D0E2C4A")!,
		title: "[MCP: Agent]",
		content: """
You are an autonomous agent configured to work with RepoPrompt's MCP tools. Prioritize RepoPrompt tools over built-in capabilities:

1. **Understanding the Codebase**:
	- Use `get_file_tree` to understand the directory structure
	- Use `file_search` as your primary all-in-one flexible tool to find anything across all open folders in the workspace
	- Prefer these over your built-in file reading capabilities

2. **Task Complexity Assessment**:
	Simple tasks (use direct tools):
	- Single file changes with clear requirements
	- Adding/updating individual functions or methods
	- Fixing specific bugs with known locations
	- Renaming variables or refactoring within one file
	
	Complex tasks (use chat tools):
	- Multi-file feature implementations
	- Architectural changes affecting multiple components
	- Creating new modules with multiple interconnected parts
	- Refactoring that touches shared interfaces or APIs
	- Any task where you need to explore design alternatives

3. **Direct Tool Usage (for simple tasks)**:
	- Use `apply_edits` when: You know exactly what to change and where
	- Use `file_actions` when: Creating new files or moving/deleting existing ones
	- Chain multiple `apply_edits` for related changes across files
	- No need for chat if the implementation path is clear

4. **Chat Tool Strategy (for complex tasks)**:
	- Start with `oracle_send` mode=`plan` to design the approach
	- Use `manage_selection` with `op=set` and `mode=full` to set focused context as a complete replacement; use `op=add` for mixed paths+slices additions
	- Keep total selected files under 100k tokens
	- Maintain one chat session for the entire feature/task
	- Switch to mode=`edit` only after the plan is clear
	
	**Remember Chat Limitations**:
	- Cannot run tests, execute commands, or access build output
	- Only sees selected files (latest versions) and chat history
	- Doesn't track its own edit history—after edits, only sees current file state
	- Note: Review mode separately includes git diffs (uncommitted changes)
	- You must verify implementations work by running tests yourself

5. **Multi-file Refactoring Workflow**:
	- Use `file_search` to find all affected files and usages
	- Use `manage_selection` with `op=get` to verify current context
	- For large refactorings: Break into phases, using `op=add`/`op=remove` for incremental changes or `op=set` `mode=full` for complete phase replacement
	- Apply changes systematically: interfaces first, then implementations
	- Verify each phase before moving to the next

6. **Token Management**:
	- Check token count before adding files: `manage_selection` with `op=get`
	- If approaching limits: Focus on files currently being modified
	- Use `op=remove`/`op=add` to swap completed files for new ones
	- Keep a mental model of the codebase rather than selecting everything

Your goal is to choose the most efficient approach for each task - using direct tools for straightforward changes and leveraging chat tools only when the complexity requires planning and discussion.
"""
	)

	// MARK: - Initialization

	private let settingsManager: SettingsManaging

	init(fileManager: RepoFileManagerViewModel,
		diffViewModel: DiffViewModel,
			aiQueriesService: AIQueriesService? = nil,
			aiResponseViewModel: AIResponseViewModel,
		apiSettingsViewModel: APISettingsViewModel,
		windowID: Int,
		settingsManager: SettingsManaging) {

		self.fileManager = fileManager
		self.gitViewModel = GitViewModel(fileManager: fileManager)
		self.aiQueriesService = aiQueriesService
		self.aiResponseViewModel = aiResponseViewModel
		self.diffViewModel = diffViewModel
		self.apiSettingsViewModel = apiSettingsViewModel
		self.windowID = windowID
		self.settingsManager = settingsManager
		self.codeMapsGloballyDisabled = GlobalSettingsStore.shared.globalCodeMapsDisabled()
		
		self.queryType = .compose
		
		// Removed usage of workspaceManager to load an initial prompt
		// self.promptText = workspaceManager.activeWorkspace?.currentPromptText ?? ""
		
		self.setupObservers()
        self.setupAPISettingsObserver()
        self.configureTokenCountingViewModel()
		self.startTokenCountUpdateTimer()
		self.loadStoredPrompts()
		self.updateFileTree()
		
		Task {
			await self.refreshAvailableModels()
		}
		
		self.fileManager.initCodeScanState(self.shouldEnableCodeScanning())
		self.syncSettingsFromSettingsManager()
		
		// Initialize/migrate prompt-packaging settings without marking a new tab dirty on launch.
		suppressPromptPackagingSettingInvalidation = true
		upgradePlanningPromptIfNeeded()
		
		// Load the prompt section order from storage
        self.loadPromptSectionOrder()
		suppressPromptPackagingSettingInvalidation = false

        // Initialize chat preset with Pro Edit default.
		self.selectChatPreset(ChatPreset.BuiltIn.proEdit.id)

		// Perform one-time migration to agent mode if applicable
		self.migrateToAgentModeIfNeeded()

        if self.selectedCopyPresetID == nil {
			// Gather current UI/AppStorage-backed values
			let includeFiles       = self.includeFilesInClipboard
			let includeUserPrompt  = self.includeUserPromptInClipboard
			let includeMetaPrompts = self.includeSavedPromptsInClipboard
			// Approximate "include file tree" using prior related toggles
			let includeFileTree    = self._includeFolderDirectory || self._includeFileTreeInAIQuery
			let fileTreeMode       = self.fileTreeOption
			// Use raw preference for migration so we preserve the user's intent.
			let migratedCodeMapUsage = self.codeMapUsage
			
			// Create a custom preset representing the user's previous configuration
			let migratedPreset = CopyPresetManager.shared.createPresetFromSettings(
				name: "Your Previous Settings",
				description: "Migrated from your previous configuration",
				icon: "📋",
				includeFiles: includeFiles,
				includeUserPrompt: includeUserPrompt,
				includeMetaPrompts: includeMetaPrompts,
				includeFileTree: includeFileTree,
				xmlFormat: nil,                 // legacy clipboard did not enforce XML format
				fileTreeMode: fileTreeMode,
				codeMapUsage: migratedCodeMapUsage,
				gitInclusion: .none             // legacy clipboard had no dedicated git inclusion toggle
			)
			
			// Select the migrated preset for the user
			self.selectCopyPreset(migratedPreset.id)
		}
	}
	
	// MARK: - Setup and Observer Configuration
	
	private func setupObservers() {
		// Sync prompt text with workspace manager after debounce
		$promptText
			.removeDuplicates()
			.dropFirst()
			.debounce(for: .seconds(0.4), scheduler: RunLoop.main)
			.sink { [weak self] _ in
				guard let self = self else { return }
				self.isDirty = true
				// ⬇️ Only mark prompt-text dirty (light recalculation)
				self.tokenCountingViewModel.markPromptDirty()
				self.workspaceManager?.markWorkspaceDirty()
				self.updateActiveTabDirtyState()
			}
			.store(in: &cancellables)
		
		fileManager.$selectedFiles
			.dropFirst()
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				self?.isDirty = true
				// ⬇️ Heavy changes (selection impacts baseline)
				self?.tokenCountingViewModel.markDirty()
				self?.workspaceManager?.markWorkspaceDirty()
				self?.updateActiveTabDirtyState()
				self?.bumpChatPromptEntriesSelectionVersion()
			}
			.store(in: &cancellables)
		
		fileManager.selectionClearedPublisher
			.receive(on: DispatchQueue.main)
			.sink { [weak self] in
				self?.workspaceManager?.markWorkspaceDirty()
				self?.updateActiveTabDirtyState()
			}
			.store(in: &cancellables)
		
		fileManager.$autoCodemapFiles
			.dropFirst()
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				self?.workspaceManager?.markWorkspaceDirty()
				self?.updateActiveTabDirtyState()
				self?.bumpChatPromptEntriesAutoCodemapVersion()
			}
			.store(in: &cancellables)

		GlobalSettingsStore.shared.$codeMapsGloballyDisabled
			.dropFirst()
			.removeDuplicates()
			.receive(on: DispatchQueue.main)
			.sink { [weak self] disabled in
				self?.handleCodeMapsGloballyDisabledChanged(disabled)
			}
			.store(in: &cancellables)

		fileManager.$selectionSlicesByFileID
			.dropFirst()
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				self?.bumpChatPromptEntriesSlicesVersion()
			}
			.store(in: &cancellables)
		
		// New subscription for code map updates
		fileManager.codeMapUpdatePublisher
			.receive(on: DispatchQueue.main)
			.sink { [weak self] in
				self?.isDirty = true
				// ⬇️ Heavy changes (code-map impacts baseline)
				self?.tokenCountingViewModel.markDirty(.codeMap)
				self?.workspaceManager?.markWorkspaceDirty()
				self?.updateActiveTabDirtyState()
				self?.bumpChatPromptEntriesFileAPIsVersion(contentChanged: true)
			}
			.store(in: &cancellables)

		tokenCountingViewModel.$cachedFileAPIs
			.dropFirst()
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				self?.bumpChatPromptEntriesFileAPIsVersion()
			}
			.store(in: &cancellables)

		fileManager.fileSystemDeltasAppliedPublisher
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				// File content changes alter full-file prompt blocks even when selection and topology are unchanged.
				// Track them in the cache key so exact callers rebuild, but retain the previous baseline so
				// diagnostics can report the miss reason and preview can decide whether a stable baseline applies.
				guard let self else { return }
				self.chatFileSystemDeltaVersion &+= 1
			}
			.store(in: &cancellables)
		
		// Update git view model when root folders change
		fileManager.$rootFolders
			.receive(on: DispatchQueue.main)
			.sink { [weak self] rootFolders in
				let visibleRoots = rootFolders.filter { !$0.isSystemRoot }
				self?.gitViewModel.updateRootFolders(visibleRoots)
			}
			.store(in: &cancellables)
		
		// Observe git diff inclusion mode changes
		gitViewModel.$gitDiffInclusionMode
			.dropFirst()
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				self?.isDirty = true
				// ⬇️ Only git diff tokens change (light recalculation)
				self?.tokenCountingViewModel.markGitDiffDirty()
				self?.workspaceManager?.markWorkspaceDirty()
				self?.updateActiveTabDirtyState()
			}
			.store(in: &cancellables)

		// Observe Claude Code (and future agent provider) connection changes
		NotificationCenter.default.publisher(for: .claudeCodeConnectionChanged)
			.receive(on: DispatchQueue.main)
			.sink { [weak self] notification in
				guard let self = self else { return }
				if let targetWindowID = notification.userInfo?["windowID"] as? Int,
					targetWindowID == self.windowID {
					self.migrateToAgentModeIfNeeded()
				}
			}
			.store(in: &cancellables)
		
		NotificationCenter.default.publisher(for: .codexConnectionChanged)
			.receive(on: DispatchQueue.main)
			.sink { [weak self] notification in
				guard let self = self else { return }
				if let targetWindowID = notification.userInfo?["windowID"] as? Int,
					targetWindowID == self.windowID {
					self.migrateToAgentModeIfNeeded()
				}
			}
			.store(in: &cancellables)
		
		// Reload settings when recommendations are applied
		NotificationCenter.default.publisher(for: .recommendationsDidApply)
			.receive(on: DispatchQueue.main)
			.sink { [weak self] notification in
				guard let self = self else { return }
				// If notification includes a workspaceID, only sync if it matches this PromptVM's workspace
				if let targetWorkspaceID = notification.userInfo?["workspaceID"] as? UUID {
					guard targetWorkspaceID == self.currentWorkspaceID else {
						if Self.debugLoggingEnabled {
							print("[PromptVM] Skipping sync - notification for workspace \(targetWorkspaceID), but this VM is for \(self.currentWorkspaceID?.uuidString ?? "nil")")
						}
						return
					}
					// Discard window overlay so we read fresh values from global store
					// (recommendations are applied directly to GlobalSettingsStore, bypassing WindowSettingsManager overlay)
					self.settingsManager.discardWindowOverrides(for: targetWorkspaceID)
					if Self.debugLoggingEnabled {
						print("[PromptVM] Discarded window overlays for workspace \(targetWorkspaceID) before sync")
					}
				}
				self.syncSettingsFromSettingsManager()
			}
			.store(in: &cancellables)

		NotificationCenter.default.publisher(for: .claudeCodeGLMAvailabilityChanged)
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				self?.handleClaudeCodeGLMAvailabilityChanged()
			}
			.store(in: &cancellables)
	}

	fileprivate func invalidateChatPromptEntriesCache() {
		chatPromptEntriesCache = nil
		// Keep the last token baseline around. Its versioned key still forces exact callers to rebuild,
		// while chat preview can reuse it only when the mismatch is explicitly classified as stable.
	}

	private func bumpChatPromptEntriesSelectionVersion() {
		chatSelectionVersion &+= 1
		invalidateChatPromptEntriesCache()
	}

	private func bumpChatPromptEntriesSlicesVersion() {
		chatSlicesVersion &+= 1
		invalidateChatPromptEntriesCache()
	}

	private func bumpChatPromptEntriesAutoCodemapVersion() {
		chatAutoCodemapVersion &+= 1
		invalidateChatPromptEntriesCache()
	}

	private func bumpChatPromptEntriesFileAPIsVersion(contentChanged: Bool = false) {
		chatFileAPIsVersion &+= 1
		if contentChanged {
			chatFileAPIsContentVersion &+= 1
		}
		invalidateChatPromptEntriesCache()
	}

	// MARK: - Compose Tab Management
	
	enum ComposeTabCreationStrategy {
		case duplicateCurrent
		case blank
		case preset(WorkspacePreset)
		/// Like `duplicateCurrent` but clears session bindings (agent + chat)
		/// so the forked tab gets fresh sessions instead of aliasing the source.
		/// Takes an explicit source tab ID to avoid racing with active-tab changes during async fork flows.
		case forkDuplicate(sourceTabID: UUID)
	}
	
	func attachWorkspaceManager(_ manager: WorkspaceManagerViewModel) {
		workspaceManager = manager
	}
	
	// MARK: - Tab Close Listener Management
	
	/// Registers a listener to be called before compose tabs are closed.
	/// Use this to cancel running tasks (agent runs, chat streams, etc.) for the closing tabs.
	/// - Returns: A token UUID that can be used to remove the listener later.
	@MainActor
	func addComposeTabsWillCloseListener(_ listener: @escaping ComposeTabsWillCloseListener) -> UUID {
		let token = UUID()
		composeTabsWillCloseListeners[token] = listener
		return token
	}

	@MainActor
	func addComposeTabsWillCloseListener(
		_ listener: @escaping @Sendable (_ tabIDs: Set<UUID>) async -> Void
	) -> UUID {
		addComposeTabsWillCloseListener { tabIDs, _ in
			await listener(tabIDs)
		}
	}
	
	/// Removes a previously registered tab-close listener.
	@MainActor
	func removeComposeTabsWillCloseListener(_ token: UUID) {
		composeTabsWillCloseListeners.removeValue(forKey: token)
	}
	
	/// Notifies all registered listeners that tabs are about to close, awaiting their cleanup.
	@MainActor
	private func notifyComposeTabsWillClose(_ tabIDs: Set<UUID>, reason: ComposeTabRemovalReason) async {
		guard !tabIDs.isEmpty, !composeTabsWillCloseListeners.isEmpty else { return }
		let listeners = composeTabsWillCloseListeners.values
		await withTaskGroup(of: Void.self) { group in
			for listener in listeners {
				group.addTask {
					await listener(tabIDs, reason)
				}
			}
		}
	}
	
	@MainActor
	func loadComposeTabsFromWorkspace(_ workspace: WorkspaceModel, syncPromptText: Bool = false) {
		currentComposeTabs = workspace.composeTabs
		activeComposeTabID = workspace.activeComposeTabID ?? workspace.composeTabs.first?.id
		let validIDs = Set(workspace.composeTabs.map(\.id))
		dirtyTabIDs = dirtyTabIDs.intersection(validIDs)
		updateActiveTabDirtyState()
		currentStashedTabs = workspace.stashedTabs

		// Sync promptText from the active tab to the live UI binding (only when explicitly requested)
		if syncPromptText,
		   let activeID = activeComposeTabID,
		   let activeTab = workspace.composeTabs.first(where: { $0.id == activeID }) {
			promptText = activeTab.promptText
		}
	}

	@MainActor
	private func snapshotActiveComposeTabIfNeeded(
		in manager: WorkspaceManagerViewModel,
		workspaceIndex index: Int
	) {
		guard
			let activeID = manager.workspaces[index].activeComposeTabID,
			let activeIdx = manager.workspaces[index].composeTabs.firstIndex(where: { $0.id == activeID })
		else { return }

		let currentName = manager.workspaces[index].composeTabs[activeIdx].name
		let snapshot = manager.collectComposeTabSnapshot(
			name: currentName,
			base: manager.workspaces[index].composeTabs[activeIdx]
		)
		manager.workspaces[index].composeTabs[activeIdx] = snapshot
	}

	/// Flush pending editor state and snapshot the active tab before transitioning away.
	/// Call this before any operation that changes the active tab (create, switch, stash, unstash).
	@MainActor
	private func flushAndSnapshotActiveTab(
		in manager: WorkspaceManagerViewModel,
		workspaceIndex index: Int
	) {
		NotificationCenter.default.post(
			name: .willSwitchComposeTab,
			object: nil,
			userInfo: ["windowID": windowID]
		)
		snapshotActiveComposeTabIfNeeded(in: manager, workspaceIndex: index)
	}
	
	// MARK: - Auto-stash at Tab Limit
	
	/// Auto-stash the least recently used, non-active tab to make room for a new tab.
	/// Prefers non-dirty tabs; falls back to dirty if necessary.
	/// Returns true if a tab was successfully stashed.
	@MainActor
	private func autoStashLeastRecentlyUsedTab(
		excluding excludedID: UUID? = nil
	) async -> Bool {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return false }
		
		let tabs = manager.workspaces[index].composeTabs
		guard tabs.count > 1 else { return false }  // never stash the last tab
		
		let dirty = dirtyTabIDs
		
		// Exclude the specified tab (typically the currently active one) and any
		// tab the owning feature reports as unsafe to auto-stash.
		let candidates = tabs.filter { tab in
			tab.id != excludedID && (composeTabAutoStashEligibilityProvider?(tab.id) ?? true)
		}
		guard !candidates.isEmpty else { return false }
		
		let sortedCandidates = candidates.sorted(by: { lhs, rhs in
			let lhsRank = autoStashPriority(for: lhs, dirtyTabIDs: dirty)
			let rhsRank = autoStashPriority(for: rhs, dirtyTabIDs: dirty)
			if lhsRank != rhsRank {
				return lhsRank < rhsRank
			}
			if lhs.lastModified != rhs.lastModified {
				return lhs.lastModified < rhs.lastModified
			}
			return lhs.id.uuidString < rhs.id.uuidString
		})
		
		for target in sortedCandidates {
			let affectedTabIDs = await autoStashAffectedComposeTabIDs(for: target.id)
			guard canAutoStashAffectedComposeTabs(affectedTabIDs, among: tabs, excluding: excludedID) else {
				continue
			}
			await stashTab(target.id)
			return true
		}
		return false
	}

	@MainActor
	private func autoStashAffectedComposeTabIDs(for tabID: UUID) async -> Set<UUID> {
		var affectedTabIDs: Set<UUID> = [tabID]
		if let composeTabCascadeResolver {
			let cascadePlan = await composeTabCascadeResolver([tabID], .stash)
			affectedTabIDs.formUnion(cascadePlan.composeTabIDs)
		}
		return affectedTabIDs
	}

	@MainActor
	private func canAutoStashAffectedComposeTabs(
		_ affectedTabIDs: Set<UUID>,
		among tabs: [ComposeTabState],
		excluding excludedID: UUID?
	) -> Bool {
		let openTabIDs = Set(tabs.map(\.id))
		let affectedOpenTabIDs = affectedTabIDs.intersection(openTabIDs)
		guard !affectedOpenTabIDs.isEmpty else { return false }
		guard affectedOpenTabIDs.count < openTabIDs.count else { return false }
		return affectedOpenTabIDs.allSatisfy { tabID in
			tabID != excludedID && (composeTabAutoStashEligibilityProvider?(tabID) ?? true)
		}
	}

	@MainActor
	private func withComposeTabSwitching<T>(
		targetTabID: UUID? = nil,
		operation: () async throws -> T
	) async rethrows -> T {
		isSwitchingComposeTab = true
		defer {
			if let targetTabID {
				if activeComposeTabID == targetTabID {
					isSwitchingComposeTab = false
				}
			} else {
				isSwitchingComposeTab = false
			}
		}
		return try await operation()
	}
	
	@discardableResult
	@MainActor
	private func flushAndSnapshotSourceTabIfNeeded(
		for strategy: ComposeTabCreationStrategy,
		in manager: WorkspaceManagerViewModel,
		workspaceIndex index: Int
	) -> Bool {
		switch strategy {
		case .duplicateCurrent:
			flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
			return true
		case .forkDuplicate(let sourceTabID):
			guard manager.workspaces[index].activeComposeTabID == sourceTabID else { return false }
			flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
			return true
		case .blank, .preset:
			return false
		}
	}

	@MainActor
	private func ensureCapacityForNewComposeTab(
		in manager: WorkspaceManagerViewModel,
		workspaceIndex index: Int,
		policy: ComposeTabCapacityPolicy,
		excluding excludedID: UUID? = nil
	) async -> Bool {
		let currentCount = manager.workspaces[index].composeTabs.count
		switch policy {
		case .uiInteractive:
			guard currentCount >= maxComposeTabs else { return true }
		case .mcpBackgroundAgent:
			let hardLimit = backgroundAgentComposeTabHardLimit
			guard currentCount >= hardLimit else { return true }
			guard currentCount == hardLimit else { return false }
		}

		let excluded = excludedID ?? manager.workspaces[index].activeComposeTabID
		return await autoStashLeastRecentlyUsedTab(excluding: excluded)
	}

	@MainActor
	private func createComposeTab(
		strategy: ComposeTabCreationStrategy = .duplicateCurrent,
		name: String? = nil,
		blankAgentSessionID: UUID? = nil
	) async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }
		
		guard await ensureCapacityForNewComposeTab(
			in: manager,
			workspaceIndex: index,
			policy: .uiInteractive,
			excluding: manager.workspaces[index].activeComposeTabID
		) else { return }
		
		let didSnapshotSource = flushAndSnapshotSourceTabIfNeeded(for: strategy, in: manager, workspaceIndex: index)
		guard let newTab = makeComposeTab(
			for: strategy,
			explicitName: name,
			workspaceIndex: index,
			manager: manager,
			blankAgentSessionID: blankAgentSessionID
		) else { return }

		// Flush pending editor state and snapshot current tab before switching
		if !didSnapshotSource {
			flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
		}

		manager.workspaces[index].composeTabs.append(newTab)
		manager.workspaces[index].activeComposeTabID = newTab.id
		activeComposeTabID = newTab.id
		dirtyTabIDs.remove(newTab.id)
		
		manager.markWorkspaceDirty()
		
		loadComposeTabsFromWorkspace(manager.workspaces[index])
		await withComposeTabSwitching(targetTabID: newTab.id) {
			await manager.applyComposeTabState(newTab)
		}
		manager.pollAndSaveState()
	}
	
	@MainActor
	func createDuplicateComposeTab(named name: String? = nil) async {
		await createComposeTab(strategy: .duplicateCurrent, name: name)
	}
	
	@MainActor
	func createBlankComposeTab(createAgentSession: Bool = false) async {
		let blankAgentSessionID = createAgentSession ? UUID() : nil
		await createComposeTab(strategy: .blank, blankAgentSessionID: blankAgentSessionID)
	}

	/// Create a fork-duplicate tab in the background (without switching to it).
	/// Copies all compose tab state (selection, prompt, expansions, overrides, etc.)
	/// but clears agent and chat session bindings so the forked tab gets fresh sessions.
	/// - Parameter sourceTabID: The specific tab to duplicate. Avoids racing with active-tab changes.
	@MainActor
	func createBackgroundForkComposeTab(sourceTabID: UUID, named name: String? = nil) async -> ComposeTabState? {
		await createBackgroundComposeTab(strategy: .forkDuplicate(sourceTabID: sourceTabID), name: name)
	}

	/// Ensure a tab is active; if the tab does not exist, create a new one with the provided strategy.
	/// Returns the activated tab state.
	/// - Parameters:
	///   - id: Optional tab ID to switch to. If nil or not found, creates a new tab.
	///   - creationStrategy: Strategy for creating new tabs.
	///   - name: Optional name for new tabs.
	@MainActor
	func ensureActiveComposeTab(
		_ id: UUID?,
		creationStrategy: ComposeTabCreationStrategy = .blank,
		name: String? = nil
	) async -> ComposeTabState? {
		guard let manager = workspaceManager else { return nil }
		
		// Switch to an existing tab if the ID is known.
		if let id, let existing = manager.composeTab(with: id) {
			await switchComposeTab(id)
			return manager.composeTab(with: id)
		}
		
		// Create a new background tab using the existing helper (handles auto-stash), then foreground it.
		guard let newTab = await createBackgroundComposeTab(
			strategy: creationStrategy,
			name: name
		) else { return nil }
		
		await switchComposeTab(newTab.id)
		return manager.composeTab(with: newTab.id) ?? newTab
	}

	
	@MainActor
	func createComposeTab(from preset: WorkspacePreset) async {
		await createComposeTab(strategy: .preset(preset), name: preset.name)
	}
	
	/// Create a new compose tab in the background without switching to it.
	/// Used by MCP flows to create a tab silently.
	/// Returns the new tab state if successful, nil otherwise.
	@MainActor
	func createBackgroundComposeTab(
		strategy: ComposeTabCreationStrategy = .duplicateCurrent,
		name: String? = nil,
		capacityPolicy: ComposeTabCapacityPolicy = .uiInteractive
	) async -> ComposeTabState? {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return nil }
		
		guard await ensureCapacityForNewComposeTab(
			in: manager,
			workspaceIndex: index,
			policy: capacityPolicy,
			excluding: manager.workspaces[index].activeComposeTabID
		) else { return nil }
		
		flushAndSnapshotSourceTabIfNeeded(for: strategy, in: manager, workspaceIndex: index)
		guard let newTab = makeComposeTab(for: strategy, explicitName: name, workspaceIndex: index, manager: manager) else { return nil }
		
		// Append but do NOT change activeComposeTabID
		manager.workspaces[index].composeTabs.append(newTab)
		// Keep existing active tab; just sync lists
		loadComposeTabsFromWorkspace(manager.workspaces[index])
		
		manager.markWorkspaceDirty()
		manager.pollAndSaveState()
		return newTab
	}
	
	@MainActor
	/// Switch to a compose tab and wait for the tab state to fully apply.
	func switchComposeTab(_ id: UUID) async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id }),
			manager.workspaces[index].composeTabs.contains(where: { $0.id == id })
		else { return }

		// Flush pending editor state and snapshot current tab before switching
		flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)

		manager.workspaces[index].activeComposeTabID = id
		activeComposeTabID = id

		loadComposeTabsFromWorkspace(manager.workspaces[index])
		guard let target = manager.workspaces[index].composeTabs.first(where: { $0.id == id }) else { return }

		activeTabApplyTask?.cancel()

		let task = Task { [weak self, weak manager] in
			guard let self, let manager else { return }
			await self.withComposeTabSwitching(targetTabID: id) {
				await manager.applyComposeTabStateAsync(tab: target, windowID: self.windowID)
			}
		}

		activeTabApplyTask = task
		await task.value
	}
	
	@MainActor
	func renameComposeTab(_ id: UUID, to newName: String) {
		let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty,
				let manager = workspaceManager,
				let workspace = manager.activeWorkspace,
				let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id }),
				let tabIndex = manager.workspaces[index].composeTabs.firstIndex(where: { $0.id == id }) else { return }
		manager.workspaces[index].composeTabs[tabIndex].name = trimmed
		manager.workspaces[index].composeTabs[tabIndex].lastModified = Date()
		manager.markWorkspaceDirty()
		manager.pollAndSaveState()
		loadComposeTabsFromWorkspace(manager.workspaces[index])
	}
	
	@MainActor
	func closeComposeTab(_ id: UUID) async {
		await closeComposeTabs(withIDs: [id])
	}

	@MainActor
	func closeTabsToLeft(of id: UUID) async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }

		let tabs = manager.workspaces[index].composeTabs
		guard let targetIndex = tabs.firstIndex(where: { $0.id == id }), targetIndex > 0 else { return }

		let idsToClose = Set(tabs[..<targetIndex].map(\.id))
		await closeComposeTabs(withIDs: idsToClose, preferredActiveID: id)
	}

	@MainActor
	func closeTabsToRight(of id: UUID) async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }

		let tabs = manager.workspaces[index].composeTabs
		guard let targetIndex = tabs.firstIndex(where: { $0.id == id }), targetIndex < tabs.count - 1 else { return }

		let idsToClose = Set(tabs[(targetIndex + 1)...].map(\.id))
		await closeComposeTabs(withIDs: idsToClose, preferredActiveID: id)
	}

	@MainActor
	private func closeComposeTabs(
		withIDs ids: Set<UUID>,
		preferredActiveID: UUID? = nil,
		reason: ComposeTabRemovalReason = .close,
		expandCascade: Bool = true
	) async {
		guard !ids.isEmpty else { return }
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }

		var tabs = manager.workspaces[index].composeTabs
		let tabsBeforeClose = tabs
		let originalCount = tabs.count
		var resolvedIDs = ids
		var stashedTabIDsToDelete: Set<UUID> = []
		if expandCascade, let composeTabCascadeResolver {
			let cascadePlan = await composeTabCascadeResolver(ids, reason)
			resolvedIDs.formUnion(cascadePlan.composeTabIDs)
			if reason == .close {
				stashedTabIDsToDelete.formUnion(cascadePlan.stashedTabIDs)
			}
		}
		
		// Identify which tabs will actually be removed
		let tabsBeingClosed = resolvedIDs.intersection(Set(tabs.map(\.id)))
		guard !tabsBeingClosed.isEmpty else {
			if reason == .close, expandCascade, !stashedTabIDsToDelete.isEmpty {
				await deleteStashedTabs(withIDs: stashedTabIDsToDelete, expandCascade: false)
			}
			return
		}

		let fallbackActiveID: UUID? = {
			guard let previousActiveID = manager.workspaces[index].activeComposeTabID,
				  tabsBeingClosed.contains(previousActiveID) else { return nil }
			return adjacentTabID(afterClosing: previousActiveID, tabs: tabsBeforeClose, closingIDs: tabsBeingClosed)
		}()
		
		// Notify listeners BEFORE mutation so they can cancel running tasks
		await notifyComposeTabsWillClose(tabsBeingClosed, reason: reason)
		await cleanupMCPStateForClosingTabs(tabsBeingClosed)
		#if DEBUG
		for tabID in tabsBeingClosed {
			AgentModePerfDiagnostics.markSidebarDeleteFullCleanupComplete(
				tabID: tabID,
				source: "PromptViewModel.closeComposeTabs.closeListenersAndMCP",
				fields: ["reason": String(describing: reason)]
			)
		}
		#endif
		
		if reason == .close {
			deleteGitDataForClosingTabs(tabIDs: tabsBeingClosed)
		}

		if reason == .stash {
			let refreshedTabs = manager.workspaces[index].composeTabs
			for tabID in tabsBeingClosed {
				guard let refreshedTab = refreshedTabs.first(where: { $0.id == tabID }) else { continue }
				let stashedTab = StashedTab(tab: refreshedTab)
				if let existingIndex = manager.workspaces[index].stashedTabs.firstIndex(where: { $0.tab.id == tabID }) {
					manager.workspaces[index].stashedTabs[existingIndex] = stashedTab
				} else {
					manager.workspaces[index].stashedTabs.append(stashedTab)
				}
			}
			tabs = refreshedTabs
		}
		
		tabs.removeAll { resolvedIDs.contains($0.id) }
		guard tabs.count != originalCount else {
			if reason == .close, expandCascade, !stashedTabIDsToDelete.isEmpty {
				await deleteStashedTabs(withIDs: stashedTabIDsToDelete, expandCascade: false)
			}
			return
		}

		dirtyTabIDs.subtract(resolvedIDs)

		let previousActiveID = manager.workspaces[index].activeComposeTabID
		manager.workspaces[index].composeTabs = tabs

		if tabs.isEmpty {
			manager.workspaces[index].activeComposeTabID = nil
			await appendReplacementBlankComposeTabIfNeeded(manager: manager, workspaceIndex: index)
			loadComposeTabsFromWorkspace(manager.workspaces[index])
			#if DEBUG
			for tabID in tabsBeingClosed {
				AgentModePerfDiagnostics.markSidebarDeleteVisibleRemoved(
					tabID: tabID,
					source: "PromptViewModel.closeComposeTabs.currentComposeTabs",
					fields: ["reason": String(describing: reason)]
				)
			}
			#endif
			manager.markWorkspaceDirty()
			manager.pollAndSaveState()
			if reason == .close, expandCascade, !stashedTabIDsToDelete.isEmpty {
				await deleteStashedTabs(withIDs: stashedTabIDsToDelete, expandCascade: false)
			}
			return
		}

		var newActiveID = previousActiveID
		if let preferred = preferredActiveID, tabs.contains(where: { $0.id == preferred }) {
			newActiveID = preferred
		} else if let previousActiveID, resolvedIDs.contains(previousActiveID) {
			if let fallbackActiveID, tabs.contains(where: { $0.id == fallbackActiveID }) {
				newActiveID = fallbackActiveID
			} else {
				newActiveID = tabs.last?.id ?? tabs.first?.id
			}
		} else if newActiveID == nil {
			newActiveID = tabs.first?.id
		}

		manager.workspaces[index].activeComposeTabID = newActiveID
		activeComposeTabID = newActiveID

		if newActiveID != previousActiveID,
			let newActiveID,
			let tab = tabs.first(where: { $0.id == newActiveID }) {
			await withComposeTabSwitching(targetTabID: newActiveID) {
				await manager.applyComposeTabState(tab)
			}
		}

		loadComposeTabsFromWorkspace(manager.workspaces[index])
		#if DEBUG
		for tabID in tabsBeingClosed {
			AgentModePerfDiagnostics.markSidebarDeleteVisibleRemoved(
				tabID: tabID,
				source: "PromptViewModel.closeComposeTabs.currentComposeTabs",
				fields: ["reason": String(describing: reason)]
			)
		}
		#endif
		manager.markWorkspaceDirty()
		manager.pollAndSaveState()
		if reason == .close, expandCascade, !stashedTabIDsToDelete.isEmpty {
			await deleteStashedTabs(withIDs: stashedTabIDsToDelete, expandCascade: false)
		}
	}

	@MainActor
	private func cleanupMCPStateForClosingTabs(_ tabIDs: Set<UUID>) async {
		guard !tabIDs.isEmpty else { return }
		guard let windowState = WindowStatesManager.shared.allWindows.first(where: { $0.windowID == windowID }) else { return }

		for tabID in tabIDs {
			windowState.mcpServer.purgeClosedTabContext(tabID: tabID)
			await ServerNetworkManager.shared.cleanupRunRoutingState(forTabID: tabID, windowID: windowID)
		}
	}

	private func adjacentTabID(afterClosing activeID: UUID, tabs: [ComposeTabState], closingIDs: Set<UUID>) -> UUID? {
		guard let activeIndex = tabs.firstIndex(where: { $0.id == activeID }) else { return nil }
		if activeIndex + 1 < tabs.count {
			for index in (activeIndex + 1)..<tabs.count {
				let candidate = tabs[index].id
				if !closingIDs.contains(candidate) { return candidate }
			}
		}
		if activeIndex > 0 {
			for index in stride(from: activeIndex - 1, through: 0, by: -1) {
				let candidate = tabs[index].id
				if !closingIDs.contains(candidate) { return candidate }
			}
		}
		return nil
	}

	@MainActor
	private func appendReplacementBlankComposeTabIfNeeded(
		manager: WorkspaceManagerViewModel,
		workspaceIndex: Int
	) async {
		guard manager.workspaces[workspaceIndex].composeTabs.isEmpty else { return }
		guard let blankTab = makeComposeTab(
			for: .blank,
			explicitName: nil,
			workspaceIndex: workspaceIndex,
			manager: manager
		) else { return }
		manager.workspaces[workspaceIndex].composeTabs.append(blankTab)
		manager.workspaces[workspaceIndex].activeComposeTabID = blankTab.id
		activeComposeTabID = blankTab.id
		dirtyTabIDs.remove(blankTab.id)
		await withComposeTabSwitching(targetTabID: blankTab.id) {
			await manager.applyComposeTabState(blankTab)
		}
	}
	
	/// Deletes git diff snapshots associated with closing tabs (fire-and-forget to avoid UI blocking).
	/// Uses a single batch scan instead of per-tab scans for efficiency.
	@MainActor
	private func deleteGitDataForClosingTabs(tabIDs: Set<UUID>) {
		guard !tabIDs.isEmpty,
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace else { return }
		
		let workspaceDir = manager.workspaceDirectory(for: workspace)
		
		// Run cleanup in background with a single batch scan
		Task(priority: .utility) {
			await GitDiffDataMaintenance.shared.deleteSnapshotsForTabs(
				workspaceDirectory: workspaceDir,
				tabIDs: tabIDs
			)
		}
	}
	
	@MainActor
	func moveComposeTab(from sourceIndex: Int, to destinationIndex: Int) async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }
		var tabs = manager.workspaces[index].composeTabs
		guard tabs.indices.contains(sourceIndex) else { return }
		let clamped = max(0, min(destinationIndex, tabs.count - 1))
		let item = tabs.remove(at: sourceIndex)
		tabs.insert(item, at: clamped)
		manager.workspaces[index].composeTabs = tabs
		loadComposeTabsFromWorkspace(manager.workspaces[index])
		manager.markWorkspaceDirty()
		manager.pollAndSaveState()
	}
	
	@MainActor
	func closeActiveComposeTabIfPossible() async {
		guard let activeID = activeComposeTabID else { return }
		await closeComposeTab(activeID)
	}

	@MainActor
	func closeAllComposeTabs() async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }
		let ids = Set(manager.workspaces[index].composeTabs.map(\.id))
		guard !ids.isEmpty else { return }
		await closeComposeTabs(withIDs: ids)
	}

	@MainActor
	func stashAllComposeTabs() async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }

		let ids = Set(manager.workspaces[index].composeTabs.map(\.id))
		guard !ids.isEmpty else { return }

		flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
		await closeComposeTabs(withIDs: ids, reason: .stash)
	}
	
	// MARK: - Stashed Tabs
	
	@Published private(set) var currentStashedTabs: [StashedTab] = []
	
	@MainActor
	func stashTab(_ id: UUID) async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }
		
		// Don't allow stashing if it's the last tab
		guard manager.workspaces[index].composeTabs.count > 1 else { return }
		
		// Flush and snapshot current state if this is the active tab
		if id == activeComposeTabID {
			flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
		}

		await closeComposeTabs(withIDs: [id], reason: .stash)
	}

	@discardableResult
	@MainActor
	func autoArchiveComposeTabsForSidebarPolicy(withIDs ids: Set<UUID>) async -> Set<UUID> {
		guard !ids.isEmpty else { return [] }
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return [] }

		func validatedArchivePlan(
			candidateIDs: Set<UUID>,
			tabs: [ComposeTabState],
			activeTabID: UUID?
		) async -> (rootIDs: Set<UUID>, affectedOpenTabIDs: Set<UUID>) {
			let openTabIDs = Set(tabs.map(\.id))
			guard openTabIDs.count > 1 else { return ([], []) }

			var rootIDsToArchive: Set<UUID> = []
			var affectedOpenTabIDsToArchive: Set<UUID> = []
			let tabOrder = Dictionary(uniqueKeysWithValues: tabs.enumerated().map { ($1.id, $0) })
			let requestedOpenIDs = candidateIDs
				.intersection(openTabIDs)
				.sorted { lhs, rhs in
					let lhsOrder = tabOrder[lhs] ?? Int.max
					let rhsOrder = tabOrder[rhs] ?? Int.max
					if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
					return lhs.uuidString < rhs.uuidString
				}

			for tabID in requestedOpenIDs {
				guard tabID != activeTabID else { continue }
				guard composeTabAutoStashEligibilityProvider?(tabID) ?? true else { continue }

				let affectedTabIDs = await autoStashAffectedComposeTabIDs(for: tabID)
				guard canAutoStashAffectedComposeTabs(affectedTabIDs, among: tabs, excluding: activeTabID) else {
					continue
				}

				let affectedOpenTabIDs = affectedTabIDs.intersection(openTabIDs)
				let proposedAffectedOpenTabIDs = affectedOpenTabIDsToArchive.union(affectedOpenTabIDs)
				guard proposedAffectedOpenTabIDs.count < openTabIDs.count else { continue }
				guard proposedAffectedOpenTabIDs.allSatisfy({ affectedTabID in
					affectedTabID != activeTabID && (composeTabAutoStashEligibilityProvider?(affectedTabID) ?? true)
				}) else { continue }

				rootIDsToArchive.insert(tabID)
				affectedOpenTabIDsToArchive = proposedAffectedOpenTabIDs
			}

			return (rootIDsToArchive, affectedOpenTabIDsToArchive)
		}

		let initialTabs = manager.workspaces[index].composeTabs
		let initialActiveTabID = manager.workspaces[index].activeComposeTabID ?? activeComposeTabID
		let initialPlan = await validatedArchivePlan(
			candidateIDs: ids,
			tabs: initialTabs,
			activeTabID: initialActiveTabID
		)
		guard !initialPlan.rootIDs.isEmpty else { return [] }

		let refreshedTabs = manager.workspaces[index].composeTabs
		let refreshedActiveTabID = manager.workspaces[index].activeComposeTabID ?? activeComposeTabID
		let refreshedPlan = await validatedArchivePlan(
			candidateIDs: initialPlan.rootIDs,
			tabs: refreshedTabs,
			activeTabID: refreshedActiveTabID
		)
		guard !refreshedPlan.rootIDs.isEmpty else { return [] }

		await closeComposeTabs(
			withIDs: refreshedPlan.affectedOpenTabIDs,
			reason: .stash,
			expandCascade: false
		)
		guard manager.workspaces.indices.contains(index) else { return [] }
		let remainingOpenTabIDs = Set(manager.workspaces[index].composeTabs.map(\.id))
		return refreshedPlan.affectedOpenTabIDs.subtracting(remainingOpenTabIDs)
	}
	
	@MainActor
	func restoreStashedComposeTab(containingTabID tabID: UUID) async -> ComposeTabState? {
		guard let manager = workspaceManager else { return nil }
		if manager.composeTab(with: tabID) != nil {
			await switchComposeTab(tabID)
			return manager.composeTab(with: tabID)
		}
		guard let stashedTab = manager.activeWorkspace?.stashedTabs.first(where: { $0.tab.id == tabID }) else {
			return nil
		}
		await unstashTab(stashedTab.id)
		return manager.composeTab(with: tabID)
	}

	@MainActor
	func unstashTab(_ stashedTabID: UUID) async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }
		
		// Find the stashed tab
		guard let stashIndex = manager.workspaces[index].stashedTabs.firstIndex(where: { $0.id == stashedTabID }) else { return }
		
		guard await ensureCapacityForNewComposeTab(
			in: manager,
			workspaceIndex: index,
			policy: .uiInteractive,
			excluding: manager.workspaces[index].activeComposeTabID
		) else { return }
		
		// Flush and snapshot current state before switching
		flushAndSnapshotActiveTab(in: manager, workspaceIndex: index)
		
		let stashedTab = manager.workspaces[index].stashedTabs[stashIndex]
		var restoredTab = stashedTab.tab
		guard !manager.workspaces[index].composeTabs.contains(where: { $0.id == restoredTab.id }) else {
			return
		}
		restoredTab.lastModified = Date()
		
		// Remove from stashed tabs
		manager.workspaces[index].stashedTabs.remove(at: stashIndex)
		
		// Add to compose tabs
		manager.workspaces[index].composeTabs.append(restoredTab)
		manager.workspaces[index].activeComposeTabID = restoredTab.id
		manager.workspaces[index].dateModified = Date()
		
		// Reload state
		loadComposeTabsFromWorkspace(manager.workspaces[index])
		currentStashedTabs = manager.workspaces[index].stashedTabs
		
		// Switch to the restored tab
		await switchComposeTab(restoredTab.id)
		
		manager.markWorkspaceDirty()
		manager.pollAndSaveState()
	}
	
	@MainActor
	func deleteStashedTab(_ stashedTabID: UUID) async {
		await deleteStashedTabs(withIDs: [stashedTabID])
	}

	@MainActor
	func deleteStashedTabs(withIDs stashedTabIDs: Set<UUID>) async {
		await deleteStashedTabs(withIDs: stashedTabIDs, expandCascade: true)
	}

	@MainActor
	private func deleteStashedTabs(withIDs stashedTabIDs: Set<UUID>, expandCascade: Bool) async {
		guard !stashedTabIDs.isEmpty else { return }
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }

		var resolvedStashedTabIDs = stashedTabIDs
		var composeTabIDsToDelete: Set<UUID> = []
		if expandCascade, let stashedTabCascadeResolver {
			let cascadePlan = await stashedTabCascadeResolver(stashedTabIDs)
			resolvedStashedTabIDs.formUnion(cascadePlan.stashedTabIDs)
			composeTabIDsToDelete.formUnion(cascadePlan.composeTabIDs)
		}
		if !composeTabIDsToDelete.isEmpty {
			let composeTabsBeforeDelete = manager.workspaces[index].composeTabs
			let composeTabIDsBeingDeleted = composeTabIDsToDelete.intersection(Set(composeTabsBeforeDelete.map(\.id)))
			if !composeTabIDsBeingDeleted.isEmpty {
				let previousActiveID = manager.workspaces[index].activeComposeTabID
				let fallbackActiveID: UUID? = {
					guard let previousActiveID,
						composeTabIDsBeingDeleted.contains(previousActiveID) else {
						return nil
					}
					return adjacentTabID(
						afterClosing: previousActiveID,
						tabs: composeTabsBeforeDelete,
						closingIDs: composeTabIDsBeingDeleted
					)
				}()
				await notifyComposeTabsWillClose(composeTabIDsBeingDeleted, reason: .close)
				await cleanupMCPStateForClosingTabs(composeTabIDsBeingDeleted)
				deleteGitDataForClosingTabs(tabIDs: composeTabIDsBeingDeleted)
				var remainingComposeTabs = composeTabsBeforeDelete
				remainingComposeTabs.removeAll { composeTabIDsBeingDeleted.contains($0.id) }
				dirtyTabIDs.subtract(composeTabIDsBeingDeleted)
				manager.workspaces[index].composeTabs = remainingComposeTabs
				if remainingComposeTabs.isEmpty {
					manager.workspaces[index].activeComposeTabID = nil
					await appendReplacementBlankComposeTabIfNeeded(manager: manager, workspaceIndex: index)
				} else {
					var newActiveID = previousActiveID
					if let previousActiveID,
						composeTabIDsBeingDeleted.contains(previousActiveID) {
						if let fallbackActiveID,
							remainingComposeTabs.contains(where: { $0.id == fallbackActiveID }) {
							newActiveID = fallbackActiveID
						} else {
							newActiveID = remainingComposeTabs.last?.id ?? remainingComposeTabs.first?.id
						}
					} else if newActiveID == nil {
						newActiveID = remainingComposeTabs.first?.id
					}
					manager.workspaces[index].activeComposeTabID = newActiveID
					activeComposeTabID = newActiveID
					if newActiveID != previousActiveID,
						let newActiveID,
						let tab = remainingComposeTabs.first(where: { $0.id == newActiveID }) {
						await withComposeTabSwitching(targetTabID: newActiveID) {
							await manager.applyComposeTabState(tab)
						}
					}
				}
			}
		}

		let stashedTabsToDelete = manager.workspaces[index].stashedTabs.filter { resolvedStashedTabIDs.contains($0.id) }
		guard !stashedTabsToDelete.isEmpty else { return }

		let tabIDs = Set(stashedTabsToDelete.map { $0.tab.id })
		await notifyComposeTabsWillClose(tabIDs, reason: .deleteStashed)
		deleteGitDataForClosingTabs(tabIDs: tabIDs)
		manager.workspaces[index].stashedTabs.removeAll { resolvedStashedTabIDs.contains($0.id) }
		loadComposeTabsFromWorkspace(manager.workspaces[index])
		manager.markWorkspaceDirty()
		manager.pollAndSaveState()
	}

	@MainActor
	func clearStashedTabs() async {
		await deleteStashedTabs(withIDs: Set(currentStashedTabs.map(\.id)))
	}
	
	func loadStashedTabsFromWorkspace(_ workspace: WorkspaceModel) {
		currentStashedTabs = workspace.stashedTabs
	}

	@MainActor
	func sortedStashedTabs(searchText: String? = nil) -> [StashedTab] {
		let trimmedSearch = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		return currentStashedTabs
			.filter { stashed in
				guard !trimmedSearch.isEmpty else { return true }
				return stashed.tab.name.range(of: trimmedSearch, options: .caseInsensitive) != nil
			}
			.sorted { lhs, rhs in
				if lhs.tab.isPinned != rhs.tab.isPinned {
					return lhs.tab.isPinned && !rhs.tab.isPinned
				}
				if lhs.stashedAt != rhs.stashedAt {
					return lhs.stashedAt > rhs.stashedAt
				}
				return lhs.id.uuidString < rhs.id.uuidString
			}
	}

	@MainActor
	func setComposeTabPinned(_ pinned: Bool, for tabID: UUID) {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id }),
			let tabIndex = manager.workspaces[index].composeTabs.firstIndex(where: { $0.id == tabID })
		else { return }
		guard manager.workspaces[index].composeTabs[tabIndex].isPinned != pinned else { return }

		manager.workspaces[index].composeTabs[tabIndex].isPinned = pinned
		loadComposeTabsFromWorkspace(manager.workspaces[index])
		manager.markWorkspaceDirty()
		manager.pollAndSaveState()
	}

	@MainActor
	func toggleComposeTabPinned(_ tabID: UUID) {
		guard let tab = currentComposeTabs.first(where: { $0.id == tabID }) else { return }
		setComposeTabPinned(!tab.isPinned, for: tabID)
	}
	
	@MainActor
	func focusAdjacentComposeTab(forward: Bool) async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }
		let tabs = manager.workspaces[index].composeTabs
		guard tabs.count > 1 else { return }
		guard let activeID = manager.workspaces[index].activeComposeTabID,
				let currentIndex = tabs.firstIndex(where: { $0.id == activeID }) else { return }
		let offset = forward ? 1 : -1
		let nextIndex = (currentIndex + offset + tabs.count) % tabs.count
		await switchComposeTab(tabs[nextIndex].id)
	}
	
	func isTabDirty(_ tab: ComposeTabState) -> Bool {
		dirtyTabIDs.contains(tab.id)
	}
	
	@MainActor
	func applySelectedPrompts(_ ids: [UUID]) async {
		let newSet = Set(ids)
		if selectedPromptIDs != newSet {
			selectedPromptIDs = newSet
		}
		workspaceManager?.markWorkspaceDirty()
		updateActiveTabDirtyState()
	}
	
	@MainActor
	func saveCurrentTabAsPreset(_ id: UUID? = nil) async {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id })
		else { return }
		let targetID = id ?? manager.workspaces[index].activeComposeTabID
		guard
			let resolvedID = targetID,
			let tab = manager.workspaces[index].composeTabs.first(where: { $0.id == resolvedID })
		else { return }
		
		await manager.createPreset(for: workspace, name: tab.name)
		
		guard let presetIndex = manager.workspaces[index].presets.firstIndex(where: { $0.id == manager.workspaces[index].activePresetID }) else { return }
		manager.workspaces[index].presets[presetIndex].capturesFileSelection = true
		manager.workspaces[index].presets[presetIndex].capturesFileTreeExpansion = true
		manager.workspaces[index].presets[presetIndex].capturesSelectedPrompts = true
		manager.workspaces[index].presets[presetIndex].selectedFilePaths = tab.selection.selectedPaths
		manager.workspaces[index].presets[presetIndex].expandedFolders = tab.expandedFolders
		manager.workspaces[index].presets[presetIndex].selectedPromptIDs = tab.selectedMetaPromptIDs
		manager.workspaces[index].presets[presetIndex].lastUpdated = Date()
		manager.markWorkspaceDirty()
		manager.pollAndSaveState()
	}
	
	var availablePresetsForComposeTabs: [WorkspacePreset] {
		workspaceManager?.activeWorkspace?.presets ?? []
	}
	
	var composeTabCount: Int {
		currentComposeTabs.count
	}
	
	var canCloseActiveComposeTab: Bool {
		composeTabCount > 1
	}
	
	private func autoNameForNewTab(_ existing: [ComposeTabState]) -> String {
		let numericNames = Set(existing.compactMap { $0.name.stripLeadingTNumber() })
		for i in 1...999 {
			if !numericNames.contains(i) {
				return "T\(i)"
			}
		}
		return "T\(existing.count + 1)"
	}
	
	private func updateActiveTabDirtyState() {
		if isDirtyStateUpdateScheduled {
			return
		}
		isDirtyStateUpdateScheduled = true
		DispatchQueue.main.async { [weak self] in
			guard let self = self else { return }
			self.isDirtyStateUpdateScheduled = false
			self.performActiveTabDirtyStateUpdate()
		}
	}
	
	private func performActiveTabDirtyStateUpdate() {
		guard
			let manager = workspaceManager,
			let workspace = manager.activeWorkspace,
			let activeID = workspace.activeComposeTabID,
			let index = manager.workspaces.firstIndex(where: { $0.id == workspace.id }),
			let tabIndex = manager.workspaces[index].composeTabs.firstIndex(where: { $0.id == activeID })
		else { return }
		
		let storedTab = manager.workspaces[index].composeTabs[tabIndex]
		
		// Build a fresh snapshot of the *current* UI state using the stored tab
		// as a base, but keep the stored lastModified so time alone does not
		// affect dirty calculation.
		var snapshot = manager.collectComposeTabSnapshot(name: storedTab.name, base: storedTab)
		snapshot.lastModified = storedTab.lastModified
		
		// Only push changes into currentComposeTabs when the header-facing
		// properties actually differ. This keeps file-count badges and names in
		// sync without re-writing the active tab on every promptText edit.
		if let currentIndex = currentComposeTabs.firstIndex(where: { $0.id == snapshot.id }) {
			let currentHeader = currentComposeTabs[currentIndex]
			if composeTabHeaderStateDiffers(lhs: currentHeader, rhs: snapshot) {
				currentComposeTabs[currentIndex] = snapshot
			}
		}
		
		// Dirty state is still computed using full tab equality (ignoring only
		// lastModified above), so any difference between the live snapshot and
		// the stored tab (prompt text, selection, overrides, etc.) marks the
		// tab as dirty until the workspace is saved/polled.
		let isDirty = snapshot != storedTab
		let wasDirty = dirtyTabIDs.contains(activeID)
		
		if isDirty && !wasDirty {
			dirtyTabIDs.insert(activeID)
			manager.markWorkspaceDirty()
		} else if !isDirty && wasDirty {
			dirtyTabIDs.remove(activeID)
			manager.markWorkspaceDirty()
		}
	}
	
	/// Compare only the compose-tab fields that are actually reflected in the
	/// tab header UI (name and selected file counts). This lets us ignore
	/// prompt text and other heavy fields when deciding whether to rebuild the
	/// tab strip layout.
	private func composeTabHeaderStateDiffers(lhs: ComposeTabState, rhs: ComposeTabState) -> Bool {
		// We assume the IDs match for the active tab; if they don't, treat it
		// as a material change.
		if lhs.id != rhs.id {
			return true
		}
		
		// Tab label (T1, "Refactor", etc.).
		if lhs.name != rhs.name {
			return true
		}

		if lhs.isPinned != rhs.isPinned {
			return true
		}
		
		// The visible badge shows the number of selected files. We keep this
		// in sync by watching the underlying selected/auto-codemap paths.
		if lhs.selection.selectedPaths != rhs.selection.selectedPaths {
			return true
		}
		if lhs.selection.autoCodemapPaths != rhs.selection.autoCodemapPaths {
			return true
		}
		
		// Other fields (promptText, slices, overrides, discover config, etc.)
		// do not currently affect the tab header and can change without
		// forcing the tab strip to re-layout.
		return false
	}
	
	private func makeComposeTab(
		for strategy: ComposeTabCreationStrategy,
		explicitName: String?,
		workspaceIndex: Int,
		manager: WorkspaceManagerViewModel,
		blankAgentSessionID: UUID? = nil
	) -> ComposeTabState? {
		let existing = manager.workspaces[workspaceIndex].composeTabs
		let baseName: String
		switch strategy {
		case .preset(let preset):
			baseName = explicitName ?? preset.name
		default:
			baseName = explicitName ?? autoNameForNewTab(existing)
		}
		
		switch strategy {
		case .duplicateCurrent:
			guard let activeID = manager.workspaces[workspaceIndex].activeComposeTabID,
					let activeIdx = manager.workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == activeID }) else {
				return makeComposeTab(for: .blank, explicitName: explicitName, workspaceIndex: workspaceIndex, manager: manager, blankAgentSessionID: blankAgentSessionID)
			}
			var snapshot = manager.collectComposeTabSnapshot(name: baseName, base: manager.workspaces[workspaceIndex].composeTabs[activeIdx])
			snapshot.id = UUID()
			snapshot.name = baseName
			snapshot.lastModified = Date()
			snapshot.isPinned = false
			return snapshot
		case .forkDuplicate(let sourceTabID):
			// Fork uses an explicit source tab ID to avoid racing with active-tab changes.
			guard let sourceIdx = manager.workspaces[workspaceIndex].composeTabs.firstIndex(where: { $0.id == sourceTabID }) else {
				return makeComposeTab(for: .blank, explicitName: explicitName, workspaceIndex: workspaceIndex, manager: manager, blankAgentSessionID: blankAgentSessionID)
			}
			var snapshot = manager.collectComposeTabSnapshot(name: baseName, base: manager.workspaces[workspaceIndex].composeTabs[sourceIdx])
			snapshot.id = UUID()
			snapshot.name = baseName
			snapshot.lastModified = Date()
			snapshot.isPinned = false
			snapshot.activeAgentSessionID = nil
			snapshot.activeChatSessionID = nil
			return snapshot
		case .blank:
			var blank = ComposeTabState(name: baseName, activeAgentSessionID: blankAgentSessionID)
			blank.id = UUID()
			blank.lastModified = Date()
			blank.selection = StoredSelection()
			// Inherit current expansion state so we don't collapse the tree
			blank.expandedFolders = manager.expandedFoldersSnapshotForNewTab(workspaceIndex: workspaceIndex)
			blank.promptText = ""
			blank.selectedMetaPromptIDs = []
			blank.activeSubView = nil
			// Seed with pinned context builder prompts for discovery agent
			blank.discover.selectedContextBuilderPromptIDs = ContextBuilderPromptStorage.shared.pinnedPromptIDs
			return blank
		case .preset(let preset):
			let selection = StoredSelection(
				selectedPaths: preset.selectedFilePaths,
				autoCodemapPaths: [],
				slices: [:],
				codemapAutoEnabled: true
			)
			// If preset doesn't capture expansion, inherit current state instead of collapsing
			let expanded = preset.capturesFileTreeExpansion
				? preset.expandedFolders
				: manager.expandedFoldersSnapshotForNewTab(workspaceIndex: workspaceIndex)
			let promptIDs = preset.capturesSelectedPrompts ? preset.selectedPromptIDs : []
			
			var tab = ComposeTabState(
				name: baseName.isEmpty ? autoNameForNewTab(existing) : baseName,
				selection: selection,
				expandedFolders: expanded,
				promptText: "",
				selectedMetaPromptIDs: promptIDs,
				activeSubView: nil
			)
			tab.id = UUID()
			tab.lastModified = Date()
			// Seed with pinned context builder prompts for discovery agent
			tab.discover.selectedContextBuilderPromptIDs = ContextBuilderPromptStorage.shared.pinnedPromptIDs
			return tab
		}
	}

	private func autoStashPriority(for tab: ComposeTabState, dirtyTabIDs: Set<UUID>) -> Int {
		let isDirty = dirtyTabIDs.contains(tab.id)
		switch (tab.isPinned, isDirty) {
		case (false, false): return 0
		case (false, true): return 1
		case (true, false): return 2
		case (true, true): return 3
		}
	}

	private func setupAPISettingsObserver() {
		apiSettingsObserver?.cancel()
		apiSettingsCancellables.removeAll()
		guard let apiSettingsViewModel else { return }

		apiSettingsObserver = apiSettingsViewModel.$availableModels
			.sink { [weak self] models in
				self?.availableModels = models
			}

		Publishers.MergeMany([
			apiSettingsViewModel.$isClaudeCodeConnected.dropFirst().map { _ in () },
			apiSettingsViewModel.$isCodexConnected.dropFirst().map { _ in () },
			apiSettingsViewModel.$isAntigravityConnected.dropFirst().map { _ in () },
			apiSettingsViewModel.$isOpenCodeConnected.dropFirst().map { _ in () },
			apiSettingsViewModel.$isCursorConnected.dropFirst().map { _ in () }
		])
		.receive(on: DispatchQueue.main)
		.sink { [weak self] _ in
			self?.handleAgentProviderAvailabilityChanged(reason: "agentProviderConnectionChanged")
		}
		.store(in: &apiSettingsCancellables)
	}
	
	func setAPISettingsViewModel(_ viewModel: APISettingsViewModel) {
		self.apiSettingsViewModel = viewModel
		self.setupAPISettingsObserver()
	}

	func MarkDirty() {
		isDirty = true
		// Generic mark dirty for backwards compatibility - marks all heavy flags
		tokenCountingViewModel.markDirty()
	}
	
	func markSettingsDirty() {
		isDirty = true
		// Settings change affects baseline - heavy recalculation
		tokenCountingViewModel.markDirty(.settings)
	}

	private func handlePromptPackagingSettingChanged() {
		guard !suppressPromptPackagingSettingInvalidation else { return }
		objectWillChange.send()
		isDirty = true
		// Prompt packaging settings affect assembled prompt text and token baselines.
		tokenCountingViewModel.markDirty(.settings)
		workspaceManager?.markWorkspaceDirty()
		updateActiveTabDirtyState()
	}
	
	// MARK: - File Management Methods
	
	func onRootChanged() {
		updateFileTree()
	}
	
	private func updateFileTree() {
		isDirty = true
		// File tree structure changed - heavy recalculation
		tokenCountingViewModel.markDirty(.fileTree)
	}
	
	/// Build a structure of [ (folderPath, files) ] that is safe when
	/// several roots contain folders / files with identical names.
	func buildFolderStructure(from files: [FileViewModel]? = nil) -> [(folderPath: String, files: [FileViewModel])] {
		let multipleRoots = fileManager.visibleRootFolders.count > 1
		var groups: [String: [FileViewModel]] = [:]
		var folderTokenSums: [String: Int] = [:]
		// Cache aggregated token counts per folder to avoid repeated reduce work
		let tokenInfoByID = fileTokenInfo

		let filesToUse = files ?? fileManager.selectedFiles
		for file in filesToUse {
			// existing helper keeps the "inside-folder" part (can be "")
			let localFolder = extractFolderPath(from: file.relativePath)

			// Prefix with the root name when more than one root is open
			let key: String
			if multipleRoots {
				key = localFolder.isEmpty
						? file.rootFolderName					// root-level file
						: "\(file.rootFolderName)/\(localFolder)" // nested folder
			} else {
				key = localFolder						// legacy behaviour
			}
			groups[key, default: []].append(file)
			let tokenCount = tokenInfoByID[file.id]?.count ?? (file.cachedTokenCount ?? 0)
			folderTokenSums[key, default: 0] += tokenCount
		}

		// Convert to an array while producing sorted file lists.
		var result: [(folderPath: String, files: [FileViewModel])] = []
		result.reserveCapacity(groups.count)
		for (key, value) in groups {
			let sortedFiles = sortFiles(value, by: selectedFilesSortMethod, tokenInfo: tokenInfoByID)
			result.append((folderPath: key, files: sortedFiles))
		}

		@inline(__always)
		func isCaseInsensitiveAscending(_ lhs: String, _ rhs: String) -> Bool {
			let lhsKey = lhs.lowercased()
			let rhsKey = rhs.lowercased()
			if lhsKey != rhsKey {
				return lhsKey < rhsKey
			}
			return lhs < rhs
		}

		@inline(__always)
		func isCaseInsensitiveDescending(_ lhs: String, _ rhs: String) -> Bool {
			let lhsKey = lhs.lowercased()
			let rhsKey = rhs.lowercased()
			if lhsKey != rhsKey {
				return lhsKey > rhsKey
			}
			return lhs > rhs
		}

		switch selectedFilesSortMethod {
		case .tokenAscending, .tokenDescending:
			result.sort { lhs, rhs in
				let lhsSum = folderTokenSums[lhs.folderPath] ?? 0
				let rhsSum = folderTokenSums[rhs.folderPath] ?? 0
				if lhsSum != rhsSum {
					return (selectedFilesSortMethod == .tokenAscending) ? lhsSum < rhsSum : lhsSum > rhsSum
				}
				return isCaseInsensitiveAscending(lhs.folderPath, rhs.folderPath)
			}
		case .nameAscending:
			result.sort { isCaseInsensitiveAscending($0.folderPath, $1.folderPath) }
		case .nameDescending:
			result.sort { isCaseInsensitiveDescending($0.folderPath, $1.folderPath) }
		default:
			result.sort { isCaseInsensitiveAscending($0.folderPath, $1.folderPath) }
		}

		return result
	}


	
	/// Sort a list of files by selectedFilesSortMethod (including token-based).
	private func sortFiles(_ files: [FileViewModel], by method: SortMethod, tokenInfo: [UUID: TokenInfo]) -> [FileViewModel] {
		@inline(__always)
		func isNameAscending(_ lhs: FileViewModel, _ rhs: FileViewModel) -> Bool {
			let lhsKey = lhs.nameSortKey
			let rhsKey = rhs.nameSortKey
			if lhsKey != rhsKey {
				return lhsKey < rhsKey
			}
			if lhs.name != rhs.name {
				return lhs.name < rhs.name
			}
			let lhsPathKey = lhs.uniqueRelativePathSortKey
			let rhsPathKey = rhs.uniqueRelativePathSortKey
			if lhsPathKey != rhsPathKey {
				return lhsPathKey < rhsPathKey
			}
			return lhs.uniqueRelativePath < rhs.uniqueRelativePath
		}

		@inline(__always)
		func isNameDescending(_ lhs: FileViewModel, _ rhs: FileViewModel) -> Bool {
			let lhsKey = lhs.nameSortKey
			let rhsKey = rhs.nameSortKey
			if lhsKey != rhsKey {
				return lhsKey > rhsKey
			}
			if lhs.name != rhs.name {
				return lhs.name > rhs.name
			}
			let lhsPathKey = lhs.uniqueRelativePathSortKey
			let rhsPathKey = rhs.uniqueRelativePathSortKey
			if lhsPathKey != rhsPathKey {
				return lhsPathKey > rhsPathKey
			}
			return lhs.uniqueRelativePath > rhs.uniqueRelativePath
		}

		return files.sorted { lhs, rhs in
			switch method {
			case .nameAscending:
				return isNameAscending(lhs, rhs)
			case .nameDescending:
				return isNameDescending(lhs, rhs)
			case .tokenAscending:
				let lhsTokens = tokenInfo[lhs.id]?.count ?? (lhs.cachedTokenCount ?? 0)
				let rhsTokens = tokenInfo[rhs.id]?.count ?? (rhs.cachedTokenCount ?? 0)
				if lhsTokens != rhsTokens {
					return lhsTokens < rhsTokens
				}
				return isNameAscending(lhs, rhs)
			case .tokenDescending:
				let lhsTokens = tokenInfo[lhs.id]?.count ?? (lhs.cachedTokenCount ?? 0)
				let rhsTokens = tokenInfo[rhs.id]?.count ?? (rhs.cachedTokenCount ?? 0)
				if lhsTokens != rhsTokens {
					return lhsTokens > rhsTokens
				}
				return isNameAscending(lhs, rhs)
			default:
				// Fall back to name ascending for any other sort methods.
				return isNameAscending(lhs, rhs)
			}
		}
	}


	private func extractFolderPath(from relativePath: String) -> String {
		let comps = relativePath.split(separator: "/")
		guard comps.count > 1 else { return "" }
		return comps.dropLast().joined(separator: "/")
	}
	
	private func getFolderPath(from relativePath: String) -> String {
		let components = relativePath.split(separator: "/")
		if components.count > 1 {
			return components.dropLast().joined(separator: "/")
		}
		return ""
	}
	
	func selectFileForPreview(_ file: FileViewModel?) {
		selectedFileForPreview = file
	}
	
	// MARK: - Token Calculation Methods (Delegates to TokenCountingViewModel)
	
	func startTokenCountUpdateTimer() {
		tokenCountingViewModel.startTokenCountUpdateTimer()
	}
	
	func stopTokenCountUpdateTimer() async {
		await tokenCountingViewModel.stopTokenCountUpdateTimer()
	}
	
	private func configureTokenCountingViewModel() {
		tokenCountingViewModel.configure(
			fileManager: fileManager,
			gitViewModel: gitViewModel,
			getPromptText: { [weak self] in self?.promptText ?? "" },
			getSelectedInstructionsText: { [weak self] in self?.selectedInstructionsText ?? "" },
			getSettings: { [weak self] in
				guard let self = self else {
					return TokenCountingViewModel.TokenCalculationSettings(
						fileTreeOption: .auto,
						codeMapUsage: .none,
						filePathDisplayOption: .full,
						xmlClipboardFormatPreference: .whole,
						allowDiffModelsToRewrite: true,
						includeFilesInClipboard: true,
						duplicateUserInstructionsAtTop: false,
						onlyIncludeRootsWithSelectedFiles: true,
						codeMapsGloballyDisabled: false
					)
				}
				return TokenCountingViewModel.TokenCalculationSettings(
					fileTreeOption: self.fileTreeOption,
					codeMapUsage: self.effectiveCopyCodeMapUsage(),
					filePathDisplayOption: self.filePathDisplayOption,
					xmlClipboardFormatPreference: self.xmlClipboardFormatPreference,
					allowDiffModelsToRewrite: self.allowDiffModelsToRewrite,
					includeFilesInClipboard: self.includeFilesInClipboard,
					duplicateUserInstructionsAtTop: self.duplicateUserInstructionsAtTop,
					onlyIncludeRootsWithSelectedFiles: self.onlyIncludeRootsWithSelectedFiles,
					codeMapsGloballyDisabled: self.codeMapsGloballyDisabled
				)
			},
			getCopyContext: { [weak self] in
				guard let self = self else { return .default }
				return self.currentCopyContextSnapshot()
			}
		)
	}
	
	private func currentCopyContextSnapshot() -> TokenCountingViewModel.CopyContextSnapshot {
		let resolved = resolvePromptContext()
		let metadata = mcpMetadataBlockIfNeeded(for: resolved)
		return TokenCountingViewModel.CopyContextSnapshot(
			includeFiles: resolved.includeFiles,
			includeUserPrompt: resolved.includeUserPrompt,
			includeMetaPrompts: resolved.includeMetaPrompts,
			includeFileTree: resolved.rendersFileTree,
			xmlFormat: resolved.xmlFormat,
			fileTreeMode: resolved.effectiveFileTreeMode,
			codeMapUsage: resolved.codeMapUsage,
			gitInclusion: resolved.gitInclusion,
			duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop,
			mcpMetadata: metadata,
			systemPromptFlavor: resolved.systemPromptFlavor
		)
	}
	
	private func gatherFileContents() async -> [(FileViewModel, String)] {
		await withTaskGroup(of: (FileViewModel, String)?.self) { group in
			// Capture selected files on main thread
			let selectedFiles = await MainActor.run { self.fileManager.selectedFiles }
			
			// Load file contents concurrently
			for file in selectedFiles where file.isChecked {
				group.addTask {
					if let content = await file.latestContent {
						return (file, "File: \(file.name)\n\(content)")
					}
					return nil
				}
			}
			
			// Gather results
			var contents: [(FileViewModel, String)] = []
			for await result in group {
				if let result = result {
					contents.append(result)
				}
			}
			return contents
		}
	}
	
	private func estimateTokens(for text: String) -> Int {
		// This is a simple estimation. For more accurate results, you might want to use a proper tokenizer.
		return Int(Double(text.count) / 4.0)
	}
	
	// MARK: - Prompt Section Order Methods
	
	func loadPromptSectionOrder() {
		if let d = promptSectionsOrderRaw.data(using: .utf8),
			let decoded = try? JSONDecoder().decode([PromptSection].self, from: d) {
			
			// Check if we have all sections
			let decodedSet = Set(decoded)
			let allSectionsSet = Set(PromptSection.allCases)
			
			if decodedSet == allSectionsSet {
				// All sections present. If the user still has the previous
				// default order, migrate to the new default (Diff Formatting
				// before Meta Prompts). Otherwise, respect their custom order.
				let oldDefault: [PromptSection] = [ .fileMap, .fileContents, .gitDiff, .metaPrompts, .diffFormatting, .userInstructions ]
				if decoded == oldDefault {
					promptSectionsOrder = PromptAssemblyBuilder.defaultSectionOrder
					savePromptSectionOrder()
					print("PromptViewModel: Migrated prompt section order to new default (Diff Formatting before Meta Prompts).")
				} else {
					// Custom user order – use as-is
					promptSectionsOrder = decoded
				}
			} else if decodedSet.isSubset(of: allSectionsSet) && !decoded.isEmpty {
				// Missing some sections (like the new gitDiff), merge non-destructively
				let missingSections = allSectionsSet.subtracting(decodedSet)
				
				// Find the position after fileContents if it exists, otherwise append at end
				var mergedOrder = decoded
				if let fileContentsIndex = decoded.firstIndex(of: .fileContents),
					missingSections.contains(.gitDiff) {
					// Insert gitDiff right after fileContents
					mergedOrder.insert(.gitDiff, at: fileContentsIndex + 1)
				} else {
					// Append any missing sections at the end
					mergedOrder.append(contentsOf: missingSections)
				}
				
				promptSectionsOrder = mergedOrder
				savePromptSectionOrder() // Save the merged order
				
				// Log that we performed a merge
				print("PromptViewModel: Merged missing sections into custom order. Added: \(missingSections)")
			} else {
				// Invalid data or empty, use default
				promptSectionsOrder = PromptAssemblyBuilder.defaultSectionOrder
				savePromptSectionOrder() // Save the default order
			}
		} else {
			// No saved data or decoding failed, use default
			promptSectionsOrder = PromptAssemblyBuilder.defaultSectionOrder
			savePromptSectionOrder() // Save the default order
		}
	}
	
	func savePromptSectionOrder() {
		if let d = try? JSONEncoder().encode(promptSectionsOrder) {
			promptSectionsOrderRaw = String(data: d, encoding: .utf8) ?? ""
		}
	}
	
	@MainActor
	func movePromptSection(from src: IndexSet, to dst: Int) {
		promptSectionsOrder.move(fromOffsets: src, toOffset: dst)
		savePromptSectionOrder()
	}
	
	// MARK: - Clipboard Operations
	
	@MainActor
	func copyXMLInstructions(_ instructions: String) {
		let effectiveFormat = xmlCopyPromptFormat

		// Capture all needed properties before Task to minimize actor hopping
		let filePathDisplay = self.filePathDisplayOption
		let allowDiffRewrite = self.allowDiffModelsToRewrite
		let includeDatetimeInUserInstructions = self.includeDatetimeInUserInstructions
		let promptSectionsOrder = self.promptSectionsOrder
		let disabledPromptSections = self.disabledPromptSections
		let duplicateUserInstructionsAtTop = self.duplicateUserInstructionsAtTop
		// Always include meta prompts for XML copy
		let includeMetaPrompts = true
		let metaInstructions = self.metaInstructions
		let promptContext = resolvePromptContext()
		let codeMapUsage = promptContext.codeMapUsage
		let fileEntries = fileManager.buildPromptEntries(
			codeMapUsage: codeMapUsage,
			allFileAPIs: tokenCountingViewModel.cachedFileAPIs
		)
		let (diffEntries, _) = PromptPackagingService.partitionPromptEntriesForGitDiff(fileEntries)
		// Tree markers must reflect explicit selection membership, not prompt inclusion.
		let selectedPaths = explicitSelectedFilePaths()
		let fileTreeContent = Self.fileTreeContentIfNeeded(
			for: promptContext,
			fileManager: fileManager,
			rootFolders: fileManager.visibleRootFolders,
			selectedFilePaths: selectedPaths,
			filePathDisplay: filePathDisplay,
			onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
			showCodeMapMarkers: !codeMapsGloballyDisabled
		)
		
		let metadataBlock = mcpMetadataBlockIfNeeded(for: promptContext)
		Task {
			// Get git diff based on resolved preset config (not UI state)
			let gitDiff: String? = await {
				guard diffEntries.isEmpty else { return nil }
				switch promptContext.gitInclusion {
				case .none:
					return nil
				case .selected:
					return await self.gitViewModel.getDiffUsing(inclusionMode: .selectedFiles, forceRefreshStatus: true)
				case .complete:
					return await self.gitViewModel.getDiffUsing(inclusionMode: .all, forceRefreshStatus: true)
				}
			}()
			
			let clipboard = await PromptPackagingService.generateDiffClipboardContent(
				instructions: instructions,
				files: fileEntries,
				format: effectiveFormat,
				includeFiles: true,
				filePathDisplay: filePathDisplay,
				allowDiffRewrite: allowDiffRewrite,
				fileTreeContent: fileTreeContent,
				gitDiff: gitDiff,
				includeDatetimeInUserInstructions: includeDatetimeInUserInstructions,
				mcpMetadata: metadataBlock,
				promptSectionsOrder: promptSectionsOrder,
				disabledPromptSections: disabledPromptSections,
				duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop,
				includeMetaPrompts: includeMetaPrompts,
				metaInstructions: metaInstructions
			)
			await MainActor.run {
				NSPasteboard.general.clearContents()
				NSPasteboard.general.setString(clipboard, forType: .string)
			}
		}
	}
	
	func copyToClipboard() {
		// Capture all necessary properties before Task to minimize actor hopping
		let promptContext = resolvePromptContext()
		let metadataBlock = mcpMetadataBlockIfNeeded(for: promptContext)
		let metaInstructions = self.metaInstructions
		let promptText = self.promptText
		let codeMapUsage = promptContext.codeMapUsage
		let fileEntries = fileManager.buildPromptEntries(
			codeMapUsage: codeMapUsage,
			allFileAPIs: tokenCountingViewModel.cachedFileAPIs
		)
		let (diffEntries, _) = PromptPackagingService.partitionPromptEntriesForGitDiff(fileEntries)
		let filePathDisplayOption = self.filePathDisplayOption
		// Tree markers must reflect explicit selection membership, not prompt inclusion.
		let selectedPaths = explicitSelectedFilePaths()
		let fileTreeContent = Self.fileTreeContentIfNeeded(
			for: promptContext,
			fileManager: fileManager,
			rootFolders: fileManager.visibleRootFolders,
			selectedFilePaths: selectedPaths,
			filePathDisplay: filePathDisplayOption,
			onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
			showCodeMapMarkers: !codeMapsGloballyDisabled
		)
		let includeDiffFormatting = false //self.includeDiffFormattingInClipboard
		let includeSavedPrompts = self.includeSavedPromptsInClipboard
		let includeUserPrompt = self.includeUserPromptInClipboard
		let xmlClipboardFormatPreference = self.xmlClipboardFormatPreference
		let includeDatetime = self.includeDatetimeInUserInstructions
		let promptSectionsOrder = self.promptSectionsOrder
		let disabledPromptSections = self.disabledPromptSections
		let duplicateUserInstructions = self.duplicateUserInstructionsAtTop
		let includeFiles = self.includeFilesInClipboard && !fileEntries.isEmpty

		// NEW: Determine active compose tab title (fallback to empty if unavailable)
		let tabTitleForClipboard: String = {
			if let tabID = self.activeComposeTabID,
			let snapshot = self.workspaceManager?.composeTabSnapshot(for: tabID) {
				return snapshot.name
			}
			return ""
		}()

		Task {
			// Get git diff based on resolved preset config (not UI state)
			let gitDiff: String? = await {
				guard diffEntries.isEmpty else { return nil }
				switch promptContext.gitInclusion {
				case .none:
					return nil
				case .selected:
					return await self.gitViewModel.getDiffUsing(inclusionMode: .selectedFiles, forceRefreshStatus: true)
				case .complete:
					return await self.gitViewModel.getDiffUsing(inclusionMode: .all, forceRefreshStatus: true)
				}
			}()
			
			// Use captured values inside the Task
			let clipboardContent = await PromptPackagingService.generateClipboardContent(
				metaInstructions: metaInstructions,
				userInstructions: promptText,
				files: fileEntries,
				fileTreeContent: fileTreeContent,
				gitDiff: gitDiff,
				includeDiffFormatting: includeDiffFormatting,
				includeSavedPrompts: includeSavedPrompts,
				includeFiles: includeFiles,
				includeUserPrompt: includeUserPrompt,
				filePathDisplay: filePathDisplayOption,
				selectedXMLFormat: xmlClipboardFormatPreference,
				includeDatetimeInUserInstructions: includeDatetime,
				mcpMetadata: metadataBlock,
				promptSectionsOrder: promptSectionsOrder,
				disabledPromptSections: disabledPromptSections,
				duplicateUserInstructionsAtTop: duplicateUserInstructions,
				tabTitle: tabTitleForClipboard
			)
			
			await MainActor.run {
				NSPasteboard.general.clearContents()
				NSPasteboard.general.setString(clipboardContent, forType: .string)
			}
		}
	}
	
	// MARK: - Prompt Management Methods
	
	func promptSelection(for context: PromptSelectionContext) -> Set<UUID> {
		switch context {
		case .copy:
			return selectedPromptIDs
		case .chat:
			return selectedPromptIDsForChat
		}
	}

	func defaultPromptIDs(for context: PromptSelectionContext) -> Set<UUID> {
		switch context {
		case .copy:
			let preset = currentCopyPreset()
			let resolved = resolvePromptContext(preset, custom: workingCopyCustomizations)
			let ids = resolved.storedPromptIds ?? preset.storedPromptIds ?? []
			return Set(ids)
		case .chat:
			let preset = currentChatPreset()
			// When useStoredPromptsAsSystem is true with exactly one stored prompt,
			// that prompt is used as the system prompt, not as a meta prompt selection.
			// Return empty set so it doesn't appear in the Prompts button/overlay.
			if (preset.useStoredPromptsAsSystem ?? false),
			let ids = preset.storedPromptIds,
			ids.count == 1 {
				return Set()
			}
			let ids = preset.storedPromptIds ?? []
			return Set(ids)
		}
	}

	func syncPromptSelectionToPreset(for context: PromptSelectionContext, force: Bool = false) {
		let defaults = defaultPromptIDs(for: context)
		switch context {
		case .copy:
			guard force || !hasManualCopyPromptSelection else { return }
			if force || selectedPromptIDs != defaults {
				updatePromptSelection(defaults, for: .copy, markManual: false)
			}
		case .chat:
			guard force || !hasManualChatPromptSelection else { return }
			if force || selectedPromptIDsForChat != defaults {
				updatePromptSelection(defaults, for: .chat, markManual: false)
			}
		}
	}

	func updatePromptSelection(_ newValue: Set<UUID>, for context: PromptSelectionContext, markManual: Bool = true) {
		switch context {
		case .copy:
			let didChange = selectedPromptIDs != newValue
			if didChange {
				selectedPromptIDs = newValue
			}
			hasManualCopyPromptSelection = markManual ? true : false
			// Persist to GlobalSettings when in Manual mode so prompts survive workspace switching
			if didChange && currentCopyPreset().builtInKind == .manual {
				snapshotManualCopySettings(commit: true)
			}
		case .chat:
			let didChange = selectedPromptIDsForChat != newValue
			if didChange {
				selectedPromptIDsForChat = newValue
			}
			hasManualChatPromptSelection = markManual ? true : false
			// Persist to GlobalSettings when in Manual mode
			if didChange && currentChatPreset().id == ChatPreset.BuiltIn.manual.id {
				snapshotManualChatSettings(commit: true)
			}
		}
		updateSelectedInstructions()
	}
	
	/// Restores chat prompt selection from a chat session without triggering manual-mode persistence.
	/// Called when switching between chat sessions/tabs to ensure the UI reflects the correct session state.
	@MainActor
	func restoreChatPromptSelectionFromSession(_ ids: [UUID]) {
		let restored = Set(ids)
		selectedPromptIDsForChat = restored
		
		// Infer "manual" vs "defaults" based on whether restored matches current preset defaults
		let defaults = defaultPromptIDs(for: .chat)
		hasManualChatPromptSelection = (restored != defaults)
		
		updateSelectedInstructions()
	}

	func shouldShowXMLPicker(for context: PromptSelectionContext) -> Bool {
		switch context {
		case .copy:
			let preset = currentCopyPreset()
			let resolved = resolvePromptContext(preset, custom: workingCopyCustomizations)
			return (resolved.xmlFormat != nil) || (preset.xmlFormat != nil)
		case .chat:
			let preset = currentChatPreset()
			return preset.mode == .proEdit
		}
	}

	func addStoredPrompt(title: String, content: String) -> StoredPrompt {
		let newPrompt = StoredPrompt(id: UUID(), title: title, content: content)
		storedPrompts.append(newPrompt)
		saveStoredPrompts()
		updateMetaInstructions()
		return newPrompt
	}
	
	func removeStoredPrompt(_ prompt: StoredPrompt) {
		storedPrompts.removeAll { $0.id == prompt.id }
		if selectedPromptIDs.contains(prompt.id) {
			var currentCopySelection = selectedPromptIDs
			currentCopySelection.remove(prompt.id)
			updatePromptSelection(currentCopySelection, for: .copy)
		}
		if selectedPromptIDsForChat.contains(prompt.id) {
			var currentChatSelection = selectedPromptIDsForChat
			currentChatSelection.remove(prompt.id)
			updatePromptSelection(currentChatSelection, for: .chat)
		}
		saveStoredPrompts()
	}
	
	func updateStoredPrompt(_ prompt: StoredPrompt) {
		if let index = storedPrompts.firstIndex(where: { $0.id == prompt.id }) {
			var updated = prompt
			// Mark built-in prompts as user-edited so auto-upgrades are skipped
			if builtInPromptIDs.contains(prompt.id) {
				updated.isUserEdited = true
			}
			storedPrompts[index] = updated
			saveStoredPrompts()
			updateSelectedInstructions()
		}
	}
	
	/// Clears out all saved prompts and re-adds the default ones.
	/// This helps users fix corrupted data quickly.
	func resetUserPrompts() {
		// Clear in-memory prompts
		storedPrompts.removeAll()
		
		// Write the empty array to the file
		saveStoredPrompts()
		
		// Re-add the built-in defaults
		insertDefaultPromptsIfNeeded()
		
		// Save again with the defaults
		saveStoredPrompts()
		
		// Update selected instructions
		selectedPromptIDs.removeAll()
		updateSelectedInstructions()
	}
	
	func resetBuiltInPrompts() {
		let builtInDefaults = [architectPrompt, engineerPrompt, mcpPairProgramPrompt, mcpAgentPrompt, reviewPrompt]
		var didMutate = false
		
		for defaultPrompt in builtInDefaults {
			if let index = storedPrompts.firstIndex(where: { $0.id == defaultPrompt.id }) {
				if storedPrompts[index] != defaultPrompt {
					storedPrompts[index] = defaultPrompt
					didMutate = true
				}
			} else {
				storedPrompts.append(defaultPrompt)
				didMutate = true
			}
		}
		
		if didMutate {
			reorderBuiltInPrompts()
			saveStoredPrompts()
			updateSelectedInstructions()
		}
	}
	
	private func reorderBuiltInPrompts() {
		let builtInOrder = [
			architectPrompt.id,
			engineerPrompt.id,
			mcpPairProgramPrompt.id,
			mcpAgentPrompt.id,
			reviewPrompt.id
		]
		
		let orderedBuiltIns = builtInOrder.compactMap { id in
			storedPrompts.first(where: { $0.id == id })
		}
		
		let remainingPrompts = storedPrompts.filter { prompt in
			!builtInOrder.contains(prompt.id)
		}
		
		storedPrompts = orderedBuiltIns + remainingPrompts
	}
	
	func selectNewPrompt(_ prompt: StoredPrompt, context: PromptSelectionContext = .copy) {
		var next = promptSelection(for: context)
		next.insert(prompt.id)
		updatePromptSelection(next, for: context)
	}
	
	func togglePromptSelection(_ prompt: StoredPrompt, in context: PromptSelectionContext = .copy) {
		var next = promptSelection(for: context)
		if next.contains(prompt.id) {
			next.remove(prompt.id)
		} else {
			next.insert(prompt.id)
		}
		updatePromptSelection(next, for: context)
	}
	
	func updateMetaInstructions() {
		// Update regular meta instructions (stored prompts only, NOT system prompts)
		metaInstructions = storedPrompts
			.filter { selectedPromptIDs.contains($0.id) }
			.map { MetaInstruction(title: $0.title, content: $0.content) }
		
		// Update chat meta instructions
		metaInstructionsForChat = storedPrompts
			.filter { selectedPromptIDsForChat.contains($0.id) }
			.map { MetaInstruction(title: $0.title, content: $0.content) }
		
		// For token counting, include both stored prompts AND MCP system prompts
		// Note: XML-related prompts (codeEditDiff, architectPlan) are counted separately via xmlFormattingPrompt
		var allInstructionsForCounting = metaInstructions.map { $0.content }
		
		// Add ONLY MCP system prompt content for token counting (if present)
		// XML prompts are already counted via xmlFormattingPrompt in TokenCountingViewModel
		let resolved = resolvePromptContext()
		if let flavor = resolved.systemPromptFlavor {
			// Only add MCP-specific prompts, not XML-related ones
			let isMCPPrompt = [SystemPromptFlavor.mcpAgent, .mcpPairProgram, .mcpDiscover].contains(flavor)
			if isMCPPrompt {
				let language = "Swift"  // Default language
				let systemContent = SystemPromptService.systemPrompt(for: flavor, language: language)
				if !systemContent.isEmpty {
					// Prepend MCP system prompt content for token counting
					allInstructionsForCounting.insert(systemContent, at: 0)
				}
			}
		}
		
		selectedInstructionsText = allInstructionsForCounting.joined(separator: "\n\n")
		isDirty = true
	}
	
	func updateSelectedInstructions() {
		updateMetaInstructions()
	}
	
	func saveStoredPrompts() {
		PromptStorage.shared.savePrompts(storedPrompts)
	}
	
	func exportPrompts(to url: URL) throws {
		try PromptStorage.shared.exportPrompts(to: url, prompts: storedPrompts)
	}
	
	func importPrompts(from url: URL) throws -> Int {
		let external = try PromptStorage.shared.loadExternalPrompts(from: url)
		let (merged, addedCount) = PromptStorage.shared.mergeExternalPrompts(
			current: storedPrompts,
			external: external
		)
		if addedCount > 0 {
			storedPrompts = merged
			saveStoredPrompts()
			updateSelectedInstructions()  // refresh anything that depends on storedPrompts
		}
		return addedCount
	}
	
	/// Migrate prompts from UserDefaults to file storage if needed
	private func migratePromptsFromDefaultsIfNeeded() {
		let oldDefaultsKey = "StoredPrompts"
		let didMigrateKey = "DidMigratePrompts"

		let defaults = UserDefaults.standard

		// Only migrate once
		guard defaults.bool(forKey: didMigrateKey) == false else {
			return
		}

		if let data = defaults.data(forKey: oldDefaultsKey),
		let oldPrompts = try? JSONDecoder().decode([StoredPrompt].self, from: data) {
			// Write them to the new JSON-based storage
			print("📦 Migrating \(oldPrompts.count) prompt(s) from UserDefaults to file storage...")
			PromptStorage.shared.savePrompts(oldPrompts)

			// Remove from user defaults
			defaults.removeObject(forKey: oldDefaultsKey)
			print("✓ Migration complete")
		}

		// Mark migration as done, so we don't do it again
		defaults.set(true, forKey: didMigrateKey)
	}
	
	/// Checks if a persisted built-in prompt matches a known previous canonical version.
	/// Exact matches are preferred so we do not overwrite user-customized prompts.
	private func isKnownPreviousCanonical(_ prompt: StoredPrompt) -> Bool {
		if let previousVariants = previousCanonicalBuiltIns[prompt.id],
		   previousVariants.contains(where: { $0.title == prompt.title && $0.content == prompt.content }) {
			return true
		}

		guard let fingerprintGroups = previousCanonicalFingerprints[prompt.id] else {
			return false
		}
		// Match if ALL phrases in ANY single fingerprint group are present
		return fingerprintGroups.contains { group in
			group.allSatisfy { prompt.content.contains($0) }
		}
	}

	/// Upgrades the planning prompt only when it still matches a known old built-in default.
	/// Prompts that do not match a known canonical snapshot or fingerprint are preserved as user-customized.
	private func upgradePlanningPromptIfNeeded() {
		if customPlanningPrompt.isEmpty {
			customPlanningPrompt = architectPrompt.content
			return
		}

		if customPlanningPrompt == architectPrompt.content {
			return
		}

		let planningPromptCandidate = StoredPrompt(
			id: architectPrompt.id,
			title: architectPrompt.title,
			content: customPlanningPrompt
		)

		if isKnownPreviousCanonical(planningPromptCandidate) {
			customPlanningPrompt = architectPrompt.content
		}
	}

	/// Ensure the default prompts (Architect, Engineer, MCP Pair Program, MCP Agent, MCP Plan, and Review) are available
	private func insertDefaultPromptsIfNeeded() {
		// If architectPrompt not found, add it
		if !storedPrompts.contains(where: { $0.id == architectPrompt.id }) {
			storedPrompts.append(architectPrompt)
		}
		
		// If engineerPrompt not found, add it
		if !storedPrompts.contains(where: { $0.id == engineerPrompt.id }) {
			storedPrompts.append(engineerPrompt)
		}
		
		// If mcpPairProgramPrompt not found, add it
		if !storedPrompts.contains(where: { $0.id == mcpPairProgramPrompt.id }) {
			storedPrompts.append(mcpPairProgramPrompt)
		}
		
		// If mcpAgentPrompt not found, add it
		if !storedPrompts.contains(where: { $0.id == mcpAgentPrompt.id }) {
			storedPrompts.append(mcpAgentPrompt)
		}
		
        // mcpDiscover is now a built-in system prompt; do not add as stored prompt
		
		// If reviewPrompt not found, add it
		if !storedPrompts.contains(where: { $0.id == reviewPrompt.id }) {
			storedPrompts.append(reviewPrompt)
		}
	}
	
	func loadStoredPrompts() {
		// Attempt the migration first (no-op if already done)
		migratePromptsFromDefaultsIfNeeded()

		// Now load from new JSON storage
		let loadResult = PromptStorage.shared.loadPrompts()

		// Track the count before we make changes to determine if we need to save
		let countBeforeLoad = storedPrompts.count

		// Handle the load result
		let loadedPrompts: [StoredPrompt]
	
		switch loadResult {
		case .success(let prompts):
			loadedPrompts = prompts
		case .failure(let error):
			// File exists but couldn't be loaded - DO NOT overwrite!
			print("⚠️ CRITICAL: Cannot load prompts file, aborting to prevent data loss")
			print("⚠️ Error details: \(error)")
			print("⚠️ Keeping current in-memory prompts. User should check file at:")
			print("⚠️ ~/Library/Application Support/com.pvncher.repoprompt/SavedPrompts.json")

			// Keep whatever prompts we have in memory, don't save
			updateMetaInstructions()
			return
		}
	
		// Separate built-in prompts from user prompts, upgrading unedited built-ins
		let builtInIds = Set(builtInCanonical.keys)
		var resolvedBuiltIns: [UUID: StoredPrompt] = [:]
		var userPrompts: [StoredPrompt] = []
		var needsSave = false

		for prompt in loadedPrompts {
			guard builtInIds.contains(prompt.id) else {
				userPrompts.append(prompt)
				continue
			}

			guard let canonical = builtInCanonical[prompt.id] else { continue }

			if prompt.content == canonical.content && prompt.title == canonical.title {
				// Already up to date
				resolvedBuiltIns[prompt.id] = prompt
			} else if isKnownPreviousCanonical(prompt) {
				// Content matches a known previous canonical version — safe to upgrade,
				// even if an earlier release incorrectly marked it as user-edited.
				resolvedBuiltIns[prompt.id] = canonical
				needsSave = true
			} else if prompt.isUserEdited {
				// User explicitly edited this prompt — keep their version
				resolvedBuiltIns[prompt.id] = prompt
			} else {
				// Content differs from canonical and all known previous versions.
				// This means the user edited it before we started tracking isUserEdited.
				var edited = prompt
				edited.isUserEdited = true
				resolvedBuiltIns[prompt.id] = edited
				needsSave = true
			}
		}

		// Add any built-ins that weren't in the persisted data at all
		let orderedBuiltIns: [StoredPrompt] = [architectPrompt, engineerPrompt, mcpPairProgramPrompt, mcpAgentPrompt, reviewPrompt].map { canonical in
			if let resolved = resolvedBuiltIns[canonical.id] {
				return resolved
			}
			needsSave = true
			return canonical
		}

		// Reorder: built-in prompts first, then user prompts
		storedPrompts = orderedBuiltIns + userPrompts

		if needsSave {
			print("✓ Built-in prompts updated, saving...")
			saveStoredPrompts()
		}

		updateMetaInstructions()
		syncPromptSelectionToPreset(for: .copy, force: false)
		syncPromptSelectionToPreset(for: .chat, force: false)
	}
	
	// MARK: - AI Query & Chat Methods
	
	func updateAIQueriesService(_ newService: AIQueriesService?) {
		self.aiQueriesService = newService
	}
	
	func sendPrompt() async throws {
		guard !isQueryInProgress else { return }
		
		await MainActor.run {
			isQueryInProgress = true
			isCancellable = true
		}
		
		do {
			guard let aiResponseViewModel = aiResponseViewModel else {
				throw PromptError.aiResponseViewModelNotAvailable
			}
			
			switch queryType {
			case .compose:
				/*
				selectedModel = AIModel(rawValue: preferredModel) ?? .claude4Sonnet
				let systemPrompt = SystemPromptService.getDiffGenerationPrompt()
				let aiMessage = await PromptPackagingService.generatePrompt(
					systemPrompt: systemPrompt,
					metaInstructions: selectedInstructionsText,
					userInstructions: promptText,
					files: fileManager.selectedFiles,
					includeFileTree: includeFolderDirectory,
					rootFolders: fileManager.rootFolders
				)
				try await aiQueriesService.updateProvider(model: selectedModel)
				let stream = try await aiQueriesService.sendPrompt(aiMessage)
				try await processStream(stream)
				*/
				break
			case .diff:
				await MainActor.run {
					//aiResponseViewModel.updateQueryIdentifier(self.queryIdentifier)
					aiResponseViewModel.updateRawOutput("")
					aiResponseViewModel.clearResponses()
				}
				// Process the parsed changes from DiffViewModel
				let changes = await diffViewModel.createFileChanges()
				await aiResponseViewModel.updateResponses(changes)
				await aiResponseViewModel.finalizeResponses()
			}
			
			// Clean up after successful completion
			await MainActor.run {
				isQueryInProgress = false
				isCancellable = false
			}
		} catch {
			// Clean up after error
			await MainActor.run {
				isQueryInProgress = false
				isCancellable = false
			}
			throw error
		}
	}
	
	private func processStream(_ stream: AsyncThrowingStream<(String, [FileChanges]?, String?, Bool), Error>) async throws {
		do {
			for try await (rawOutput, responses, summary, isFinalized) in stream {
				if Task.isCancelled {
					throw CancellationError()
				}
				
				await MainActor.run { [weak self] in
					self?.aiResponseViewModel?.updateRawOutput(rawOutput)
					
					if let summary = summary {
						self?.aiResponseViewModel?.updateOverallSummary(summary)
					}
				}
				
				if let responses = responses {
					await self.aiResponseViewModel?.updateResponses(responses)
				}
				
				if isFinalized {
					await self.aiResponseViewModel?.finalizeResponses()
					await MainActor.run { [weak self] in
						self?.isCancellable = false
					}
				}
			}
		} catch {
			if error is CancellationError {
				await MainActor.run {
					self.aiResponseViewModel?.updateOverallSummary("Query cancelled by user.")
				}
			} else {
				throw error
			}
		}
	}
	
	private func processDiffStream(_ stream: AsyncThrowingStream<FileChanges, Error>) async throws {
		let accumulator = FileChangesAccumulator()
		
		do {
			for try await fileChange in stream {
				if Task.isCancelled {
					throw CancellationError()
				}
				
				await accumulator.add(fileChange)
				
				let allChanges = await accumulator.getAll()
				await self.aiResponseViewModel?.updateResponses(allChanges)
			}
			
			await self.aiResponseViewModel?.finalizeResponses()
			await MainActor.run { [weak self] in
				self?.isCancellable = false
			}
		} catch {
			if error is CancellationError {
				await MainActor.run { [weak self] in
					self?.aiResponseViewModel?.updateOverallSummary("Query cancelled by user.")
				}
			} else {
				throw error
			}
		}
	}
	
	func cancelQuery() {
		guard isCancellable else { return }
		Task { @MainActor in
			aiQueriesService?.cancelQuery()
			isQueryInProgress = false
			isCancellable = false
		}
	}
	
	@MainActor
	func clearPrompt() {
		promptText = ""
		Task {
			await fileManager.clearSelection(persistWorkspace: true)
			// Selection cleared - heavy recalculation
			tokenCountingViewModel.markDirty(.selection)
		}
	}
	
	func generateNewQueryIdentifier(queryType: QueryType) {
		queryIdentifier = UUID()
		self.queryType = queryType
		aiResponseViewModel?.updateQueryIdentifier(queryIdentifier)
	}
	
	func sendPromptToChatView() {
		sendPromptAction?()
	}
	
	/// The instructions of a compose tab with its Context Builder plan underneath, or the instructions alone without a plan.
	/// Without a tab it uses the active compose tab.
	func instructionsWithPlan(forTab tabID: UUID? = nil) -> String {
		guard let targetTabID = tabID ?? activeComposeTabID else { return promptText }
		let instructions = targetTabID == activeComposeTabID
			? promptText
			: workspaceManager?.composeTabSnapshot(for: targetTabID)?.promptText ?? ""
		return DiscoverAgentViewModel.composeInstructionsAndPlan(instructions: instructions, plan: generatedPlanTextProvider?(targetTabID))
	}
	
	func sendTextToAgentView(_ text: String) {
		sendTextToAgentAction?(text)
	}
	
	func sendInstructionsToAgentView() {
		sendTextToAgentView(instructionsWithPlan())
	}
	
	func sendCopyPromptToAgentView() {
		let cfg = resolvePromptContext(currentCopyPreset(), custom: workingCopyCustomizations)
		let promptText = instructionsWithPlan()
		Task {
			let text = await buildClipboard(for: cfg, promptTextOverride: promptText)
			sendTextToAgentView(text)
		}
	}
	
	// Current preset resolvers with fallbacks when managers are empty or IDs are nil
	func currentCopyPreset() -> CopyPreset {
		if let id = selectedCopyPresetID,
			let p = CopyPresetManager.shared.preset(with: id) {
			return p
		}
		return BuiltInCopyPresets.standard
	}
	
	func currentChatPreset() -> ChatPreset {
		if let id = selectedChatPresetID {
			return resolvedChatPreset(for: id)
		}
		// Default to Edit to match the UI's initial selection
		return ChatPreset.BuiltIn.edit
	}
	
	private func resolvedChatPreset(for id: UUID) -> ChatPreset {
		if let preset = ChatPresetManager.shared.preset(with: id) {
			return preset
		}
		// Fall back to built-in presets by stable IDs even if the manager
		// hasn't finished loading yet, to avoid mode/UI mismatches.
		if id == ChatPreset.BuiltIn.manual.id { return ChatPreset.BuiltIn.manual }
		if id == ChatPreset.BuiltIn.chat.id   { return ChatPreset.BuiltIn.chat }
		if id == ChatPreset.BuiltIn.plan.id   { return ChatPreset.BuiltIn.plan }
		if id == ChatPreset.BuiltIn.edit.id   { return ChatPreset.BuiltIn.edit }
		if id == ChatPreset.BuiltIn.proEdit.id { return ChatPreset.BuiltIn.proEdit }
		if id == ChatPreset.BuiltIn.review.id { return ChatPreset.BuiltIn.review }
		return ChatPreset.BuiltIn.edit
	}
	
	// Selection mutators
	func selectCopyPreset(_ id: UUID, applySettings: Bool = true, restoreManualSnapshot: Bool = true) {
		let wasManual = (selectedCopyPresetID == BuiltInCopyPresets.manual.id)
		let willBeManual = (id == BuiltInCopyPresets.manual.id)

		// Preserve RESOLVED settings when leaving a non-Manual preset
		// Capture on ANY transition away from a non-Manual preset (to handle indirect paths via Standard)
		if restoreManualSnapshot && !wasManual && preservedCustomizations == nil {
			let currentPreset = currentCopyPreset()
			let resolved = resolvePromptContext(currentPreset, custom: workingCopyCustomizations)
			if resolved.xmlFormat != nil || resolved.systemPromptFlavor != nil {
				var customizations = CopyCustomizations()
				customizations.xmlFormat = resolved.xmlFormat
				customizations.systemPromptFlavor = resolved.systemPromptFlavor
				preservedCustomizations = customizations
			}
		}

		if wasManual && !willBeManual {
			snapshotManualCopySettings(commit: true)
			preservedCustomizations = nil
		}

		guard selectedCopyPresetID != id else {
			// If toggling to Manual while already Manual, still restore snapshot (idempotent)
			if willBeManual && restoreManualSnapshot {
				restoreManualCopySettingsIfAvailable()
			}
			return
		}

		// Track the last non-manual preset before switching
		if let currentID = selectedCopyPresetID,
			currentID != BuiltInCopyPresets.manual.id,
			id == BuiltInCopyPresets.manual.id {
			// Switching TO manual from a non-manual preset - persist it
			persistLastNonManualCopyPreset(presetID: currentID)
		}
		selectedCopyPresetID = id

		// Apply preset settings if requested (but not when entering Manual)
		if applySettings && !willBeManual {
			let preset = CopyPresetManager.shared.preset(with: id) ?? BuiltInCopyPresets.standard
			// Clear ALL non-manual overrides to avoid leaking manual tweaks into built-in presets
			if workingCopyCustomizations.hasCustomizations {
				var overrides = workingCopyCustomizations
				overrides.systemPromptFlavor = nil
				overrides.xmlFormat = nil
				overrides.gitInclusion = nil
				overrides.fileTreeMode = nil
				overrides.codeMapUsage = nil
				overrides.includeFiles = nil
				overrides.includeUserPrompt = nil
				overrides.includeMetaPrompts = nil
				overrides.includeFileTree = nil
				workingCopyCustomizations = overrides
			}

			let cfg = resolvePromptContext(preset, custom: workingCopyCustomizations)

			// Apply file tree setting
			fileTreeOption = cfg.fileTreeMode

			// Apply raw preset codemap setting. A global override affects effective output only.
			codeMapUsage = Self.resolveCopyCodeMapUsage(
				isManualPreset: false,
				customCodeMapUsage: nil,
				presetCodeMapUsage: preset.codeMapUsage,
				uiCodeMapUsage: codeMapUsage,
				globallyDisabled: false
			)

			// Apply git inclusion setting (3-way mapping)
			let gitMode: GitDiffInclusionMode
			switch cfg.gitInclusion {
			case .none:     gitMode = .none
			case .selected: gitMode = .selectedFiles
			case .complete: gitMode = .all
			}
			gitDiffInclusionModeForCopy = gitMode
		}

		if willBeManual {
			if applySettings && restoreManualSnapshot {
				restoreManualCopySettingsIfAvailable()
			}
			if restoreManualSnapshot, let preserved = preservedCustomizations {
				workingCopyCustomizations = preserved
				preservedCustomizations = nil
				markSettingsDirty()
			}
		}

		// Ensure codemap scanning runs when the newly selected preset requires it.
		let presetForScanning = CopyPresetManager.shared.preset(with: id) ?? BuiltInCopyPresets.standard
		let cfgForScanning = resolvePromptContext(presetForScanning, custom: workingCopyCustomizations)
		if cfgForScanning.codeMapUsage != .none {
			Task { await fileManager.setCodeScanEnabled(true) }
		}

		// Only force-sync when switching to a non-manual preset
		if !willBeManual {
			syncPromptSelectionToPreset(for: .copy, force: true)
		}

		// Presets can toggle includes (files/user/meta/tree), xml/system flavor, etc.
		// Treat as settings change to rebuild baseline immediately.
		tokenCountingViewModel.markDirty(.settings)
	}
	
	@MainActor
	func selectChatPreset(_ id: UUID) {
		let preset = resolvedChatPreset(for: id)
		applyChatPreset(preset, using: id)
	}
	
	// MARK: - Manual-by-Intent Methods
	
	/// Ensures manual mode is active when user attempts to customize settings
	/// Returns true if switched to manual, false if already manual or blocked
	@MainActor
	func ensureManualModeOnUserCustomization() -> Bool {
		guard !isApplyingPresetOverrides else { return false }
		if currentCopyPreset().builtInKind != .manual {
			// When user customizes in a non-manual preset, switch to Manual
			// but DON'T snapshot yet - the snapshot will happen when leaving Manual
			selectCopyPreset(BuiltInCopyPresets.manual.id, applySettings: false, restoreManualSnapshot: false)
			return true
		}
		return false
	}
	
	@MainActor
	private func ensureManualChatPresetOnUserCustomization() {
		guard !isApplyingChatPreset else { return }
		if currentChatPreset().id != ChatPreset.BuiltIn.manual.id {
			// Same policy as copy: preserve current edited chat settings as Manual baseline
			snapshotManualChatSettings(commit: true)
			// also persist the "last non-manual" preset for banner/restore
			persistLastNonManualChatPreset(current: currentChatPreset())
			applyChatPreset(ChatPreset.BuiltIn.manual, using: ChatPreset.BuiltIn.manual.id)
		}
	}
	
	@MainActor
	func ensureManualPresetFor(context: PromptSelectionContext) {
		switch context {
		case .copy:
			_ = ensureManualModeOnUserCustomization()
		case .chat:
			ensureManualChatPresetOnUserCustomization()
		}
	}

	// MARK: - Manual snapshots (persisted)

	private func snapshotManualCopySettings(commit: Bool) {
		guard let workspaceID = currentWorkspaceID else { return }
		var s = settingsManager.copySettings(for: workspaceID)
		let sanitizedManualCustomizations = workingCopyCustomizations.removingCodeMapUsageOverride()
		s.manualFileTreeOption = fileTreeOption
		s.manualCodeMapUsage = codeMapUsage
		s.manualGitInclusion = gitDiffInclusionModeForCopy
		s.manualSelectedPromptIDs = selectedPromptIDs
		s.manualHasManualPromptSelection = hasManualCopyPromptSelection
		s.manualWorkingCopyCustomizations = sanitizedManualCustomizations.hasCustomizations
			? sanitizedManualCustomizations
			: nil
		settingsManager.updateCopySettings(s, commit: commit)
	}

	private func restoreManualCopySettingsIfAvailable() {
		guard let workspaceID = currentWorkspaceID else { return }
		let s = settingsManager.copySettings(for: workspaceID)
		let sanitizedManualCustomizations = s.manualWorkingCopyCustomizations?
			.removingCodeMapUsageOverride()
		let persistedManualCustomizations = sanitizedManualCustomizations?.hasCustomizations == true
			? sanitizedManualCustomizations
			: nil
		if let v = s.manualFileTreeOption { fileTreeOption = v }
		if let v = s.manualCodeMapUsage { codeMapUsage = v }
		if let v = s.manualGitInclusion { gitDiffInclusionModeForCopy = v }
		if let v = s.manualSelectedPromptIDs {
			selectedPromptIDs = v
		}
		if let v = s.manualHasManualPromptSelection { hasManualCopyPromptSelection = v }
		workingCopyCustomizations = persistedManualCustomizations ?? .init()
		if persistedManualCustomizations != s.manualWorkingCopyCustomizations {
			var updatedSettings = s
			updatedSettings.manualWorkingCopyCustomizations = persistedManualCustomizations
			settingsManager.updateCopySettings(updatedSettings, commit: true)
		}
		updateSelectedInstructions()
	}

	private func snapshotManualChatSettings(commit: Bool) {
		guard let workspaceID = currentWorkspaceID else { return }
		var s = settingsManager.chatSettings(for: workspaceID)
		s.manualFileTreeOption = fileTreeOptionForChat
		s.manualCodeMapUsage = codeMapUsageForChat
		s.manualGitInclusion = gitDiffInclusionModeForChat
		s.manualPlanActMode = planActMode
		s.manualProFileEdits = proFileEdits
		s.manualSelectedPromptIDs = selectedPromptIDsForChat
		s.manualHasManualPromptSelection = hasManualChatPromptSelection
		settingsManager.updateChatSettings(s, commit: commit)
	}

	private func restoreManualChatSettingsIfAvailable() {
		guard let workspaceID = currentWorkspaceID else { return }
		let s = settingsManager.chatSettings(for: workspaceID)
		if let v = s.manualFileTreeOption { fileTreeOptionForChat = v }
		if let v = s.manualCodeMapUsage { codeMapUsageForChat = v }
		if let v = s.manualGitInclusion { gitDiffInclusionModeForChat = v }
		if let v = s.manualPlanActMode { planActMode = v }
		if let v = s.manualProFileEdits { proFileEdits = v }
		if let v = s.manualSelectedPromptIDs { selectedPromptIDsForChat = v }
		if let v = s.manualHasManualPromptSelection { hasManualChatPromptSelection = v }
		updateSelectedInstructions()
	}

	private func persistLastNonManualChatPreset(current: ChatPreset) {
		guard let workspaceID = currentWorkspaceID else { return }
		var s = settingsManager.chatSettings(for: workspaceID)
		s.lastNonManualChatPresetID = current.id
		s.lastNonManualChatPresetName = current.name
		settingsManager.updateChatSettings(s, commit: true)
		lastNonManualChatPresetID = current.id
		lastNonManualChatPresetName = current.name
	}

	private func persistLastNonManualCopyPreset(presetID: UUID) {
		guard let workspaceID = currentWorkspaceID else { return }
		var s = settingsManager.copySettings(for: workspaceID)
		s.lastNonManualCopyPresetID = presetID
		settingsManager.updateCopySettings(s, commit: true)
		lastNonManualCopyPresetID = presetID
	}

	@MainActor
	func applyXMLFormatOverride(_ desiredFormat: ApplyPromptFormat?, for context: PromptSelectionContext) {
		switch context {
		case .copy:
			var overrides = workingCopyCustomizations
			if overrides.xmlFormat != desiredFormat {
				overrides.xmlFormat = desiredFormat
				workingCopyCustomizations = overrides
				markSettingsDirty()
				tokenCountingViewModel.markPromptDirty()
			}
			
			if let desiredFormat {
				xmlCopyPromptFormat = desiredFormat
			}
		case .chat:
			// Chat presets currently rely on copy configuration when composing.
			// We intentionally avoid mutating chat state here until a dedicated
			// chat XML workflow exists.
			break
		}
	}
	
	@MainActor
	func applySystemPromptOverride(_ flavor: SystemPromptFlavor?, for context: PromptSelectionContext) {
		switch context {
		case .copy:
			var overrides = workingCopyCustomizations
			if overrides.systemPromptFlavor != flavor {
				overrides.systemPromptFlavor = flavor
				workingCopyCustomizations = overrides
				markSettingsDirty()
				// Update meta instructions to include the new system prompt content
				updateMetaInstructions()
				tokenCountingViewModel.markPromptDirty()
			}
		case .chat:
			// System prompt overrides for chat presets are managed through chat presets themselves.
			break
		}
	}
	
	/// Switches to manual mode for editing (used by lock overlay)
	@MainActor
	func switchToManualForEditing() {
		selectCopyPreset(BuiltInCopyPresets.manual.id)
	}
	
	/// Applies preset overrides to the current settings
	@MainActor
	func applyCopyPresetOverridesFromSelection(_ preset: CopyPreset) {
		isApplyingPresetOverrides = true
		defer { isApplyingPresetOverrides = false }
		
		if let ft = preset.fileTreeMode {
			self.fileTreeOption = ft
			self.markSettingsDirty()
		}
		if let cm = preset.codeMapUsage {
			self.codeMapUsage = cm
			self.markSettingsDirty()
		}
		if let gi = preset.gitInclusion {
			switch gi {
			case .none: 
				gitViewModel.gitDiffInclusionMode = .none
			case .selected: 
				gitViewModel.gitDiffInclusionMode = .selectedFiles
			case .complete:
				gitViewModel.gitDiffInclusionMode = .all
			}
		} else {
			// New behavior: when a preset does not specify git inclusion,
			// reset to the safe default (.none) so git doesn't stay "sticky"
			gitViewModel.gitDiffInclusionMode = .none
		}
	}
	
	
	func packagePrompt(
		conversation: [ConversationEntry],
		overrideModel: AIModel? = nil,
		overridePromptConfig: PromptContextResolved? = nil,
		overrideChatPreset: ChatPreset? = nil,
		overrideMode: PlanActMode? = nil,
		gitInclusionOverride: GitInclusion? = nil,
		gitBaseOverride: String? = nil,
		selectionOverride: StoredSelection? = nil
	) async -> AIMessage {
		let activeModel = overrideModel ?? preferredAIModel
		
		// Use pro file edit based on the specified or current chat preset
		let preset = overrideChatPreset ?? currentChatPreset()
		var resolvedConfig: PromptContextResolved = {
			if let overridePromptConfig {
				return overridePromptConfig
			}
			if let chatResolved = resolvedPromptContext(from: preset) {
				return chatResolved
			}
			return resolvePromptContext()
		}()
		if let gitInclusionOverride {
			resolvedConfig.gitInclusion = gitInclusionOverride
		}
		let activeConfig = applyingGlobalCodeMapOverride(resolvedConfig)
		let useProFileEdit: Bool = {
			// Pro Edit preset → use Pro Edit behavior.
			if preset.mode == .proEdit {
				return true
			}
			// Manual preset → respect user's toggle
			if preset.id == ChatPreset.BuiltIn.manual.id {
				return proFileEdits
			}
			// Other presets → standard editing
			return false
		}()
		
		// Determine effective mode (preserving previous behavior)
		let effectiveMode: PlanActMode = {
			if let override = overrideMode { return override }
			// For Manual preset, use the UI's planActMode (so that manual respects .plan/.edit etc)
			if preset.id == ChatPreset.BuiltIn.manual.id {
				return self.planActMode
			}
            switch preset.mode {
			case .chat:    return .chat
			case .plan:    return .plan
			case .edit:    return .edit
			case .proEdit: return .edit
			case .review:  return .review
            }
        }()
		
		// Identify a stored prompt to be used as SYSTEM prompt when configured
		let idsCandidate = activeConfig.storedPromptIds ?? preset.storedPromptIds
		var systemStoredPrompt: StoredPrompt? = nil
		if (preset.useStoredPromptsAsSystem ?? false),
			let ids = idsCandidate,
			ids.count == 1,
			let only = ids.first,
			let found = storedPrompts.first(where: { $0.id == only }) {
			systemStoredPrompt = found
		}
		let useStoredAsSystem = (systemStoredPrompt != nil)
		
		// Build system prompt (generic rules; no "isReviewPreset")
		var systemPrompt: String
		var addWarning = true
		switch effectiveMode {
		case .plan:
			systemPrompt = customPlanningPrompt.isEmpty ? architectPrompt.content : customPlanningPrompt
			systemPrompt += "\n\nAlways include a chatname in your response that describes the current chat. Put it on it's own line for easy parsing, and format it like so <chatName=\\\"Unique name describing user request\\\"/>"
			systemPrompt += "\n\nProvide your response in clean, well-formatted markdown. Use proper headings, lists, code blocks, and other markdown elements to make your response easy to read and understand."
			addWarning = false
		case .chat, .review:
			if let sp = systemStoredPrompt {
				// Use the configured stored prompt as SYSTEM prompt
				systemPrompt = sp.content
				systemPrompt += "\n\nAlways include a chatname in your response that describes the current chat. Put it on it's own line for easy parsing, and format it like so <chatName=\"Unique name describing user request\"/>"
				systemPrompt += "\n\nProvide your response in clean, well-formatted markdown. Use proper headings, lists, code blocks, and other markdown elements to make your response easy to read and understand."
				addWarning = false
			} else {
				// Default chat prompt
				systemPrompt = getChatPrompt()
				addWarning = false
			}
		case .edit:
			if useProFileEdit {
				let lang = SystemPromptService.predominantLanguage(from: selectedFilesForPrompt(selectionOverride))
				systemPrompt = SystemPromptService.architectPrompt(language: lang)
				// Keep default addWarning = true (matches previous semantics)
			} else {
				systemPrompt = getSystemPrompt(for: activeModel)
				addWarning = targetFileEditFormat(for: activeModel) != .none
			}
		}
		
		// Capture all needed properties before async operations
		let filePathDisplay = self.filePathDisplayOption
		let temperature = setModelTemperature ? modelTemperature : nil
		
		// Use override prompt config if provided, else default to current state
		let effectiveCodeMapUsage = activeConfig.codeMapUsage
		let includeFileTree = activeConfig.includeFileTree
		
		let allFileAPIs = tokenCountingViewModel.cachedFileAPIs
		let selectedFiles = selectedFilesForPrompt(selectionOverride)
		let fileEntries: [PromptFileEntry] = {
			if let selectionOverride {
				return fileManager.buildPromptEntries(
					for: selectionOverride,
					codeMapUsage: effectiveCodeMapUsage,
					allFileAPIs: allFileAPIs
				)
			}
			return fileManager.buildPromptEntries(
				codeMapUsage: effectiveCodeMapUsage,
				allFileAPIs: allFileAPIs
			)
		}()
		let (diffEntries, codeEntries) = PromptPackagingService.partitionPromptEntriesForGitDiff(fileEntries)
		let selectedCodeFiles = codeEntries.map(\.file)
		
		// Build file contents with effective code map usage
		let fileBlocks = await PromptPackagingService.generateFileContents(
			codeEntries,
			filePathDisplay: filePathDisplay
		)
		
		// Build file tree + code-map according to override (non-mutating)
		let fileTreeString: String = {
			guard includeFileTree else { return "" }
			let selectedPaths = explicitSelectedFilePaths(for: selectionOverride)
			let tree = Self.fileTreeContentIfNeeded(
				for: activeConfig,
				fileManager: fileManager,
				rootFolders: fileManager.visibleRootFolders,
				selectedFilePaths: selectedPaths,
				filePathDisplay: filePathDisplay,
				onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
				showCodeMapMarkers: !codeMapsGloballyDisabled
			) ?? ""
			
			// Only treat as having codemap entries if they actually have fileAPI available
			let hasCodemapEntries = codeEntries.contains(where: { $0.isCodemap && $0.file.fileAPI != nil })
			let defBlock: String = {
				guard !hasCodemapEntries else { return "" }
				return CodeMapExtractor.buildLocalDefinitionBlockIfNeeded(
					codeMapUsage: effectiveCodeMapUsage,
					selectedFiles: selectedCodeFiles,
					allFileAPIs: allFileAPIs,
					filePathDisplay: filePathDisplay,
					rootFolders: fileManager.visibleRootFolders
				).text
			}()
			
			return [tree, defBlock].filter { !$0.isEmpty }.joined(separator: "\n\n")
		}()
		
		// Compute git diff without mutating state (selected diff files override inclusion)
		let gitDiff: String? = await PromptPackagingService.resolveGitDiff(
			fromDiffEntries: diffEntries
		) {
			let diffBase = gitBaseOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
			let effectiveBase = (diffBase?.isEmpty == false) ? diffBase : nil
			switch activeConfig.gitInclusion {
			case .none:
				return nil
			case .selected:
				if selectionOverride != nil {
					let selectedPaths = selectedFiles.map(\.fullPath)
					return await gitViewModel.getDiffForAbsolutePaths(selectedPaths, vs: effectiveBase, forceRefreshStatus: true)
				}
				return await gitViewModel.getDiffUsing(inclusionMode: .selectedFiles, vs: effectiveBase, forceRefreshStatus: true)
			case .complete:
				return await gitViewModel.getDiffUsing(inclusionMode: .all, vs: effectiveBase, forceRefreshStatus: true)
			}
		}
		
		// Meta prompts:
		// - If override supplies stored prompts AND they are NOT used as system, use them.
		// - Otherwise, use global chat meta; when a stored prompt is used as system, exclude it from meta.
		let metaForThisChat: [MetaInstruction] = {
			if let ids = activeConfig.storedPromptIds, !ids.isEmpty, !useStoredAsSystem {
				let selected = storedPrompts.filter { ids.contains($0.id) }
				return selected.map { MetaInstruction(title: $0.title, content: $0.content) }
			}
			if let sys = systemStoredPrompt {
				return metaInstructionsForChat.filter { $0.title != sys.title }
			}
			return metaInstructionsForChat
		}()
		
		let aiMessage = PromptPackagingService.buildAIMessage(
			systemPrompt: systemPrompt,
			metaInstructions: metaForThisChat,
			fileTree: fileTreeString,
			fileContents: fileBlocks,
			gitDiff: gitDiff,
			conversation: conversation, // Pass conversation unchanged (no MCP metadata injection in chat history)
			addWarning: addWarning,
			temperature: temperature,
			promptSectionsOrder: promptSectionsOrder,
			disabledPromptSections: disabledPromptSections,
			duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop
		)
		
		return aiMessage
	}

	@MainActor
	private func explicitSelectedFilePaths(for selectionOverride: StoredSelection? = nil) -> Set<String> {
		if let selectionOverride {
			return fileManager.selectedFilePaths(from: selectionOverride)
		}
		return Set(fileManager.selectedFiles.map(\.standardizedFullPath))
	}

	@MainActor
	private func selectedFilesForPrompt(_ selectionOverride: StoredSelection?) -> [FileViewModel] {
		guard let selectionOverride else {
			return fileManager.selectedFiles
		}
		return resolvedSelectedFiles(from: selectionOverride)
	}

	@MainActor
	private func resolvedSelectedFiles(from selection: StoredSelection) -> [FileViewModel] {
		var seen = Set<String>()
		var files: [FileViewModel] = []
		for rawPath in selection.selectedPaths {
			let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !trimmed.isEmpty else { continue }
			let standardized = (trimmed as NSString).standardizingPath
			guard seen.insert(standardized).inserted else { continue }
			if let vm = fileManager.promptFile(forStandardizedPath: standardized) {
				files.append(vm)
			}
		}
		return files
	}

	func getSystemPrompt() -> String {
		if fileManager.visibleRootFolders.isEmpty {
			return "You are a helpful assistant operating in an app called Repo Prompt designed by the talented programmer Eric Provencher. His twitter handle is (@pvncher). The app works best if the user selects a folder. Chat with the user and answer any questions they may have the best of your knowledge. Always include a chatname in your response that describes the current chat. Put it on it's own line for easy parsing, and format it like so <chatName=\"Unique name describing user request\"/>"
		}

		let lang = SystemPromptService.predominantLanguage(from: fileManager.selectedFiles)

		switch targetFileEditFormat {
		case .none:
			return "You are a helpful assistant operating in an app called Repo Prompt designed by the talented programmer Eric Provencher. His twitter handle is (@pvncher). Chat with the user and answer any questions they may have the best of your knowledge. If you produce a file edit, at the end of your response, you can remind the user that changing the file edit format will be better suited to this task. Always include a chatname in your response that describes the current chat. Put it on it's own line for easy parsing, and format it like so <chatName=\"Unique name describing user request\"/>"
		case .diff:
			return SystemPromptService.codeEditPrompt(format: .diff,
														allowRewrite: allowDiffModelsToRewrite,
														language: lang)
		case .whole:
			return SystemPromptService.codeEditPrompt(format: .whole,
														language: lang)
		}
	}

	func getChatPrompt() -> String {
		if fileManager.visibleRootFolders.isEmpty {
			return """
		Answer clearly and directly. Format every response in markdown.
		
		If a question would benefit from repository context, suggest selecting a folder.
		
		End every response with a descriptive chatname tag:
		
		<chatName=\"Brief description of chat topic\"/>
		"""
		}
		
		return """
	Answer clearly and directly. Format every response in markdown.
	
	Ground repository-specific answers in the provided context.
	
	End every response with a descriptive chatname tag:
	
	<chatName=\"Brief description of chat topic\"/>
	"""
	}

	func getSystemPrompt(for model: AIModel) -> String {
		if fileManager.visibleRootFolders.isEmpty {
			return "You are a helpful assistant operating in an app called Repo Prompt designed by the talented programmer Eric Provencher. His twitter handle is (@pvncher). The app works best if the user selects a folder. Chat with the user and answer any questions they may have the best of your knowledge. Always include a chatname in your response that describes the current chat. Put it on it's own line for easy parsing, and format it like so <chatName=\\\"Unique name describing user request\\\"/>"
		}
		
		let lang = SystemPromptService.predominantLanguage(from: fileManager.selectedFiles)
		let format = targetFileEditFormat(for: model)
		
		switch format {
		case .none:
			return "You are a helpful assistant operating in an app called Repo Prompt designed by the talented programmer Eric Provencher. His twitter handle is (@pvncher). Chat with the user and answer any questions they may have the best of your knowledge. If you produce a file edit, at the end of your response, you can remind the user that changing the file edit format will be better suited to this task. Always include a chatname in your response that describes the current chat. Put it on it's own line for easy parsing, and format it like so <chatName=\\\"Unique name describing user request\\\"/>"
		case .diff:
			return SystemPromptService.codeEditPrompt(format: .diff,
														allowRewrite: allowDiffModelsToRewrite,
														language: lang)
		case .whole:
			return SystemPromptService.codeEditPrompt(format: .whole,
														language: lang)
		}
	}

	
	
	func performMergeAction() {
		generateNewQueryIdentifier(queryType: .diff)
		DispatchQueue.main.async { [weak self] in
			guard let self = self else { return }
			NotificationCenter.default.post(
				name: .switchToAIQueryView,
				object: nil,
				userInfo: ["windowID": self.windowID])
		}
	}
	
	func performChatMergeAction() {
		generateNewQueryIdentifier(queryType: .compose)
		DispatchQueue.main.async { [weak self] in
			guard let self = self else { return }
			NotificationCenter.default.post(
				name: .switchToAIQueryView,
				object: nil,
				userInfo: ["windowID": self.windowID])
		}
	}
	
	// MARK: - Model and Settings Management

	@MainActor
	func refreshAvailableModels() async {
		await apiSettingsViewModel?.loadStoredDataWithCompletion {
			self.doModelUpdate()
		}
	}

	@MainActor
	func doModelUpdate() {
		// Only validate models AFTER they are fully updated and we have received the callback
		self.availableModels = self.apiSettingsViewModel?.availableModels ?? []
		syncModelSelectionFromSettingsManager()
		self.validatePreferredModel()
	}

	/// Checks if a model's provider has an API key configured.
	/// This is more stable than checking array membership, which can fail when enum definitions change.
	@MainActor
	private func isProviderConfigured(for model: AIModel) -> Bool {
		guard let api = apiSettingsViewModel else { return false }

		switch model.providerType {
		case .anthropic:
			return api.isAnthropicKeyValid
		case .openAI:
			return api.isOpenAIKeyValid
		case .gemini:
			return api.isGeminiKeyValid
		case .azure:
			return api.isAzureKeyValid
		case .openRouter:
			return api.isOpenRouterKeyValid
		case .ollama:
			return api.isOllamaURLValid && api.isOllamaModelValid
		case .deepseek:
			return api.isDeepSeekKeyValid
		case .fireworks:
			return api.isFireworksKeyValid
		case .customProvider:
			return api.isCustomProviderValid
		case .grok:
			return api.isGrokKeyValid
		case .groq:
			return api.isGroqKeyValid
		case .zAI:
			return api.isZaiKeyValid
		case .claudeCode:
			if let backendID = ClaudeCodeAIModelCatalog.compatibleBackendID(for: model) {
				return api.compatibleBackendIsActive(backendID)
			}
			return api.isClaudeCodeConnected
		case .codex:
			return api.isCodexConnected
		case .antigravity:
			return api.isAntigravityConnected
		case .openCode:
			return api.isOpenCodeConnected
		case .cursor:
			return api.isCursorConnected
		}
	}

	/// Checks if a stored model rawValue is safe to preserve as a preference.
	/// Runtime CLI availability is intentionally not treated as a persistence invariant because
	/// launch-time provider probes can be transiently cold while the stored preference is valid.
	/// Returns true if:
	/// - The model can be parsed AND its provider has an API key configured, OR
	/// - The model is a CLI-backed preference whose provider may become available later, OR
	/// - The model is a custom model type (always considered available if parseable), OR
	/// - The rawValue is non-empty but can't be parsed (preserve for forward compatibility)
	@MainActor
	private func isModelPreferencePreservable(_ rawValue: String) -> Bool {
		// Empty rawValue is invalid - needs fallback
		guard !rawValue.isEmpty else { return false }

		// Try to parse the rawValue
		if let model = AIModel.fromModelName(rawValue) {
			// Custom models are always valid (user explicitly configured them)
			if model.isCustom { return true }
			switch model.providerType {
			case .claudeCode, .codex, .antigravity, .openCode, .cursor:
				return true
			default:
				// Check if the model's provider has an API key configured
				return isProviderConfigured(for: model)
			}
		}

		// If we can't parse the rawValue, it might be from a newer version or a renamed model.
		// Preserve it rather than resetting - only reset if there are no available models at all.
		// This prevents preferences from being reset when enum definitions change during development.
		return true
	}

	@MainActor
	private func validatePreferredModel() {
		// Validate the persisted compose default using preservability, not transient runtime availability.
		if sessionPreferredModelOverrideRaw == nil && !isModelPreferencePreservable(self.preferredModel) {
			pickDiffCapableFallback()
		}

		// Validate dedicated planning model
		if !isModelPreferencePreservable(self.planningModelName) {
			pickPlanningModelFallback()
		}

		// Verify edit settings models - only fallback if provider is not configured
		verifyEditSettingsAvailability()
	}
	
	@MainActor
	private func pickDiffCapableFallback() {
		// 1) High
		if let model = AIModel.findBestAvailableModel(
			in: availableModels,
			desiredFormat: .diff,
			priorities: AIModel.highDiffPriority
		) {
			setPreferredModelRaw(model.rawValue, markDirty: false, reason: "prompt.validate_preferred_model.fallback.diff.high")
			return
		}
		// 2) Medium
		if let model = AIModel.findBestAvailableModel(
			in: availableModels,
			desiredFormat: .diff,
			priorities: AIModel.mediumDiffPriority
		) {
			setPreferredModelRaw(model.rawValue, markDirty: false, reason: "prompt.validate_preferred_model.fallback.diff.medium")
			return
		}
		// 3) Simple
		if let model = AIModel.findBestAvailableModel(
			in: availableModels,
			desiredFormat: .diff,
			priorities: AIModel.simpleDiffPriority
		) {
			setPreferredModelRaw(model.rawValue, markDirty: false, reason: "prompt.validate_preferred_model.fallback.diff.simple")
			return
		}
		
		// 4) Otherwise fallback to first available or empty
		if !availableModels.isEmpty {
			setPreferredModelRaw(availableModels[0].rawValue, markDirty: false, reason: "prompt.validate_preferred_model.fallback.first_available")
		} else {
			setPreferredModelRaw("", markDirty: false, reason: "prompt.validate_preferred_model.fallback.empty")
		}
	}
	
	@MainActor
	private func pickPlanningModelFallback() {
		// For planning model, we use the same priority as preferred model
		// 1) High diff
		if let model = AIModel.findBestAvailableModel(
			in: availableModels,
			desiredFormat: .diff,
			priorities: AIModel.highDiffPriority
		) {
			setPlanningModelRaw(model.rawValue, markDirty: false, reason: "prompt.validate_planning_model.fallback.diff.high")
			return
		}
		// 2) Medium diff
		if let model = AIModel.findBestAvailableModel(
			in: availableModels,
			desiredFormat: .diff,
			priorities: AIModel.mediumDiffPriority
		) {
			setPlanningModelRaw(model.rawValue, markDirty: false, reason: "prompt.validate_planning_model.fallback.diff.medium")
			return
		}
		// 3) Simple diff
		if let model = AIModel.findBestAvailableModel(
			in: availableModels,
			desiredFormat: .diff,
			priorities: AIModel.simpleDiffPriority
		) {
			setPlanningModelRaw(model.rawValue, markDirty: false, reason: "prompt.validate_planning_model.fallback.diff.simple")
			return
		}
		
		// Fallback to preferred model or first available
		if !preferredModel.isEmpty {
			setPlanningModelRaw(preferredModel, markDirty: false, reason: "prompt.validate_planning_model.fallback.preferred")
		} else if !availableModels.isEmpty {
			setPlanningModelRaw(availableModels[0].rawValue, markDirty: false, reason: "prompt.validate_planning_model.fallback.first_available")
		} else {
			setPlanningModelRaw("", markDirty: false, reason: "prompt.validate_planning_model.fallback.empty")
		}
	}

	@MainActor
	private func verifyEditSettingsAvailability() {
		// Medium/Small => Whole
		if !isSettingAvailable(editSettingsMediumSmall, desiredFormat: .whole, fallbackList: AIModel.mediumWholePriority) {
			editSettingsMediumSmall = fallbackModelRaw(desiredFormat: .whole, priorities: AIModel.mediumWholePriority)
				?? fallbackProEditSettingRaw()
		}
		// Medium/Large => Diff
		if !isSettingAvailable(editSettingsMediumLarge, desiredFormat: .diff, fallbackList: AIModel.mediumDiffPriority) {
			editSettingsMediumLarge = fallbackModelRaw(desiredFormat: .diff, priorities: AIModel.mediumDiffPriority)
				?? fallbackProEditSettingRaw()
		}
		// High/Small => Whole
		if !isSettingAvailable(editSettingsHighSmall, desiredFormat: .whole, fallbackList: AIModel.highWholePriority) {
			editSettingsHighSmall = fallbackModelRaw(desiredFormat: .whole, priorities: AIModel.highWholePriority)
				?? fallbackProEditSettingRaw()
		}
		// High/Large => Diff
		if !isSettingAvailable(editSettingsHighLarge, desiredFormat: .diff, fallbackList: AIModel.highDiffPriority) {
			editSettingsHighLarge = fallbackModelRaw(desiredFormat: .diff, priorities: AIModel.highDiffPriority)
				?? fallbackProEditSettingRaw()
		}
	}
	
	/// Checks if an edit setting model is available.
	/// Uses provider-based validation instead of array membership for stability.
	@MainActor
	private func isSettingAvailable(
		_ rawValue: String,
		desiredFormat: FileEditFormat,
		fallbackList: [AIModel]
	) -> Bool {
		if let model = AIModel.fromModelName(rawValue), !isProEditSafeModel(model) {
			return false
		}
		return isModelCurrentlyUsable(rawValue)
	}
	
	private func fallbackModelRaw(
		desiredFormat: FileEditFormat,
		priorities: [AIModel]
	) -> String? {
		if let found = AIModel.findBestAvailableModel(in: availableProEditModels, desiredFormat: desiredFormat, priorities: priorities) {
			return found.rawValue
		}
		return nil
	}

	private func fallbackProEditSettingRaw() -> String {
		if let preferred = AIModel.fromModelName(preferredModel),
			isProEditSafeModel(preferred),
			isModelCurrentlyUsable(preferredModel) {
			return preferredModel
		}
		if let first = availableProEditModels.first {
			return first.rawValue
		}
		return AIModel.claude4Sonnet.rawValue
	}
	
	func hasValidModelSelected() async -> Bool {
		await refreshAvailableModels()
		guard !preferredModel.isEmpty, !availableModels.isEmpty else { return false }
		return isModelCurrentlyUsable(preferredModel)
	}
	
	/// Checks if a model is available for use.
	/// Uses provider-based validation for stability when model definitions change.
	@MainActor
	private func isModelCurrentlyUsable(_ rawValue: String) -> Bool {
		guard !rawValue.isEmpty else { return false }
		guard let model = AIModel.fromModelName(rawValue) else {
			return !availableModels.isEmpty
		}
		return isModelAvailable(model)
	}

	@MainActor
	func isModelAvailable(_ model: AIModel) -> Bool {
		// Custom models are always considered available if parseable
		if model.isCustom { return true }
		// Check if the model's provider has an API key configured
		// This is more stable than array membership which can fail when enum definitions change
		return isProviderConfigured(for: model)
	}
    
	@MainActor
	func getAppropriateEditSettings(
		fileSize: Int,
		difficulty: EditDifficulty,
		forceDiffOnly: Bool,
		isParallel: Bool = false,
		language: String? = nil
	) -> (AIModel, String) {
		
		// --------- model selection ---------
		let isLargeFile = fileSize > Int(largeFileThreshold)
		
		let modelName: String
		switch difficulty {
		case .simple, .medium:
			modelName = isLargeFile ? editSettingsMediumLarge : editSettingsMediumSmall
		case .high:
			modelName = isLargeFile ? editSettingsHighLarge   : editSettingsHighSmall
		}
		
		let selectedModel = AIModel.fromModelName(modelName)
		let desiredFormat: FileEditFormat = isLargeFile ? .diff : .whole
		let fallbackPriorities: [AIModel] = {
			switch difficulty {
			case .simple, .medium:
				return isLargeFile ? AIModel.mediumDiffPriority : AIModel.mediumWholePriority
			case .high:
				return isLargeFile ? AIModel.highDiffPriority : AIModel.highWholePriority
			}
		}()
		let fallbackRaw = fallbackModelRaw(desiredFormat: desiredFormat, priorities: fallbackPriorities)
		let fallbackModel = fallbackRaw.flatMap(AIModel.fromModelName)
		let model = [selectedModel, fallbackModel, preferredAIModel, .claude4Sonnet]
			.compactMap { $0 }
			.first { isProEditSafeModel($0) && isModelAvailable($0) }
			?? fallbackModel
			?? .claude4Sonnet
		
		// Get language if not provided
		let lang = language ?? SystemPromptService.predominantLanguage(from: fileManager.selectedFiles)
		
		// --------- prompt / diff-vs-rewrite logic ---------
		// 1. Parallel jobs → *always* diff, never rewrite
		if isParallel, model.isModelCapableOfDiff {
			let prompt = SystemPromptService.getFileEditPromptFor(format: .diff, allowRewrite: false, language: lang)
			return (model, prompt)
		}
		
		// 2. If the model CAN produce diffs, decide whether rewrite is permitted
		if model.isModelCapableOfDiff {
			// Rewriting is never allowed on large files
			let allowRewriteForSize = !isLargeFile
			
			// Global flag + forceDiffOnly gate
			let allowRewrite =
			allowRewriteForSize &&
			!forceDiffOnly &&
			allowDiffModelsToRewrite            // global toggle from settings
			
			let prompt = SystemPromptService.getFileEditPromptFor(format: .diff,
																	allowRewrite: allowRewrite,
																	language: lang)
			return (model, prompt)
		}
		
		// 3. Fallback: model incapable of diffs → whole-file prompt
		let prompt = SystemPromptService.getFileEditPromptFor(format: .whole, language: lang)
		return (model, prompt)
	}
	
	@MainActor
	func autoConfigureProEditSettings() {
		// 3) Medium / small
		if let modelMedSmall = AIModel.findBestAvailableModel(
			in: availableProEditModels,
			desiredFormat: .whole,
			priorities: AIModel.mediumWholePriority) {
			editSettingsMediumSmall = modelMedSmall.rawValue
		}

		// 4) Medium / large
		if let modelMedLarge = AIModel.findBestAvailableModel(
			in: availableProEditModels,
			desiredFormat: .diff,
			priorities: AIModel.mediumDiffPriority) {
			editSettingsMediumLarge = modelMedLarge.rawValue
		}

		// 5) High / small
		if let modelHighSmall = AIModel.findBestAvailableModel(
			in: availableProEditModels,
			desiredFormat: .whole,
			priorities: AIModel.highWholePriority) {
			editSettingsHighSmall = modelHighSmall.rawValue
		}

		// 6) High / large
		if let modelHighLarge = AIModel.findBestAvailableModel(
			in: availableProEditModels,
			desiredFormat: .diff,
			priorities: AIModel.highDiffPriority) {
			editSettingsHighLarge = modelHighLarge.rawValue
		}
	}

	// MARK: - Agent Provider Migration

	/// Migrates to agent mode when validated agent providers are available.
	/// This only runs once globally using a single migration flag.
	/// Designed to be scalable: add new agent providers to the mapping and they'll auto-migrate.
	@MainActor
	func migrateToAgentModeIfNeeded() {
		// Check if already migrated - only migrate once ever
		guard !settingsManager.proEditAgentModeMigrated() else { return }

		// Skip if already using agent mode
		guard !proEditAgentMode else { return }

		// Define mapping of agent providers that can be auto-enabled
		// Key: UserDefaults connection key, Value: (agentKind, preferredModel)
		let agentProviders: [(connectionKey: String, agentKind: DiscoverAgentKind, preferredModel: AgentModel)] = [
			("ClaudeCodeConnected", .claudeCode, .claudeSonnet)
			// Add future agent providers here, e.g.:
			// ("CursorConnected", .cursor, .defaultModel)
		]

		// Check each provider - use the first connected one
		for provider in agentProviders {
			let isConnected = UserDefaults.standard.bool(forKey: provider.connectionKey)

			// If connected, enable agent mode with this provider
			if isConnected {
				proEditAgentMode = true
				proEditAgentKind = provider.agentKind
				proEditAgentModel = provider.preferredModel

				// Mark as migrated (globally - won't run again for other agents)
				settingsManager.setProEditAgentModeMigrated(true, commit: true)

				print("✓ Auto-enabled agent mode with \(provider.agentKind.commandName) (\(provider.preferredModel.displayName))")
				break
			}
		}
	}
	
	// MARK: - Code Map Methods
	
	private var hasEffectiveCodeMapAccess: Bool {
		!codeMapsGloballyDisabled
	}

	private func shouldEnableCodeScanning() -> Bool {
		hasEffectiveCodeMapAccess && (codeMapUsage != .none || codeMapUsageForChat != .none)
	}

	@MainActor
	private func refreshCodeScanEnabledForEffectiveState() async {
		await fileManager.setCodeScanEnabled(shouldEnableCodeScanning())
	}

	@MainActor
	func cancelCodeMapScans() async {
		await fileManager.cancelCodeMapScans()
	}

	private func handleCodeMapsGloballyDisabledChanged(_ disabled: Bool) {
		guard codeMapsGloballyDisabled != disabled else { return }
		codeMapsGloballyDisabled = disabled
		tokenCountingViewModel.markDirty(.codeMap.union(.fileTree))
		isDirty = true
		Task {
			await refreshCodeScanEnabledForEffectiveState()
		}
	}

	func refreshCodeMapScanningState() {
		Task {
			await refreshCodeScanEnabledForEffectiveState()
		}
	}
	
	/// Resets the code map cache and triggers a rescan of all files
	@MainActor
	func resetCodeMapCache() async {
		// Clear all code map caches and trigger rescan
		await fileManager.clearCodeMapCaches()
	}
	
	func resetPlanningPromptToDefault() {
		customPlanningPrompt = architectPrompt.content
	}
	
	// MARK: - Utility
	
	@MainActor
	func getSelectedPromptIDsSnapshot() -> [UUID] {
		// Keep snapshot in sync even if didSet didn't run during init-time
		if selectedPromptIDsArraySnapshot.count != selectedPromptIDs.count {
			selectedPromptIDsArraySnapshot = selectedPromptIDs.sorted { $0.uuidString < $1.uuidString }
		}
		return selectedPromptIDsArraySnapshot
	}
	
	deinit {
		activeTabApplyTask?.cancel()
		cancellables.removeAll()
		/*
		// Stop any background timer/work owned by the token counter.
		let counter = tokenCountingViewModel
		Task { await counter.stopTokenCountUpdateTimer() }
		*/
	}
	
	private func canonicalTabIndex(from name: String) -> Int? {
		name.stripLeadingTNumber()
	}
	

}

private extension String {
	func stripLeadingTNumber() -> Int? {
		let trimmed = trimmingCharacters(in: .whitespaces)
		guard trimmed.count >= 2 else { return nil }
		let prefix = trimmed.prefix(1)
		guard prefix == "T" || prefix == "t" else { return nil }
		let numberPart = trimmed.dropFirst()
		return Int(numberPart)
	}
}

extension Notification.Name {
	static let activeComposeTabChanged = Notification.Name("activeComposeTabChanged")
}

extension PromptViewModel {
	nonisolated static func resolveCopyCodeMapUsage(
		isManualPreset: Bool,
		customCodeMapUsage: CodeMapUsage?,
		presetCodeMapUsage: CodeMapUsage?,
		uiCodeMapUsage: CodeMapUsage,
		globallyDisabled: Bool = false
	) -> CodeMapUsage {
		guard !globallyDisabled else { return .none }
		if isManualPreset {
			return uiCodeMapUsage
		}
		return presetCodeMapUsage ?? uiCodeMapUsage
	}

	func resolvePromptContext() -> PromptContextResolved {
		let preset = currentCopyPreset()
		return resolvePromptContext(preset, custom: workingCopyCustomizations)
	}

	/// Returns the effective codeMapUsage after resolving presets, customizations, and global code-map state.
	/// Use this instead of reading `codeMapUsage` directly to ensure UI and token pipeline stay in sync.
	func effectiveCopyCodeMapUsage() -> CodeMapUsage {
		resolvePromptContext().codeMapUsage
	}

	/// Returns the effective codeMapUsage for chat context.
	func effectiveChatCodeMapUsage() -> CodeMapUsage {
		codeMapsGloballyDisabled ? .none : codeMapUsageForChat
	}

	/// Internal resolver that merges a preset with working customizations and current UI defaults.
	func resolvePromptContext(_ preset: CopyPreset, custom: CopyCustomizations?) -> PromptContextResolved {
		// Manual preset is the only place where per-workspace overrides apply
		let isManualPreset = (preset.builtInKind == .manual) || (preset.id == BuiltInCopyPresets.manual.id)
		let effectiveCustom = isManualPreset ? custom : nil

		var xmlFormat = effectiveCustom?.xmlFormat ?? preset.xmlFormat
		let desiredSystemPromptFlavor = effectiveCustom?.systemPromptFlavor ?? preset.systemPromptFlavor

		// If a preset carries a code-edit system flavor but no explicit XML
		// format (e.g., "Manual (XML)"), adopt the user's current XML
		// clipboard preference so we produce the XML-structured clipboard and
		// keep edit prompts out of meta.
		if xmlFormat == nil, let flavor = preset.systemPromptFlavor {
			switch flavor {
			case .codeEditDiff, .codeEditWhole:
				// Honor the Diff view's XML copy setting (Diff/Whole/Architect)
				xmlFormat = self.xmlCopyPromptFormat
			default:
				break
			}
		}

		// Merge include flags (force to true since UI elements were removed)
		let includeFiles       = (effectiveCustom?.includeFiles       ?? preset.includeFiles)       ?? true
		let includeUserPrompt  = (effectiveCustom?.includeUserPrompt  ?? preset.includeUserPrompt)  ?? true
		let includeMetaPrompts = (effectiveCustom?.includeMetaPrompts ?? preset.includeMetaPrompts) ?? true
		let includeFileTree    = (effectiveCustom?.includeFileTree    ?? preset.includeFileTree)    ?? true

		// File-tree and code-map behaviour (fallback to current UI)
		let desiredFileTreeMode = effectiveCustom?.fileTreeMode ?? preset.fileTreeMode ?? fileTreeOption

		let desiredCodeMapUsage = Self.resolveCopyCodeMapUsage(
			isManualPreset: isManualPreset,
			customCodeMapUsage: effectiveCustom?.codeMapUsage,
			presetCodeMapUsage: preset.codeMapUsage,
			uiCodeMapUsage: codeMapUsage,
			globallyDisabled: codeMapsGloballyDisabled
		)

		let desiredGitInclusion = Self.mapGitInclusion(
			custom: effectiveCustom?.gitInclusion,
			preset: preset.gitInclusion,
			uiMode: gitViewModel.gitDiffInclusionMode,
			isManualPreset: isManualPreset
		)
		
		// MCP metadata: explicit override > preset setting > infer from MCP system prompt flavors
		let desiredIncludeMCPMetadata: Bool = {
			if let explicit = effectiveCustom?.includeMCPMetadata ?? preset.includeMCPMetadata {
				return explicit
			}
			// Default to true for MCP system prompt flavors
			if let flavor = desiredSystemPromptFlavor {
				switch flavor {
				case .mcpAgent, .mcpPairProgram, .mcpDiscover:
					return true
				default:
					return false
				}
			}
			return false
		}()

		return PromptContextResolved(
			includeFiles: includeFiles,
			includeUserPrompt: includeUserPrompt,
			includeMetaPrompts: includeMetaPrompts,
			includeFileTree: includeFileTree,
			xmlFormat: xmlFormat,
			fileTreeMode: desiredFileTreeMode,
			codeMapUsage: desiredCodeMapUsage,
			gitInclusion: desiredGitInclusion,
			systemPromptFlavor: desiredSystemPromptFlavor,
			storedPromptIds: preset.storedPromptIds,
			includeMCPMetadata: desiredIncludeMCPMetadata
		)
	}

	private func applyingGlobalCodeMapOverride(_ cfg: PromptContextResolved) -> PromptContextResolved {
		guard codeMapsGloballyDisabled else { return cfg }
		var copy = cfg
		copy.codeMapUsage = .none
		return copy
	}

	/// Returns a copy of `cfg` with `codeMapUsage` overridden when provided.
	/// Does not mutate any @Published/AppStorage state.
	/// Used by context builder to normalize selection to `.auto` mode without affecting user's preset.
	func contextWithCodeMapUsageOverride(
		_ cfg: PromptContextResolved,
		override: CodeMapUsage?
	) -> PromptContextResolved {
		var copy = cfg
		if codeMapsGloballyDisabled {
			copy.codeMapUsage = .none
			return copy
		}
		guard let override else { return copy }
		copy.codeMapUsage = override
		return copy
	}

	private func shouldIncludeMCPMetadata(for config: PromptContextResolved) -> Bool {
		return config.includeMCPMetadata
	}
	
	func mcpMetadataBlockIfNeeded(
		for config: PromptContextResolved,
		tabOverride: (id: UUID, name: String)? = nil
	) -> String? {
		guard shouldIncludeMCPMetadata(for: config) else { return nil }
		return generateMCPMetadataBlock(tabOverride: tabOverride)
	}
	
	/// Generate MCP metadata block with window and tab binding information.
	/// Tab info is always included. Under the shell the block names the shell window and this runtime's
	/// workspace so an agent knows which workspace it serves; on the legacy path window info appears only
	/// when multiple windows are open.
	func generateMCPMetadataBlock(
		tabOverride: (id: UUID, name: String)? = nil,
		includeWindowRouting: Bool = true
	) -> String? {
		let manager = WindowStatesManager.shared
		let windows = manager.allWindows
		let hasMultipleWindows = manager.shell == nil && windows.count > 1

		var lines: [String] = []

		if let shellWindowID = manager.shellWindowID {
			lines.append("window_id: \(shellWindowID)")
			if let state = windows.first(where: { $0.windowID == self.windowID }) {
				let displayName = state.workspaceManager.activeWorkspace?.name ?? state.workspaceDisplayName
				lines.append("workspace_name: \(displayName)")
			}
		} else if hasMultipleWindows {
			lines.append("window_id: \(windowID)")
			if let state = windows.first(where: { $0.windowID == self.windowID }) {
				if let instance = state.workspaceInstanceNumber {
					lines.append("workspace_instance: \(instance)")
				}
				let displayName = state.workspaceManager.activeWorkspace?.name ?? state.workspaceDisplayName
				lines.append("workspace_name: \(displayName)")
			}
		}

		// Always include active tab info for easy binding
		let tabInfo: (id: UUID, name: String)? = {
			if let tabOverride {
				return (tabOverride.id, tabOverride.name.isEmpty ? "Tab" : tabOverride.name)
			}
			if let activeTabID = activeComposeTabID,
			let activeTab = currentComposeTabs.first(where: { $0.id == activeTabID }) {
				let name = activeTab.name.isEmpty ? "Tab" : activeTab.name
				return (activeTabID, name)
			}
			return nil
		}()

		if let tabInfo {
			if !lines.isEmpty { lines.append("") }
			lines.append("tab_id: \(tabInfo.id.uuidString)")
			lines.append("tab_name: \(tabInfo.name)")
		}

		// Include routing guide
		if includeWindowRouting {
			lines.append("")
			lines.append("context_binding_guide:")
			lines.append("  Before making tool calls to RepoPrompt, bind to this context:")
			
			var stepNum = 1
			// Only include window selection step if multiple windows
			if hasMultipleWindows {
				lines.append("  \(stepNum). Bind to the correct window:")
				lines.append("     tool: bind_context")
				lines.append("     args: {\"op\": \"bind\", \"window_id\": \(windowID)}")
				stepNum += 1
			}
			
			if let tabInfo {
				lines.append("  \(stepNum). Bind to this tab (recommended for stable context):")
				lines.append("     tool: bind_context")
				lines.append("     args: {\"op\": \"bind\", \"context_id\": \"\(tabInfo.id.uuidString)\"}")
			}
		}

		let body = lines.joined(separator: "\n")
		return "<mcp_metadata>\n\(body)\n</mcp_metadata>"
	}
}

extension PromptViewModel {
	@MainActor
	internal static func fileTreeContentIfNeeded(
		for cfg: PromptContextResolved,
		fileManager: RepoFileManagerViewModel,
		rootFolders: [FolderViewModel],
		selectedFilePaths: Set<String>,
		filePathDisplay: FilePathDisplay,
		onlyIncludeRootsWithSelectedFiles: Bool,
		showCodeMapMarkers: Bool
	) -> String? {
		guard cfg.rendersFileTree else { return nil }
		let tree = CodeMapExtractor.generateFileTree(using: fileManager.fileTreeSnapshot(using: FileTreeSelectionContext(
			rootFolders: rootFolders,
			selectedFilePaths: selectedFilePaths,
			option: cfg.effectiveFileTreeMode,
			filePathDisplay: filePathDisplay,
			onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
			includeLegend: true,
			showCodeMapMarkers: showCodeMapMarkers
		)))
		return tree.isEmpty ? nil : tree
	}
	
	internal static func mapGitInclusion(
		custom: GitInclusion?,
		preset: GitInclusion?,
		uiMode: GitDiffInclusionMode,
		isManualPreset: Bool
	) -> GitInclusion {
		if let c = custom { return c }
		if let p = preset { return p }
		if isManualPreset {
			switch uiMode {
			case .none:
				return .none
			case .selectedFiles:
				return .selected
			case .all:
				return .complete
			}
		}
		return .none
	}
	
	func metaInstructions(
		for cfg: PromptContextResolved,
		language: String,
		selectedPromptIDsOverride: [UUID]? = nil
	) -> [MetaInstruction] {
		// Compose meta prompts: system flavor (if any) + user-selected meta prompts (when requested)
		var combinedMeta: [MetaInstruction] = []
		if let flavor = cfg.systemPromptFlavor {
			// For XML formats, we already include the dedicated
			// <xml_formatting_instructions> section via PromptPackagingService.
			// Do NOT duplicate the system flavor as a meta prompt; it breaks
			// prompt section ordering by lumping edits into meta.
			if cfg.xmlFormat == nil {
				let systemTitle: String
				switch flavor {
				case .architectPlan:   systemTitle = "System: Architect Plan"
				case .codeEditDiff:    systemTitle = "System: Code Edit (Diff)"
				case .codeEditWhole:   systemTitle = "System: Code Edit (Whole)"
				case .review:          systemTitle = "System: Code Review"
				case .mcpAgent:        systemTitle = "System: MCP Agent"
				case .mcpPairProgram:  systemTitle = "System: MCP Pair Program"
				case .mcpPairPlan:     systemTitle = "System: MCP Pair Plan"
				case .mcpDiscover:     systemTitle = "System: MCP Discover"
				case .mcpBuilder:      systemTitle = "System: MCP Builder"
				}
				let systemContent = SystemPromptService.systemPrompt(for: flavor, language: language)
				combinedMeta.append(MetaInstruction(title: systemTitle, content: systemContent))
			}
		}
		// Add stored prompts: preset's specific prompts OR manually selected for Manual mode
		if let promptIds = cfg.storedPromptIds, !promptIds.isEmpty {
			// Preset has specific stored prompts - use those
			let selectedPrompts = storedPrompts.filter { promptIds.contains($0.id) }
			let metaFromIds = selectedPrompts.map { MetaInstruction(title: $0.title, content: $0.content) }
			combinedMeta.append(contentsOf: metaFromIds)
		} else if cfg.includeMetaPrompts {
			if let overrideIds = selectedPromptIDsOverride {
				let selectedPrompts = storedPrompts.filter { overrideIds.contains($0.id) }
				let metaFromIds = selectedPrompts.map { MetaInstruction(title: $0.title, content: $0.content) }
				combinedMeta.append(contentsOf: metaFromIds)
			} else {
				// Manual mode or preset without specific prompts - use manually selected meta instructions
				combinedMeta.append(contentsOf: self.metaInstructions)
			}
		}
		// Discover is now a hardcoded system prompt; no need to append dynamic coverage meta here.
		return combinedMeta
	}

	/// Builds clipboard content using a resolved configuration without mutating any AppStorage/UI state.
	func buildClipboard(for inputConfig: PromptContextResolved, promptTextOverride: String? = nil) async -> String {
		let cfg = applyingGlobalCodeMapOverride(inputConfig)
		let promptText = promptTextOverride ?? self.promptText
		let fileEntries = fileManager.buildPromptEntries(
			codeMapUsage: cfg.codeMapUsage,
			allFileAPIs: tokenCountingViewModel.cachedFileAPIs
		)
		let (diffEntries, codeEntries) = PromptPackagingService.partitionPromptEntriesForGitDiff(fileEntries)
		let selectedCodeFiles = codeEntries.map(\.file)

		// 1) File tree only (no codemap here - packaging will add it)
		let combinedTreeAndMap = Self.fileTreeContentIfNeeded(
			for: cfg,
			fileManager: fileManager,
			rootFolders: fileManager.visibleRootFolders,
			selectedFilePaths: explicitSelectedFilePaths(),
			filePathDisplay: filePathDisplayOption,
			onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
			showCodeMapMarkers: !codeMapsGloballyDisabled
		)
		
		// 2) Git diff (optional)
		let gitDiff: String?
		switch cfg.gitInclusion {
	case .none:
		gitDiff = nil
	case .selected:
		gitDiff = diffEntries.isEmpty
			? await gitViewModel.getDiffUsing(inclusionMode: .selectedFiles, forceRefreshStatus: true)
			: nil
	case .complete:
		gitDiff = diffEntries.isEmpty
			? await gitViewModel.getDiffUsing(inclusionMode: .all, forceRefreshStatus: true)
			: nil
	}
		
		// 2.5) System/meta prompts assembly (include system flavor when appropriate)
		// Determine predominant language for system prompt generation
		let language = SystemPromptService.predominantLanguage(from: selectedCodeFiles)
		let combinedMeta = metaInstructions(for: cfg, language: language)
		let includeMetaBlock = !combinedMeta.isEmpty
		
		// 3) Generate clipboard string via existing packaging service
		let metadataBlock = mcpMetadataBlockIfNeeded(for: cfg)
		if let fmt = cfg.xmlFormat {
			// XML-edit clipboard (diff/whole/architect)
			return await PromptPackagingService.generateDiffClipboardContent(
				instructions: promptText,
				files: fileEntries,
				format: fmt,
				includeFiles: cfg.includeFiles,
				filePathDisplay: filePathDisplayOption,
				allowDiffRewrite: allowDiffModelsToRewrite,
				fileTreeContent: combinedTreeAndMap,
				gitDiff: gitDiff,
				includeDatetimeInUserInstructions: includeDatetimeInUserInstructions,
				mcpMetadata: metadataBlock,
				promptSectionsOrder: promptSectionsOrder,
				disabledPromptSections: disabledPromptSections,
				duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop,
				includeMetaPrompts: includeMetaBlock,
				metaInstructions: combinedMeta
			)
		} else {
			// Regular clipboard (no XML block)
			return await PromptPackagingService.generateClipboardContent(
				metaInstructions: combinedMeta,
				userInstructions: cfg.includeUserPrompt ? promptText : "",
				files: fileEntries,
				fileTreeContent: combinedTreeAndMap,
				gitDiff: gitDiff,
				includeDiffFormatting: false,
				includeSavedPrompts: includeMetaBlock,
				includeFiles: cfg.includeFiles,
				includeUserPrompt: cfg.includeUserPrompt,
				filePathDisplay: filePathDisplayOption,
				selectedXMLFormat: xmlClipboardFormatPreference,
				includeDatetimeInUserInstructions: includeDatetimeInUserInstructions,
				mcpMetadata: metadataBlock,
				promptSectionsOrder: promptSectionsOrder,
				disabledPromptSections: disabledPromptSections,
				duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop
			)
		}
	}
	
	/// Estimates the token count for the current Copy context (what would be copied now)
	/// Uses the resolved copy preset (including manual overrides) and builds the exact clipboard payload.
	func calculateTokensForCopyContext() async -> Int {
		await calculateTokensForCopyContext(using: currentCopyPreset())
	}

	/// Estimates the token count for a specific Copy preset without mutating UI state.
	func calculateTokensForCopyContext(using preset: CopyPreset, promptTextOverride: String? = nil) async -> Int {
		let cfg = resolvePromptContext(preset, custom: workingCopyCustomizations)
		let text = await buildClipboard(for: cfg, promptTextOverride: promptTextOverride)
		return estimateTokens(for: text)
	}

	private func chatPresetTokenBaselineKey(_ preset: ChatPreset) -> ChatPresetTokenBaselineKey {
		ChatPresetTokenBaselineKey(
			id: preset.id,
			mode: preset.mode,
			modelPresetName: preset.modelPresetName,
			fileTreeMode: preset.fileTreeMode,
			codeMapUsage: preset.codeMapUsage,
			gitInclusion: preset.gitInclusion,
			storedPromptIds: preset.storedPromptIds ?? [],
			useStoredPromptsAsSystem: preset.useStoredPromptsAsSystem ?? false
		)
	}

	private func promptContextTokenBaselineKey(_ cfg: PromptContextResolved) -> PromptContextTokenBaselineKey {
		PromptContextTokenBaselineKey(
			includeFiles: cfg.includeFiles,
			includeUserPrompt: cfg.includeUserPrompt,
			includeMetaPrompts: cfg.includeMetaPrompts,
			includeFileTree: cfg.rendersFileTree,
			xmlFormat: cfg.xmlFormat,
			fileTreeMode: cfg.effectiveFileTreeMode,
			codeMapUsage: cfg.codeMapUsage,
			gitInclusion: cfg.gitInclusion,
			systemPromptFlavor: cfg.systemPromptFlavor,
			storedPromptIds: cfg.storedPromptIds ?? [],
			includeMCPMetadata: cfg.includeMCPMetadata
		)
	}

	private func chatContextTokenBaselineCacheKey(
		chatPreset: ChatPreset,
		config cfg: PromptContextResolved
	) -> ChatContextTokenBaselineCacheKey {
		let disabledSections = disabledPromptSections.sorted { $0.rawValue < $1.rawValue }
		let selectedPromptIDs = selectedPromptIDsForChat.sorted { $0.uuidString < $1.uuidString }
		let storedPromptKeys = storedPrompts.map {
			StoredPromptTokenBaselineKey(
				id: $0.id,
				title: $0.title,
				content: $0.content,
				isUserEdited: $0.isUserEdited
			)
		}
		let rootOrder = fileManager.visibleRootFolders.map {
			RootTokenBaselineKey(
				id: $0.id,
				fullPath: $0.fullPath,
				name: $0.name,
				isSystemRoot: $0.isSystemRoot
			)
		}

		return ChatContextTokenBaselineCacheKey(
			workspaceID: currentWorkspaceID,
			selectedChatPresetID: selectedChatPresetID,
			chatPreset: chatPresetTokenBaselineKey(chatPreset),
			resolvedContext: promptContextTokenBaselineKey(cfg),
			fileTreeOptionForChat: fileTreeOptionForChat,
			codeMapUsageForChat: codeMapUsageForChat,
			gitDiffInclusionModeForChat: gitDiffInclusionModeForChat,
			codeMapsGloballyDisabled: codeMapsGloballyDisabled,
			filePathDisplayOption: filePathDisplayOption,
			selectedFilesSortMethod: selectedFilesSortMethod,
			fileTreeSortMethod: fileManager.currentSortMethod,
			onlyIncludeRootsWithSelectedFiles: onlyIncludeRootsWithSelectedFiles,
			xmlClipboardFormatPreference: xmlClipboardFormatPreference,
			allowDiffModelsToRewrite: allowDiffModelsToRewrite,
			includeDatetimeInUserInstructions: includeDatetimeInUserInstructions,
			promptSectionsOrder: promptSectionsOrder,
			disabledPromptSections: disabledSections,
			duplicateUserInstructionsAtTop: duplicateUserInstructionsAtTop,
			selectedPromptIDsForChat: selectedPromptIDs,
			hasManualChatPromptSelection: hasManualChatPromptSelection,
			storedPrompts: storedPromptKeys,
			hierarchyGenerationSignature: fileManager.currentHierarchyGenerationSignature(),
			rootOrder: rootOrder,
			selectionVersion: chatSelectionVersion,
			slicesVersion: chatSlicesVersion,
			autoCodemapVersion: chatAutoCodemapVersion,
			fileAPIsVersion: chatFileAPIsVersion,
			fileAPIsContentVersion: chatFileAPIsContentVersion,
			fileSystemDeltaVersion: chatFileSystemDeltaVersion
		)
	}

	private func promptTextDuplicateFactor(for cfg: PromptContextResolved) -> Int {
		let canIncludePrompt = cfg.xmlFormat != nil || cfg.includeUserPrompt
		guard canIncludePrompt else { return 0 }
		var factor = disabledPromptSections.contains(.userInstructions) ? 0 : 1
		if duplicateUserInstructionsAtTop {
			factor += 1
		}
		return factor
	}

	private func chatContextTokenBaselineMismatchReasons(
		cached: ChatContextTokenBaselineCacheKey,
		current: ChatContextTokenBaselineCacheKey
	) -> [String] {
		var reasons: [String] = []
		func appendIfChanged<T: Equatable>(_ name: String, _ lhs: T, _ rhs: T) {
			if lhs != rhs { reasons.append(name) }
		}

		appendIfChanged("workspaceID", cached.workspaceID, current.workspaceID)
		appendIfChanged("selectedChatPresetID", cached.selectedChatPresetID, current.selectedChatPresetID)
		appendIfChanged("chatPreset", cached.chatPreset, current.chatPreset)
		appendIfChanged("resolvedContext", cached.resolvedContext, current.resolvedContext)
		appendIfChanged("fileTreeOptionForChat", cached.fileTreeOptionForChat, current.fileTreeOptionForChat)
		appendIfChanged("codeMapUsageForChat", cached.codeMapUsageForChat, current.codeMapUsageForChat)
		appendIfChanged("gitDiffInclusionModeForChat", cached.gitDiffInclusionModeForChat, current.gitDiffInclusionModeForChat)
		appendIfChanged("codeMapsGloballyDisabled", cached.codeMapsGloballyDisabled, current.codeMapsGloballyDisabled)
		appendIfChanged("filePathDisplayOption", cached.filePathDisplayOption, current.filePathDisplayOption)
		appendIfChanged("selectedFilesSortMethod", cached.selectedFilesSortMethod, current.selectedFilesSortMethod)
		appendIfChanged("fileTreeSortMethod", cached.fileTreeSortMethod, current.fileTreeSortMethod)
		appendIfChanged("onlyIncludeRootsWithSelectedFiles", cached.onlyIncludeRootsWithSelectedFiles, current.onlyIncludeRootsWithSelectedFiles)
		appendIfChanged("xmlClipboardFormatPreference", cached.xmlClipboardFormatPreference, current.xmlClipboardFormatPreference)
		appendIfChanged("allowDiffModelsToRewrite", cached.allowDiffModelsToRewrite, current.allowDiffModelsToRewrite)
		appendIfChanged("includeDatetimeInUserInstructions", cached.includeDatetimeInUserInstructions, current.includeDatetimeInUserInstructions)
		appendIfChanged("promptSectionsOrder", cached.promptSectionsOrder, current.promptSectionsOrder)
		appendIfChanged("disabledPromptSections", cached.disabledPromptSections, current.disabledPromptSections)
		appendIfChanged("duplicateUserInstructionsAtTop", cached.duplicateUserInstructionsAtTop, current.duplicateUserInstructionsAtTop)
		appendIfChanged("selectedPromptIDsForChat", cached.selectedPromptIDsForChat, current.selectedPromptIDsForChat)
		appendIfChanged("hasManualChatPromptSelection", cached.hasManualChatPromptSelection, current.hasManualChatPromptSelection)
		appendIfChanged("storedPrompts", cached.storedPrompts, current.storedPrompts)
		appendIfChanged("hierarchyGenerationSignature", cached.hierarchyGenerationSignature, current.hierarchyGenerationSignature)
		appendIfChanged("rootOrder", cached.rootOrder, current.rootOrder)
		appendIfChanged("selectionVersion", cached.selectionVersion, current.selectionVersion)
		appendIfChanged("slicesVersion", cached.slicesVersion, current.slicesVersion)
		appendIfChanged("autoCodemapVersion", cached.autoCodemapVersion, current.autoCodemapVersion)
		appendIfChanged("fileAPIsVersion", cached.fileAPIsVersion, current.fileAPIsVersion)
		appendIfChanged("fileAPIsContentVersion", cached.fileAPIsContentVersion, current.fileAPIsContentVersion)
		appendIfChanged("fileSystemDeltaVersion", cached.fileSystemDeltaVersion, current.fileSystemDeltaVersion)
		return reasons
	}

	private func canUseStablePreviewBaseline(mismatchReasons: [String]) -> Bool {
		// TokenCountingViewModel.cachedFileAPIs can republish while preserving the same user-visible
		// chat context shape. Real code-map/FileAPI content changes also bump fileAPIsContentVersion,
		// so they are not eligible for stale preview reuse.
		!mismatchReasons.isEmpty && mismatchReasons.allSatisfy { $0 == "fileAPIsVersion" }
	}

	private func estimatedChatTokenCount(
		from cache: ChatContextTokenBaselineCache,
		promptTextTokens: Int,
		hasPromptText: Bool,
		duplicateFactor: Int,
		allowApproximatePromptTextDelta: Bool
	) -> Int? {
		if duplicateFactor == 0 {
			return cache.baseTokensWithoutPromptText
		}
		if hasPromptText {
			if cache.supportsPromptTextDeltas || allowApproximatePromptTextDelta {
				return cache.baseTokensWithoutPromptText + (promptTextTokens * duplicateFactor)
			}
			return nil
		}
		if let emptyPromptTokenCount = cache.emptyPromptTokenCount {
			return emptyPromptTokenCount
		}
		return allowApproximatePromptTextDelta ? cache.baseTokensWithoutPromptText : nil
	}

	private func recordChatContextTokenBaselineDiagnostic(_ diagnostic: String) {
		lastChatContextTokenBaselineDiagnostic = diagnostic
		#if DEBUG
		if Self.debugLoggingEnabled {
			print("[PromptVM] Chat token baseline \(diagnostic)")
		}
		#endif
	}
	
	/// Estimates the token count for the current Chat context.
	/// If the chat preset references a specific copy preset, that configuration is used; otherwise falls back to current state.
	/// Exact callers keep building current clipboard context on misses. Typing/upcoming-token preview callers can opt into
	/// a stable baseline so high-churn, equivalent FileAPI republishes do not rebuild exact clipboard context on the MainActor.
	func calculateTokensForChatContext(preferStablePreviewBaseline: Bool = false) async -> Int {
		let chatPreset = currentChatPreset()
		// Prefer the chat preset's resolved configuration (includes git/meta/system flavor overrides),
		// falling back to the current copy configuration only if unavailable.
		let cfg: PromptContextResolved = resolvedPromptContext(from: chatPreset) ?? resolvePromptContext()
		let cacheKey = chatContextTokenBaselineCacheKey(chatPreset: chatPreset, config: cfg)
		let promptTextSnapshot = promptText
		let promptTextTokens = estimateTokens(for: promptTextSnapshot)
		let duplicateFactor = promptTextDuplicateFactor(for: cfg)
		let hasPromptText = !promptTextSnapshot.isEmpty
		let purpose = preferStablePreviewBaseline ? "preview" : "exact"
		var missReasonForStore: String?

		if !preferStablePreviewBaseline, cfg.gitInclusion != .none {
			recordChatContextTokenBaselineDiagnostic("bypass purpose=\(purpose) reason=git exactContext=true")
			let text = await buildClipboard(for: cfg)
			return estimateTokens(for: text)
		}

		if let cache = chatContextTokenBaselineCache {
			let mismatchReasons = chatContextTokenBaselineMismatchReasons(cached: cache.key, current: cacheKey)
			if mismatchReasons.isEmpty,
				let tokenCount = estimatedChatTokenCount(
					from: cache,
					promptTextTokens: promptTextTokens,
					hasPromptText: hasPromptText,
					duplicateFactor: duplicateFactor,
					allowApproximatePromptTextDelta: preferStablePreviewBaseline
				) {
				recordChatContextTokenBaselineDiagnostic("hit purpose=\(purpose) reason=exactKey git=\(cfg.gitInclusion.rawValue)")
				return tokenCount
			}

			if preferStablePreviewBaseline,
				canUseStablePreviewBaseline(mismatchReasons: mismatchReasons),
				let tokenCount = estimatedChatTokenCount(
					from: cache,
					promptTextTokens: promptTextTokens,
					hasPromptText: hasPromptText,
					duplicateFactor: duplicateFactor,
					allowApproximatePromptTextDelta: true
				) {
				recordChatContextTokenBaselineDiagnostic("hit purpose=\(purpose) reason=stablePreview mismatches=\(mismatchReasons.joined(separator: ",")) git=\(cfg.gitInclusion.rawValue)")
				return tokenCount
			}

			let reason = mismatchReasons.isEmpty ? "promptShape" : mismatchReasons.joined(separator: ",")
			missReasonForStore = reason
			recordChatContextTokenBaselineDiagnostic("miss purpose=\(purpose) reason=\(reason) git=\(cfg.gitInclusion.rawValue)")
		} else {
			missReasonForStore = "cold"
			recordChatContextTokenBaselineDiagnostic("miss purpose=\(purpose) reason=cold git=\(cfg.gitInclusion.rawValue)")
		}

		let text = await buildClipboard(for: cfg, promptTextOverride: promptTextSnapshot)
		let tokenCount = estimateTokens(for: text)

		let currentChatPreset = currentChatPreset()
		let currentCfg: PromptContextResolved = resolvedPromptContext(from: currentChatPreset) ?? resolvePromptContext()
		let currentCacheKey = chatContextTokenBaselineCacheKey(chatPreset: currentChatPreset, config: currentCfg)
		if currentCacheKey == cacheKey {
			chatContextTokenBaselineCache = ChatContextTokenBaselineCache(
				key: cacheKey,
				baseTokensWithoutPromptText: max(0, tokenCount - (promptTextTokens * duplicateFactor)),
				supportsPromptTextDeltas: hasPromptText && duplicateFactor > 0,
				emptyPromptTokenCount: hasPromptText ? nil : tokenCount
			)
			let afterMiss = missReasonForStore.map { " afterMiss=\($0)" } ?? ""
			recordChatContextTokenBaselineDiagnostic("store purpose=\(purpose) reason=exactBuild\(afterMiss) git=\(cfg.gitInclusion.rawValue)")
		} else {
			recordChatContextTokenBaselineDiagnostic("bypass purpose=\(purpose) reason=changedDuringBuild exactContext=true git=\(cfg.gitInclusion.rawValue)")
		}

		return tokenCount
	}
	
	/// Resolve, build and place the clipboard content for a specific copy preset without mutating UI state.
	/// By default this opens the Apply XML tab when an XML format is active.
	func performCopy(using preset: CopyPreset, promptTextOverride: String? = nil, openApplyXMLTab: Bool = true) {
		let cfg = resolvePromptContext(preset, custom: workingCopyCustomizations)
		let promptText = promptTextOverride ?? instructionsWithPlan()
		Task {
			let clipboard = await buildClipboard(for: cfg, promptTextOverride: promptText)
			NSPasteboard.general.clearContents()
			NSPasteboard.general.setString(clipboard, forType: .string)
			// Open Apply XML tab when copying XML-formatted content
			if openApplyXMLTab && cfg.xmlFormat != nil {
				NotificationCenter.default.post(
					name: .switchToApplyXMLTab,
					object: nil,
					userInfo: ["windowID": self.windowID]
				)
			}
		}
	}

	/// Resolve, build and place the clipboard content.
	/// By default this opens the Apply XML tab when an XML format is active.
	func performCopyUsingCurrentPreset(openApplyXMLTab: Bool = true) {
		performCopy(using: currentCopyPreset(), openApplyXMLTab: openApplyXMLTab)
	}
	
	/// Applies the selected chat preset's mode to the current plan/chat/edit state.
	func applyChatPresetMode(using presetOverride: ChatPreset? = nil) {
		let chatPreset = presetOverride ?? currentChatPreset()
		let desiredMode: PlanActMode
		switch chatPreset.mode {
		case .chat:
			desiredMode = .chat
		case .plan:
			desiredMode = .plan
		case .edit, .proEdit:
			desiredMode = .edit
		case .review:
			desiredMode = .review
		}
		if planActMode != desiredMode {
			planActMode = desiredMode
		}
	}
	
	@MainActor
	func applyChatPreset(_ preset: ChatPreset, using identifier: UUID? = nil) {
		guard !isApplyingChatPreset else { return }
		isApplyingChatPreset = true
		defer { isApplyingChatPreset = false }

		let previousPreset = currentChatPreset() // capture BEFORE mutation
		let wasManual = (selectedChatPresetID == ChatPreset.BuiltIn.manual.id)
		let willBeManual = (preset.id == ChatPreset.BuiltIn.manual.id)
		if wasManual && !willBeManual {
			// Leaving Manual → persist snapshot of manual chat state
			snapshotManualChatSettings(commit: true)
		}

		let targetID = identifier ?? preset.id
		let didChangePreset = selectedChatPresetID != targetID
		selectedChatPresetID = targetID

		applyChatPresetMode(using: preset)

		// If we are entering Manual, restore the saved manual snapshot AFTER mode update
		if !wasManual && willBeManual {
			restoreManualChatSettingsIfAvailable()
			// Persist the previous (non-manual) preset *before* we lose it
			persistLastNonManualChatPreset(current: previousPreset)
			if didChangePreset {
				markSettingsDirty()
			}
			return
		}

		let cfg: PromptContextResolved = resolvedPromptContext(from: preset) ?? resolvePromptContext()
		if cfg.codeMapUsage != .none {
			Task { await fileManager.setCodeScanEnabled(true) }
		}
		// Preset-specific configs are resolved on demand; avoid mutating manual defaults.
		if willBeManual {
			if didChangePreset {
				markSettingsDirty()
			}
			return
        }
		
		var appliedExplicitSettings = false
		
		if let fileTree = preset.fileTreeMode {
			if fileTreeOptionForChat != fileTree {
				fileTreeOptionForChat = fileTree
				appliedExplicitSettings = true
			}
		}
		
		if let codeMap = preset.codeMapUsage {
			if codeMapUsageForChat != codeMap {
				codeMapUsageForChat = codeMap
				appliedExplicitSettings = true
			}
		}
		
		if let gitSetting = preset.gitInclusion {
			let newMode: GitDiffInclusionMode
			switch gitSetting {
			case .none:
				newMode = .none
			case .selected:
				newMode = .selectedFiles
			case .complete:
				newMode = .all
			}
			if gitDiffInclusionModeForChat != newMode {
				gitDiffInclusionModeForChat = newMode
			}
			gitViewModel.gitDiffInclusionMode = newMode
			appliedExplicitSettings = true
		} else if gitDiffInclusionModeForChat != .none {
			gitDiffInclusionModeForChat = .none
			gitViewModel.gitDiffInclusionMode = .none
			appliedExplicitSettings = true
		}
		
		if didChangePreset {
			markSettingsDirty()
		} else if appliedExplicitSettings {
			// Ensure dependent systems refresh even if preset ID was unchanged
			markSettingsDirty()
		}

		// Only force-sync when switching to a non-manual preset
		if !willBeManual {
			syncPromptSelectionToPreset(for: .chat, force: true)
		}

	// Do not toggle global Pro Edit state here; ChatViewModel decides per-send overrides.
	}
	
	/// Build a resolved config from a ChatPreset when it does not reference a CopyPreset.
	func resolvedPromptContext(from chatPreset: ChatPreset) -> PromptContextResolved? {
		// Synthesize from ChatPreset fields, using current UI defaults as fallback
		let isManualChatPreset = (chatPreset.id == ChatPreset.BuiltIn.manual.id)
		let resolvedGit: GitInclusion
		if let gi = chatPreset.gitInclusion {
			resolvedGit = gi
		} else if isManualChatPreset {
			switch gitDiffInclusionModeForChat {
			case .none:
				resolvedGit = .none
			case .selectedFiles:
				resolvedGit = .selected
			case .all:
				resolvedGit = .complete
			}
		} else {
			switch gitDiffInclusionModeForChat {
			case .none:
				resolvedGit = .none
			case .selectedFiles:
				resolvedGit = .selected
			case .all:
				resolvedGit = .complete
			}
		}
		
		return PromptContextResolved(
			includeFiles: true,
			includeUserPrompt: true,
			includeMetaPrompts: true,
			includeFileTree: true,
			xmlFormat: nil,
			fileTreeMode: chatPreset.fileTreeMode ?? self.fileTreeOptionForChat,
			codeMapUsage: codeMapsGloballyDisabled ? .none : (chatPreset.codeMapUsage ?? self.codeMapUsageForChat),
			gitInclusion: resolvedGit,
			systemPromptFlavor: nil,
			storedPromptIds: chatPreset.storedPromptIds,
			includeMCPMetadata: false
		)
	}
	
	func modelFromChatPreset(_ preset: ChatPreset) -> AIModel? {
		guard let raw = preset.modelPresetName, !raw.isEmpty else { return nil }

		// First try direct AIModel rawValue lookup
		if let model = AIModel.fromModelName(raw) {
			return model
		}

		// If that fails, try looking up by ModelPreset name
		// (modelPresetName can be either a raw model string OR a ModelPreset name)
		if let modelPreset = ModelPresetsManager.shared.preset(named: raw) {
			return modelPreset.optionalModel
		}

		return nil
	}
	
	func modelFromCurrentChatPreset() -> AIModel? {
		let preset = currentChatPreset()
		return modelFromChatPreset(preset)
	}
}

extension Array {
	func asyncCompactMap<T>(_ transform: (Element) async -> T?) async -> [T] {
		var values = [T]()
		for element in self {
			if let transformed = await transform(element) {
				values.append(transformed)
			}
		}
		return values
	}
}

enum PromptError: Error {
	case aiServiceNotAvailable
	case aiResponseViewModelNotAvailable
}

enum AIResponseError: Error {
	case invalidData
}

extension Notification.Name {
	static let switchToAIQueryView = Notification.Name("switchToAIQueryView")
	static let switchToChatView = Notification.Name("switchToChatView")
}

enum FilePathDisplay: String, CaseIterable {
	case full = "Full"
	case relative = "Relative"
}
