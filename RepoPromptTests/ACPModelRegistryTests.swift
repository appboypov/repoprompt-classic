import XCTest
@testable import RepoPrompt

final class ACPModelRegistryTests: XCTestCase {
	func testStoreRoundTripsPerProviderSnapshot() {
		let suiteName = "ACPModelRegistryTests-\(UUID().uuidString)"
		guard let defaults = UserDefaults(suiteName: suiteName) else {
			return XCTFail("Failed to create isolated UserDefaults suite")
		}
		defer {
			defaults.removePersistentDomain(forName: suiteName)
		}

		let snapshot = ACPDiscoveredSessionModels(
			options: [
				AgentModelOption(
					rawValue: "gemini-2.5-pro",
					displayName: "Gemini 2.5 Pro",
					description: "Primary",
					isPlaceholderDefault: false,
					isProviderDefault: true,
					supportedReasoningEfforts: [.low, .high],
					defaultReasoningEffort: .high
				),
				AgentModelOption(
					rawValue: "gemini-2.5-flash",
					displayName: "Gemini 2.5 Flash",
					description: "Fast",
					isPlaceholderDefault: false,
					isProviderDefault: false
				)
			],
			currentModelRaw: "gemini-2.5-pro"
		)

		ACPDynamicModelStore.save(snapshot, for: .antigravity, defaults: defaults)
		let loaded = ACPDynamicModelStore.load(providerID: .antigravity, defaults: defaults)
		XCTAssertEqual(loaded?.currentModelRaw, "gemini-2.5-pro")
		XCTAssertEqual(loaded?.options.map(\.rawValue), ["gemini-2.5-flash", "gemini-2.5-pro"])
		XCTAssertEqual(loaded?.options.last?.defaultReasoningEffort, .high)
	}

	func testStoreBatchLoadsGeminiAndOpenCodeSnapshots() {
		let suiteName = "ACPModelRegistryTests-\(UUID().uuidString)"
		guard let defaults = UserDefaults(suiteName: suiteName) else {
			return XCTFail("Failed to create isolated UserDefaults suite")
		}
		defer {
			defaults.removePersistentDomain(forName: suiteName)
		}

		let geminiSnapshot = ACPDiscoveredSessionModels(
			options: [
				AgentModelOption(
					rawValue: "gemini-2.5-pro",
					displayName: "Gemini 2.5 Pro",
					description: nil,
					isPlaceholderDefault: false,
					isProviderDefault: true
				)
			],
			currentModelRaw: "gemini-2.5-pro"
		)
		let openCodeSnapshot = ACPDiscoveredSessionModels(
			options: [
				AgentModelOption(
					rawValue: "openai/gpt-5",
					displayName: "GPT-5 via OpenCode",
					description: nil,
					isPlaceholderDefault: false,
					isProviderDefault: true
				)
			],
			currentModelRaw: "openai/gpt-5"
		)

		ACPDynamicModelStore.save(geminiSnapshot, for: .antigravity, defaults: defaults)
		ACPDynamicModelStore.save(openCodeSnapshot, for: .openCode, defaults: defaults)

		let snapshots = ACPDynamicModelStore.loadAll(defaults: defaults)
		XCTAssertEqual(snapshots[.antigravity]?.preferredModelRaw, "gemini-2.5-pro")
		XCTAssertEqual(snapshots[.openCode]?.preferredModelRaw, "openai/gpt-5")
		XCTAssertEqual(ACPDynamicModelStore.load(providerID: .antigravity, defaults: defaults)?.preferredModelRaw, "gemini-2.5-pro")
		XCTAssertEqual(ACPDynamicModelStore.load(providerID: .openCode, defaults: defaults)?.preferredModelRaw, "openai/gpt-5")
	}
}
