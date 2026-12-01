import XCTest
@testable import RepoPrompt

final class CodexModelPollingServiceTests: XCTestCase {
	private actor StubClient: CodexModelListingClient {
		enum Response {
			case success([CodexAppServerClient.RemoteModel])
			case failure(TestError)
		}

		enum TestError: Error, Sendable {
			case transient
		}

		private var responses: [Response]
		private var stopCount = 0

		init(responses: [Response]) {
			self.responses = responses
		}

		func listModels(limit: Int) async throws -> [CodexAppServerClient.RemoteModel] {
			guard !responses.isEmpty else { return [] }
			switch responses.removeFirst() {
			case .success(let models):
				return models
			case .failure(let error):
				throw error
			}
		}

		func stop() async {
			stopCount += 1
		}

		func snapshotStopCount() -> Int {
			stopCount
		}
	}

	override func tearDown() async throws {
		AgentCodexModelRegistry.shared.updateLiveModels([])
		try await super.tearDown()
	}

	func testRefreshNowKeepsLastSnapshotAcrossTransientFailure() async {
		let firstModels = [makeModel(id: "first")]
		let secondModels = [makeModel(id: "second")]
		let client = StubClient(responses: [
			.success(firstModels),
			.failure(.transient),
			.success(secondModels)
		])
		let service = CodexModelPollingService(client: client, intervalNanos: 3_600_000_000_000)

		await service.refreshNow()
		let firstSnapshot = await service.latestSnapshot()
		XCTAssertEqual(firstSnapshot?.models, firstModels)

		await service.refreshNow()
		let snapshotAfterFailure = await service.latestSnapshot()
		XCTAssertEqual(snapshotAfterFailure?.models, firstModels)

		await service.refreshNow()
		let recoveredSnapshot = await service.latestSnapshot()
		XCTAssertEqual(recoveredSnapshot?.models, secondModels)
	}

	func testRegistryIgnoresSemanticallyEquivalentUpdates() {
		let initialModels = [
			makeModel(
				id: "gpt-5.3-codex",
				description: "Frontier coding model",
				supportedReasoningEfforts: [
					(reasoningEffort: "medium", description: "Medium effort"),
					(reasoningEffort: "xhigh", description: "XHigh effort")
				],
				defaultReasoningEffort: "xhigh"
			)
		]
		let semanticallyEquivalentModels = [
			makeModel(
				id: "  gpt-5.3-codex  ",
				model: " gpt-5.3-codex ",
				displayName: "  gpt-5.3-codex  ",
				description: "  Frontier coding model  ",
				supportedReasoningEfforts: [
					(reasoningEffort: "unsupported", description: "Ignored"),
					(reasoningEffort: " X-HIGH ", description: " XHigh effort "),
					(reasoningEffort: " medium ", description: " Medium effort ")
				],
				defaultReasoningEffort: " X-HIGH "
			)
		]

		XCTAssertTrue(AgentCodexModelRegistry.shared.updateLiveModels(initialModels))
		XCTAssertFalse(AgentCodexModelRegistry.shared.updateLiveModels(semanticallyEquivalentModels))
	}

	func testShutdownFinishesSubscriberStream() async {
		let client = StubClient(responses: [.success([makeModel(id: "live")])])
		let service = CodexModelPollingService(client: client, intervalNanos: 3_600_000_000_000)
		let stream = await service.subscribe()
		let ended = expectation(description: "stream ended")

		let reader = Task {
			for await _ in stream {}
			ended.fulfill()
		}

		await service.shutdown(finishSubscribers: true)
		await fulfillment(of: [ended], timeout: 1.0)
		reader.cancel()
	}

	func testShutdownStopsOwnedClient() async {
		let client = StubClient(responses: [])
		let service = CodexModelPollingService(
			client: client,
			intervalNanos: 3_600_000_000_000,
			stopClientOnShutdown: true
		)

		await service.shutdown(finishSubscribers: true)
		let stopCount = await client.snapshotStopCount()
		XCTAssertEqual(stopCount, 1)
	}

	func testShutdownDoesNotStopBorrowedClient() async {
		let client = StubClient(responses: [])
		let service = CodexModelPollingService(
			client: client,
			intervalNanos: 3_600_000_000_000,
			stopClientOnShutdown: false
		)

		await service.shutdown(finishSubscribers: true)
		let stopCount = await client.snapshotStopCount()
		XCTAssertEqual(stopCount, 0)
	}

	private func makeModel(
		id: String,
		model: String? = nil,
		displayName: String? = nil,
		description: String = "test",
		isDefault: Bool = false,
		supportedReasoningEfforts: [(reasoningEffort: String, description: String)] = [],
		defaultReasoningEffort: String? = nil
	) -> CodexAppServerClient.RemoteModel {
		CodexAppServerClient.RemoteModel(
			id: id,
			model: model ?? id,
			displayName: displayName ?? id,
			description: description,
			isDefault: isDefault,
			supportedReasoningEfforts: supportedReasoningEfforts.map {
				CodexAppServerClient.RemoteReasoningEffort(
					reasoningEffort: $0.reasoningEffort,
					description: $0.description
				)
			},
			defaultReasoningEffort: defaultReasoningEffort
		)
	}
}
