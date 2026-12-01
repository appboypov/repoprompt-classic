import XCTest
@_spi(TestSupport) @testable import RepoPrompt

final class AIModelSortingTests: XCTestCase {
	func testDiffFallbackPrioritiesPreferCodexGPT55BeforeOlderCandidates() {
		let available: [AIModel] = [
			.gpt54High,
			.codexCliGpt5High,
			.codexCliGpt55CodexHigh,
			.codexCliGpt55CodexMedium,
			.codexCliGpt55CodexLow
		]

		XCTAssertEqual(
			AIModel.findBestAvailableModel(in: available, desiredFormat: .diff, priorities: AIModel.highDiffPriority),
			.codexCliGpt55CodexHigh
		)
		XCTAssertEqual(
			AIModel.findBestAvailableModel(in: available, desiredFormat: .diff, priorities: AIModel.mediumDiffPriority),
			.codexCliGpt55CodexHigh
		)
		XCTAssertEqual(
			AIModel.findBestAvailableModel(in: available, desiredFormat: .diff, priorities: AIModel.simpleDiffPriority),
			.codexCliGpt55CodexMedium
		)
	}

	func testSortedForPickerUsesDynamicOpenCodeRawIDsInsteadOfACPDisplayNames() {
		AgentACPModelRegistry.shared.test_reset(providerID: .openCode)
		defer { AgentACPModelRegistry.shared.test_reset(providerID: .openCode) }

		let zeta = AIModel.openCodeCustom(name: "zeta-model")
		let alpha = AIModel.openCodeCustom(name: "alpha-model")
		XCTAssertTrue(AgentACPModelRegistry.shared.updateDiscoveredModels(
			ACPDiscoveredSessionModels(
				options: [
					AgentModelOption(rawValue: zeta.modelName, displayName: "AAA should not sort first", description: nil, isDefault: false),
					AgentModelOption(rawValue: alpha.modelName, displayName: "ZZZ should not sort last", description: nil, isDefault: false)
				],
				currentModelRaw: nil
			),
			for: .openCode
		))

		XCTAssertEqual(zeta.displayName, "AAA should not sort first")
		XCTAssertEqual(alpha.displayName, "ZZZ should not sort last")
		XCTAssertEqual(
			AIModel.sortedForPicker([zeta, alpha]).map(\.modelName),
			["alpha-model", "zeta-model"]
		)
	}

	func testSortedForPickerUsesDynamicCursorRawIDsInsteadOfACPDisplayNames() {
		AgentACPModelRegistry.shared.test_reset(providerID: .cursor)
		defer { AgentACPModelRegistry.shared.test_reset(providerID: .cursor) }

		let zeta = AIModel.cursorCustom(name: "zeta-model")
		let alpha = AIModel.cursorCustom(name: "alpha-model")
		XCTAssertTrue(AgentACPModelRegistry.shared.updateDiscoveredModels(
			ACPDiscoveredSessionModels(
				options: [
					AgentModelOption(rawValue: zeta.modelName, displayName: "AAA should not sort first", description: nil, isDefault: false),
					AgentModelOption(rawValue: alpha.modelName, displayName: "ZZZ should not sort last", description: nil, isDefault: false)
				],
				currentModelRaw: nil
			),
			for: .cursor
		))

		XCTAssertEqual(zeta.displayName, "AAA should not sort first")
		XCTAssertEqual(alpha.displayName, "ZZZ should not sort last")
		XCTAssertEqual(
			AIModel.sortedForPicker([zeta, alpha]).map(\.modelName),
			["alpha-model", "zeta-model"]
		)
	}

	func testSortedForPickerUsesDynamicOpenCodeRawLabelsWhenSemanticMetadataTies() {
		AgentACPModelRegistry.shared.test_reset(providerID: .openCode)
		defer { AgentACPModelRegistry.shared.test_reset(providerID: .openCode) }

		let space = AIModel.openCodeCustom(name: "model 1")
		let underscore = AIModel.openCodeCustom(name: "model_1")
		XCTAssertTrue(AgentACPModelRegistry.shared.updateDiscoveredModels(
			ACPDiscoveredSessionModels(
				options: [
					AgentModelOption(rawValue: space.modelName, displayName: "ZZZ High should not sort last", description: nil, isDefault: false),
					AgentModelOption(rawValue: underscore.modelName, displayName: "AAA Low should not sort first", description: nil, isDefault: false)
				],
				currentModelRaw: nil
			),
			for: .openCode
		))

		XCTAssertEqual(space.displayName, "ZZZ High should not sort last")
		XCTAssertEqual(underscore.displayName, "AAA Low should not sort first")
		XCTAssertEqual(
			AIModel.sortedForPicker([underscore, space]).map(\.modelName),
			["model 1", "model_1"]
		)
	}

	func testSortedForPickerUsesDynamicCursorRawLabelsWhenSemanticMetadataTies() {
		AgentACPModelRegistry.shared.test_reset(providerID: .cursor)
		defer { AgentACPModelRegistry.shared.test_reset(providerID: .cursor) }

		let space = AIModel.cursorCustom(name: "model 1")
		let underscore = AIModel.cursorCustom(name: "model_1")
		XCTAssertTrue(AgentACPModelRegistry.shared.updateDiscoveredModels(
			ACPDiscoveredSessionModels(
				options: [
					AgentModelOption(rawValue: space.modelName, displayName: "ZZZ High should not sort last", description: nil, isDefault: false),
					AgentModelOption(rawValue: underscore.modelName, displayName: "AAA Low should not sort first", description: nil, isDefault: false)
				],
				currentModelRaw: nil
			),
			for: .cursor
		))

		XCTAssertEqual(space.displayName, "ZZZ High should not sort last")
		XCTAssertEqual(underscore.displayName, "AAA Low should not sort first")
		XCTAssertEqual(
			AIModel.sortedForPicker([underscore, space]).map(\.modelName),
			["model 1", "model_1"]
		)
	}

	func testPickerSortComparatorUsesTransitiveSemanticOrdering() {
		let newerFoo = AIModel.customProvider(name: "z", provider: "p", model: "foo-2")
		let olderFoo = AIModel.customProvider(name: "a", provider: "p", model: "foo-1")
		let bar = AIModel.customProvider(name: "m", provider: "p", model: "bar")

		let sorted = AIModel.sortedForPicker([newerFoo, olderFoo, bar])

		XCTAssertEqual(sorted.map(\.modelName), ["bar", "foo-2", "foo-1"])
		XCTAssertTrue(AIModel.pickerSortComparator(newerFoo, olderFoo))
		XCTAssertFalse(AIModel.pickerSortComparator(olderFoo, bar))
		XCTAssertFalse(AIModel.pickerSortComparator(bar, bar))
	}

	func testSortedForPickerOrdersNewerCodexBaseVersionsFirst() {
		let models: [AIModel] = [
			.codexCustom(name: "gpt-5.3-codex-high"),
			.codexCustom(name: "gpt-5.5-high"),
			.codexCustom(name: "gpt-5.4-high"),
			.codexCustom(name: "gpt-5.2-medium")
		]

		let sorted = AIModel.sortedForPicker(models)

		XCTAssertEqual(
			sorted.map(\.modelName),
			["gpt-5.5-high", "gpt-5.4-high", "gpt-5.3-codex-high", "gpt-5.2-medium"]
		)
	}

	func testSortedForPickerPreservesCodexReasoningAndTierOrder() {
		let models: [AIModel] = [
			.codexCustom(name: "gpt-5.3-xhigh"),
			.codexCustom(name: "gpt-5.4-high"),
			.codexCustom(name: "gpt-5.4-fast-low"),
			.codexCustom(name: "gpt-5.4-low"),
			.codexCustom(name: "gpt-5.4")
		]

		let sorted = AIModel.sortedForPicker(models)

		XCTAssertEqual(
			sorted.map(\.modelName),
			["gpt-5.4", "gpt-5.4-low", "gpt-5.4-fast-low", "gpt-5.4-high", "gpt-5.3-xhigh"]
		)
	}

	func testCodexMenuGroupsNestReasoningLevelsUnderNewestBaseModelFirst() {
		let models: [AIModel] = [
			.codexCustom(name: "gpt-5.3-medium"),
			.codexCustom(name: "gpt-5.5-medium"),
			.codexCustom(name: "gpt-5.4-high"),
			.codexCustom(name: "gpt-5.4-low"),
			.codexCustom(name: "gpt-5.2-medium")
		]

		let groups = AIModel.codexMenuGroups(for: models)

		XCTAssertEqual(groups.map(\.displayName), ["GPT-5.5", "GPT-5.4", "GPT-5.3", "GPT-5.2"])
		XCTAssertEqual(groups.first?.models.map(\.modelName), ["gpt-5.5-medium"])
	}

	func testCodexMenuGroupsPlaceBaseModelAheadOfReasoningVariants() {
		let models: [AIModel] = [
			.codexCustom(name: "gpt-5.4-codex-high"),
			.codexCustom(name: "gpt-5.4-codex"),
			.codexCustom(name: "gpt-5.4-codex-low")
		]

		let groups = AIModel.codexMenuGroups(for: models)

		XCTAssertEqual(groups.first?.displayName, "GPT-5.4 Codex")
		XCTAssertEqual(
			groups.first?.models.map(\.modelName),
			["gpt-5.4-codex", "gpt-5.4-codex-low", "gpt-5.4-codex-high"]
		)
	}

	func testAgentModelCatalogCodexMenuOrdersBaseModelsSemantically() {
		let options = [
			AgentModelOption(rawValue: "gpt-5.3-codex-high", displayName: "GPT-5.3 Codex High", description: nil, isDefault: false),
			AgentModelOption(rawValue: "gpt-5.5-high", displayName: "GPT-5.5 High", description: nil, isDefault: false),
			AgentModelOption(rawValue: "gpt-5.4-high", displayName: "GPT-5.4 High", description: nil, isDefault: false),
			AgentModelOption(rawValue: "gpt-5.2-medium", displayName: "GPT-5.2 Medium", description: nil, isDefault: false)
		]

		let menu = AgentModelCatalog.codexMenu(for: options)

		XCTAssertEqual(menu.groups.map(\.displayName), ["GPT-5.5", "GPT-5.4", "GPT-5.3 Codex", "GPT-5.2"])
	}
}
