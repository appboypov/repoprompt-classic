//
//  MCPIntegrationHelperTOMLParsingTests.swift
//  RepoPromptTests
//
//  Integration tests for TOML config parsing with file I/O
//

import XCTest
@testable import RepoPrompt

final class MCPIntegrationHelperTOMLParsingTests: XCTestCase {

	private func mutateCodexPersistentConfigForInstall(_ content: String) -> String {
		CodexIntegrationConfiguration.mutatedPersistentMCPConfigContent(
			from: content,
			defaultEnabledIfMissing: true,
			forceEnabled: true
		).content
	}

	private func toolOutputLimitLines(in content: String) -> [String] {
		content.components(separatedBy: "\n")
			.filter { line in
				line.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("tool_output_token_limit")
			}
	}

	private func topLevelToolOutputLimitLines(in content: String) -> [String] {
		let lines = content.components(separatedBy: "\n")
		let firstHeaderIndex = lines.firstIndex { line in
			let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
			return trimmed.hasPrefix("[") && (trimmed.hasSuffix("]") || trimmed.contains("] #"))
		} ?? lines.count
		return lines[..<firstHeaderIndex].filter { line in
			line.contains("tool_output_token_limit")
		}
	}

	private func allToolOutputLimitLines(in content: String) -> [String] {
		content.components(separatedBy: "\n")
			.filter { $0.contains("tool_output_token_limit") }
	}

	private func occurrences(of needle: String, in haystack: String) -> Int {
		guard !needle.isEmpty else { return 0 }
		return haystack.components(separatedBy: needle).count - 1
	}

	// MARK: - Codex Persistent Config Mutation Tests

	func testCodexPersistentMutationRespectsUnderscoredTopLevelToolOutputLimit() throws {
		let tomlContent = """
		tool_output_token_limit = 25_000

		[profiles.default]
		model = "gpt-5"
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)
		let limitLines = toolOutputLimitLines(in: output)

		XCTAssertEqual(limitLines, ["tool_output_token_limit = 25_000"])
		XCTAssertEqual(topLevelToolOutputLimitLines(in: output), ["tool_output_token_limit = 25_000"])
		XCTAssertFalse(output.contains("tool_output_token_limit = 25000"))
	}

	func testCodexPersistentMutationRespectsUnderscoredTopLevelToolOutputLimitWithInlineComment() throws {
		let tomlContent = """
		tool_output_token_limit = 25_000 # user configured

		[profiles.default]
		model = "gpt-5"
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)
		let limitLines = toolOutputLimitLines(in: output)

		XCTAssertEqual(limitLines, ["tool_output_token_limit = 25_000 # user configured"])
		XCTAssertEqual(topLevelToolOutputLimitLines(in: output), ["tool_output_token_limit = 25_000 # user configured"])
		XCTAssertFalse(output.contains("tool_output_token_limit = 25000"))
	}

	func testCodexPersistentMutationStripsScopedLimitWithoutDuplicatingUnderscoredGlobalLimit() throws {
		let command = RepoPromptMCPServerConfiguration.repoPrompt.command
		let tomlContent = """
		tool_output_token_limit = 25_000

		[mcp_servers.RepoPrompt]
		command = "\(command)"
		args = []
		tool_output_token_limit = 25000
		enabled = true
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)
		let limitLines = toolOutputLimitLines(in: output)

		XCTAssertEqual(limitLines, ["tool_output_token_limit = 25_000"])
		XCTAssertEqual(topLevelToolOutputLimitLines(in: output), ["tool_output_token_limit = 25_000"])
		XCTAssertFalse(output.contains("\ntool_output_token_limit = 25000"))
	}

	func testCodexPersistentMutationRepairsPriorDuplicateAfterUnderscoredGlobalLimit() throws {
		let tomlContent = """
		tool_output_token_limit = 25_000
		tool_output_token_limit = 25000

		[profiles.default]
		model = "gpt-5"
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)
		let limitLines = toolOutputLimitLines(in: output)

		XCTAssertEqual(limitLines, ["tool_output_token_limit = 25_000"])
		XCTAssertEqual(topLevelToolOutputLimitLines(in: output), ["tool_output_token_limit = 25_000"])
	}

	func testCodexPersistentMutationStillAddsCanonicalGlobalLimitWhenMissing() throws {
		let tomlContent = """
		[profiles.default]
		model = "gpt-5"
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)
		let limitLines = toolOutputLimitLines(in: output)

		XCTAssertEqual(limitLines, ["tool_output_token_limit = 25000"])
		XCTAssertEqual(topLevelToolOutputLimitLines(in: output), ["tool_output_token_limit = 25000"])
	}

	func testCodexPersistentMutationRecognizesQuotedTopLevelToolOutputLimitKey() throws {
		let tomlContent = """
		"tool_output_token_limit" = 25_000

		[profiles.default]
		model = "gpt-5"
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)

		XCTAssertEqual(topLevelToolOutputLimitLines(in: output), ["\"tool_output_token_limit\" = 25_000"])
		XCTAssertFalse(output.contains("tool_output_token_limit = 25000"))
	}

	func testCodexPersistentMutationRepairsMixedQuotedAndBareTopLevelToolOutputLimitDuplicates() throws {
		let tomlContent = """
		"tool_output_token_limit" = 25_000
		tool_output_token_limit = 25000

		[profiles.default]
		model = "gpt-5"
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)

		XCTAssertEqual(topLevelToolOutputLimitLines(in: output), ["\"tool_output_token_limit\" = 25_000"])
		XCTAssertFalse(output.contains("\ntool_output_token_limit = 25000"))
	}

	func testCodexPersistentMutationTreatsHeaderCommentsAsTableBoundaries() throws {
		let tomlContent = """
		[profiles.default] # active profile
		tool_output_token_limit = 123
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)

		XCTAssertTrue(output.hasPrefix("tool_output_token_limit = 25000\n[profiles.default] # active profile"))
		XCTAssertTrue(output.contains("[profiles.default] # active profile\ntool_output_token_limit = 123"))
		XCTAssertEqual(topLevelToolOutputLimitLines(in: output), ["tool_output_token_limit = 25000"])
	}

	func testCodexPersistentMutationUsesRepoPromptHeaderWithTrailingCommentInsteadOfAppendingDuplicate() throws {
		let tomlContent = """
		tool_output_token_limit = 25_000

		[mcp_servers.RepoPrompt] # managed
		command = "/old/path"
		args = []
		tool_output_token_limit = 25000
		enabled = false
		"""

		let command = RepoPromptMCPServerConfiguration.repoPrompt.command
		let output = mutateCodexPersistentConfigForInstall(tomlContent)

		XCTAssertEqual(occurrences(of: "[mcp_servers.RepoPrompt]", in: output), 1)
		XCTAssertTrue(output.contains("[mcp_servers.RepoPrompt] # managed"))
		XCTAssertTrue(output.contains("command = \"\(command)\""))
		XCTAssertTrue(output.contains("args = []"))
		XCTAssertTrue(output.contains("enabled = true"))
		XCTAssertEqual(allToolOutputLimitLines(in: output), ["tool_output_token_limit = 25_000"])
	}

	func testCodexPersistentMutationUsesQuotedRepoPromptHeaderInsteadOfAppendingBareDuplicate() throws {
		let tomlContent = """
		tool_output_token_limit = 25_000

		[mcp_servers."RepoPrompt"]
		command = "/old/path"
		args = []
		tool_output_token_limit = 25000
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)

		XCTAssertTrue(output.contains("[mcp_servers.\"RepoPrompt\"]"))
		XCTAssertFalse(output.contains("\n[mcp_servers.RepoPrompt]\n"))
		XCTAssertEqual(allToolOutputLimitLines(in: output), ["tool_output_token_limit = 25_000"])
	}

	func testCodexPersistentMutationStripsQuotedAndTabbedScopedToolOutputLimit() throws {
		let tomlContent = """
		tool_output_token_limit = 25_000

		[mcp_servers.RepoPrompt]
		"tool_output_token_limit"	=	25000
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)

		XCTAssertEqual(allToolOutputLimitLines(in: output), ["tool_output_token_limit = 25_000"])
		XCTAssertFalse(output.contains("\"tool_output_token_limit\"\t=\t25000"))
	}

	func testCodexMCPServerEntriesFromContentIgnoresQuotedServerSubsections() throws {
		let tomlContent = """
		[mcp_servers."server.with.dot"]
		command = "/server"

		[mcp_servers."server.with.dot".env]
		TOKEN = "abc"

		[mcp_servers.Plain] # comment
		command = "/plain"
		"""

		let entries = CodexIntegrationConfiguration.mcpServerEntries(fromConfigContent: tomlContent)

		XCTAssertEqual(entries.map(\.normalizedName), ["server.with.dot", "Plain"])
		XCTAssertEqual(entries.map(\.cliPathComponent), ["\"server.with.dot\"", "Plain"])
	}

	func testCodexToolTimeoutMutationHandlesHeaderAndCommandComments() throws {
		let command = RepoPromptMCPServerConfiguration.repoPrompt.command
		let tomlContent = """
		[mcp_servers."RepoPrompt"] # managed
		command = "\(command)" # stable helper
		args = []
		tool_timeout_sec = 10_000 # already equivalent
		"""

		let result = CodexIntegrationConfiguration.mutatedToolTimeoutConfigContent(from: tomlContent)
		let timeoutLines = result.content.components(separatedBy: "\n")
			.filter { $0.contains("tool_timeout_sec") }

		XCTAssertTrue(result.foundTarget)
		XCTAssertTrue(result.changed)
		XCTAssertEqual(timeoutLines, ["tool_timeout_sec = 10_000 # already equivalent"])
		XCTAssertEqual(topLevelToolOutputLimitLines(in: result.content), ["tool_output_token_limit = 25000"])
	}

	func testCodexPersistentMutationHandlesCRLFHeadersAndAssignments() throws {
		let tomlContent = "tool_output_token_limit = 25_000\r\n\r\n[mcp_servers.\"RepoPrompt\"] # managed\r\ncommand = \"/old/path\"\r\nargs\t=\t[]\r\n\"tool_output_token_limit\"\t=\t25000\r\n"

		let output = mutateCodexPersistentConfigForInstall(tomlContent)
		let limitLines = allToolOutputLimitLines(in: output)
			.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

		XCTAssertTrue(output.contains("[mcp_servers.\"RepoPrompt\"] # managed"))
		XCTAssertFalse(output.contains("\n[mcp_servers.RepoPrompt]\n"))
		XCTAssertEqual(limitLines, ["tool_output_token_limit = 25_000"])
	}

	func testCodexPersistentMutationDoesNotRespectMalformedTrailingDottedLimitKey() throws {
		let tomlContent = """
		tool_output_token_limit. = 25_000

		[profiles.default]
		model = "gpt-5"
		"""

		let output = mutateCodexPersistentConfigForInstall(tomlContent)

		XCTAssertTrue(output.contains("tool_output_token_limit. = 25_000\n\ntool_output_token_limit = 25000\n[profiles.default]"))
	}

	func testCodexToolTimeoutMutationHandlesCRLFHeaderCommandAndTimeout() throws {
		let command = RepoPromptMCPServerConfiguration.repoPrompt.command
		let tomlContent = "[mcp_servers.\"RepoPrompt\"] # managed\r\ncommand = \"\(command)\" # stable helper\r\nargs = []\r\ntool_timeout_sec = 10_000 # already equivalent\r\n"

		let result = CodexIntegrationConfiguration.mutatedToolTimeoutConfigContent(from: tomlContent)
		let timeoutLines = result.content.components(separatedBy: "\n")
			.filter { $0.contains("tool_timeout_sec") }
			.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

		XCTAssertTrue(result.foundTarget)
		XCTAssertEqual(timeoutLines, ["tool_timeout_sec = 10_000 # already equivalent"])
		XCTAssertEqual(topLevelToolOutputLimitLines(in: result.content), ["tool_output_token_limit = 25000"])
	}

	/// Test empty and whitespace-only names
	func testEmptyAndWhitespaceNames() throws {
		let result1 = MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "")
		XCTAssertEqual(result1, "\"\"", "Empty string should return quoted empty string")

		// Whitespace-only strings require quoting
		let result2 = MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "   ")
		XCTAssertEqual(result2, "\"   \"", "Whitespace-only should be quoted")

		let result3 = MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "\t")
		XCTAssertEqual(result3, "\"\\t\"", "Tab should be quoted and escaped")
	}

	/// Test that bare key validation is correct per TOML spec
	func testBareKeyValidation() throws {
		// TOML bare keys: A-Z, a-z, 0-9, -, _
		let validBareKeys = [
			"a", "Z", "0", "-", "_",
			"abc123", "ABC-123", "test_key",
			"CamelCase", "snake_case", "kebab-case",
		]

		for key in validBareKeys {
			let result = MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: key)
			XCTAssertEqual(result, key, "\(key) should be a valid bare key")
		}

		let invalidBareKeys = [
			"has space", "has.dot", "has@at", "has#hash",
			"has!bang", "has$dollar", "has+plus", "has=equals",
			"has[bracket", "has{brace", "has|pipe",
		]

		for key in invalidBareKeys {
			let result = MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: key)
			XCTAssertTrue(result.hasPrefix("\""),
						 "\(key) should NOT be a valid bare key and must be quoted")
		}
	}
}
