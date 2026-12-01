import XCTest
@testable import RepoPrompt

final class CodexAppServerIntegrationTests: XCTestCase {

	var client: CodexAppServerClient!

	override func setUp() async throws {
		try await super.setUp()
		client = CodexAppServerClient()
	}

	override func tearDown() async throws {
		await client.stop()
		try await super.tearDown()
	}

	func testStartIfNeededReportsExecutableUnavailableBeforeSpawnForMissingExplicitCommand() async throws {
		let missingCodex = FileManager.default.temporaryDirectory
			.appendingPathComponent(UUID().uuidString)
			.appendingPathComponent("codex")
		await client.updateConfig(
			CodexAppServerClient.Config(
				commandName: missingCodex.path,
				additionalPathHints: [],
				enableDebugLogging: false,
				requestTimeout: nil,
				workingDirectory: FileManager.default.temporaryDirectory.path
			)
		)

		do {
			try await client.startIfNeeded()
			XCTFail("Expected executable-unavailable startup failure")
		} catch let error as CodexAppServerClient.ClientError {
			guard case .executableUnavailable(let message) = error else {
				return XCTFail("Expected executable-unavailable, got: \(error)")
			}
			XCTAssertEqual(
				message,
				"Codex CLI resolved to `\(missingCodex.path)`, but that file does not exist. Reinstall Codex CLI or fix your shell PATH."
			)
			let processID = await client.debugProcessID()
			XCTAssertNil(processID, "Executable preflight should fail before spawning app-server")
		} catch {
			XCTFail("Unexpected error: \(error)")
		}
	}
}
