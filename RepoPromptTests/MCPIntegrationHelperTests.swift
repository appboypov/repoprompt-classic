//
//  MCPIntegrationHelperTests.swift
//  RepoPromptTests
//
//  Created by Claude Code
//

import XCTest
@testable import RepoPrompt

final class MCPIntegrationHelperTests: XCTestCase {

	// MARK: - codexCLIPathComponent Tests

	func testCLIPathComponent_SpecialCharacters() {
		// Strings with special characters must be quoted and escaped
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "My Server"), "\"My Server\"")
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "server.name"), "\"server.name\"")
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "server:port"), "\"server:port\"")
	}

	func testCLIPathComponent_EscapeSequences() {
		// Test proper escaping of special characters
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "quote\"test"), "\"quote\\\"test\"")
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "back\\slash"), "\"back\\\\slash\"")
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "new\nline"), "\"new\\nline\"")
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "carriage\rreturn"), "\"carriage\\rreturn\"")
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "tab\there"), "\"tab\\there\"")
	}

	// MARK: - Real-World Scenario Tests

	func testRealWorldScenario_DangerousCharacters() {
		// Test characters that could cause command injection if not properly escaped
		let testCases = [
			("server; rm -rf /", "\"server; rm -rf /\""),
			("server && echo pwned", "\"server && echo pwned\""),
			("server | cat /etc/passwd", "\"server | cat /etc/passwd\""),
			("server`whoami`", "\"server`whoami`\""),
			("server$(whoami)", "\"server$(whoami)\""),
		]

		for (input, expected) in testCases {
			let result = MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: input)
			XCTAssertEqual(result, expected, "Failed to safely quote dangerous input: \(input)")
		}
	}

	// MARK: - Edge Cases

	func testEdgeCase_UnicodeCharacters() {
		// Unicode characters require quoting
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "test🚀server"), "\"test🚀server\"")
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "サーバー"), "\"サーバー\"")
		XCTAssertEqual(MCPIntegrationHelper.codexCLIPathComponent(forNormalizedServerName: "sервер"), "\"sервер\"")
	}

	// MARK: - RepoPrompt permission auto-approval matching

	func testRepoPromptPermissionAutoApprovalMatchesCursorDisplayLabelToolName() {
		let match = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
			requestToolName: "RepoPrompt-git: git",
			requestPayload: ["command": "git status"]
		)

		XCTAssertEqual(match?.source, .serverIdentifier)
		XCTAssertEqual(match?.normalizedToolName, "git")
		XCTAssertEqual(match?.serverIdentifier, "RepoPrompt-git")
	}

	func testRepoPromptPermissionAutoApprovalMatchesCursorDisplayLabelFromPayloadTitle() {
		let match = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
			requestToolName: nil,
			requestPayload: [
				"toolCall": [
					"title": "RepoPrompt-git: git"
				]
			]
		)

		XCTAssertEqual(match?.source, .serverIdentifier)
		XCTAssertEqual(match?.normalizedToolName, "git")
		XCTAssertEqual(match?.serverIdentifier, "RepoPrompt-git")
	}

	func testRepoPromptPermissionAutoApprovalDoesNotMatchArbitraryRepoPromptMention() {
		let match = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
			requestToolName: "grep RepoPrompt docs",
			requestPayload: ["command": "grep RepoPrompt README.md"]
		)

		XCTAssertNil(match)
	}

	func testRepoPromptPermissionAutoApprovalDoesNotMatchOtherServerDisplayLabel() {
		let match = MCPIntegrationHelper.repoPromptPermissionAutoApprovalMatch(
			requestToolName: "OtherServer: git",
			requestPayload: [:]
		)

		XCTAssertNil(match)
	}

	func testClaudeAgentModeKeepsNativeSkillToolEnabled() {
		let disallowed = MCPIntegrationHelper.claudeDisallowedTools(for: .agentRun)

		XCTAssertFalse(disallowed.contains("Skill"))
		XCTAssertTrue(disallowed.contains("Write"))
		XCTAssertTrue(disallowed.contains("Edit"))
	}

	func testClaudeAgentModeDisablesNativeBashUnlessExplicitlyAllowed() {
		let disallowedByDefault = MCPIntegrationHelper.claudeDisallowedTools(for: .agentRun)
		let disallowedWhenAllowed = MCPIntegrationHelper.claudeDisallowedTools(for: .agentRun, allowNativeBashTool: true)
		let bashToolNames = ["Bash", "BashOutput", "KillShell"]

		for toolName in bashToolNames {
			XCTAssertTrue(disallowedByDefault.contains(toolName), "Expected \(toolName) to be disabled by default")
			XCTAssertFalse(disallowedWhenAllowed.contains(toolName), "Expected \(toolName) to be allowed when native Bash is enabled")
		}
	}

	func testClaudeDiscoveryConfigAllowsNativeBashButKeepsMutationToolsDisallowed() {
		let config = ClaudeCodeAgentConfig.discovery()
		let bashToolNames = ["Bash", "BashOutput", "KillShell"]

		XCTAssertTrue(config.allowNativeBashTool)
		for toolName in bashToolNames {
			XCTAssertFalse(config.disallowedBuiltInTools.contains(toolName), "Expected discovery config to allow \(toolName)")
		}
		XCTAssertTrue(config.disallowedBuiltInTools.contains("Write"))
		XCTAssertTrue(config.disallowedBuiltInTools.contains("Edit"))
		XCTAssertTrue(config.disallowedBuiltInTools.contains("Task"))
	}

	func testClaudeMonitorToolIsDisabledInAllContexts() {
		let contexts: [AgentCLIToolContext] = [
			.agentRun,
			.discoverRun,
			.delegateEdit,
			.promptOnly,
			.terminal
		]

		for context in contexts {
			XCTAssertTrue(
				MCPIntegrationHelper.claudeDisallowedTools(for: context).contains("Monitor"),
				"Expected Monitor to be disallowed for \(context)"
			)
			XCTAssertTrue(
				MCPIntegrationHelper.claudeDisallowedTools(for: context, allowNativeBashTool: true).contains("Monitor"),
				"Expected Monitor to remain disallowed when native Bash is allowed for \(context)"
			)
		}
	}

	func testInstallAgentsSkills_CLIFrontmatterNameMatchesParentDirectory() throws {
		let workspaceURL = try makeTemporaryDirectory(named: "agents-cli-skills")

		let installed = MCPIntegrationHelper.installAgentsSkills(workspacePath: workspaceURL.path, useCLIVariant: true)
		XCTAssertEqual(installed, 9)

		let skillDirectoryURL = workspaceURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-build-cli", isDirectory: true)
		let skillFileURL = skillDirectoryURL.appendingPathComponent("SKILL.md")
		let skillContents = try String(contentsOf: skillFileURL, encoding: .utf8)

		let orchestrateSkillDirectoryURL = workspaceURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-orchestrate-cli", isDirectory: true)
		let orchestrateSkillFileURL = orchestrateSkillDirectoryURL.appendingPathComponent("SKILL.md")
		let orchestratePolicyFileURL = orchestrateSkillDirectoryURL
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")
		let orchestrateSkillContents = try String(contentsOf: orchestrateSkillFileURL, encoding: .utf8)
		let oracleExportCLIPolicyFileURL = workspaceURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-oracle-export-cli", isDirectory: true)
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")
		let reminderCLIPolicyFileURL = workspaceURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-reminder-cli", isDirectory: true)
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")

		XCTAssertTrue(FileManager.default.fileExists(atPath: skillFileURL.path))
		XCTAssertTrue(skillContents.contains("name: \"rp-build-cli\""))
		XCTAssertTrue(FileManager.default.fileExists(atPath: orchestrateSkillFileURL.path))
		XCTAssertTrue(FileManager.default.fileExists(atPath: orchestratePolicyFileURL.path))
		XCTAssertTrue(orchestrateSkillContents.contains("name: \"rp-orchestrate-cli\""))
		XCTAssertEqual(
			try String(contentsOf: orchestratePolicyFileURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)
		XCTAssertEqual(
			try String(contentsOf: oracleExportCLIPolicyFileURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)
		// The CLI variant of rp-reminder must NOT be implicitly invokable — only the
		// MCP variant stays auto-invocable (see codexSkillAgentPolicy).
		XCTAssertEqual(
			try String(contentsOf: reminderCLIPolicyFileURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)
	}

	@MainActor
	func testAgentSkillCatalogResolvesQuotedSkillFrontmatter() async throws {
		let homeURL = try makeTemporaryDirectory(named: "quoted-skill-home")
		let skillDirectoryURL = homeURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-investigate", isDirectory: true)
		try FileManager.default.createDirectory(at: skillDirectoryURL, withIntermediateDirectories: true)
		try ClaudeCodeCommands.rpInvestigateCLI.write(
			to: skillDirectoryURL.appendingPathComponent("SKILL.md"),
			atomically: true,
			encoding: .utf8
		)

		let catalog = AgentSkillCatalog(homeDirectoryURL: homeURL)
		await catalog.refresh(workspacePaths: [], agentKind: .codexExec)

		let skill = catalog.resolve(name: "rp-investigate")
		XCTAssertEqual(skill?.name, "rp-investigate")
		XCTAssertEqual(
			skill?.description,
			"Deep investigation with rp-cli commands: tools gather evidence, follow-up reasoning synthesizes selected context"
		)
	}

	func testInstallAgentsSkills_WritesCodexPolicyFilesAndRepairsMissingPolicy() throws {
		let workspaceURL = try makeTemporaryDirectory(named: "agents-skills")

		let installed = MCPIntegrationHelper.installAgentsSkills(workspacePath: workspaceURL.path, useCLIVariant: false)
		XCTAssertEqual(installed, 9)

		let buildPolicyURL = workspaceURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-build", isDirectory: true)
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")
		let reminderPolicyURL = workspaceURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-reminder", isDirectory: true)
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")
		let oracleExportPolicyURL = workspaceURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-oracle-export", isDirectory: true)
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")
		let orchestrateSkillURL = workspaceURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-orchestrate", isDirectory: true)
			.appendingPathComponent("SKILL.md")
		let orchestratePolicyURL = workspaceURL
			.appendingPathComponent(".agents", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-orchestrate", isDirectory: true)
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")

		XCTAssertEqual(
			try String(contentsOf: buildPolicyURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)
		XCTAssertEqual(
			try String(contentsOf: reminderPolicyURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: true"
		)
		XCTAssertEqual(
			try String(contentsOf: oracleExportPolicyURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)
		XCTAssertTrue(FileManager.default.fileExists(atPath: orchestrateSkillURL.path))
		XCTAssertEqual(
			try String(contentsOf: orchestratePolicyURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)

		try FileManager.default.removeItem(at: buildPolicyURL)
		XCTAssertFalse(FileManager.default.fileExists(atPath: buildPolicyURL.path))

		let repaired = MCPIntegrationHelper.installAgentsSkills(workspacePath: workspaceURL.path, useCLIVariant: false)
		XCTAssertEqual(repaired, 9)
		XCTAssertEqual(
			try String(contentsOf: buildPolicyURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)
	}

	func testInstallClaudeCodeCommands_WritesCodexPolicyFiles() throws {
		let workspaceURL = try makeTemporaryDirectory(named: "claude-skills")

		let installed = MCPIntegrationHelper.installClaudeCodeCommands(workspacePath: workspaceURL.path, useCLIVariant: false)
		XCTAssertEqual(installed, 9)

		let reviewPolicyURL = workspaceURL
			.appendingPathComponent(".claude", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-review", isDirectory: true)
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")
		let oracleExportPolicyURL = workspaceURL
			.appendingPathComponent(".claude", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-oracle-export", isDirectory: true)
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")
		let orchestrateSkillURL = workspaceURL
			.appendingPathComponent(".claude", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-orchestrate", isDirectory: true)
			.appendingPathComponent("SKILL.md")
		let orchestratePolicyURL = workspaceURL
			.appendingPathComponent(".claude", isDirectory: true)
			.appendingPathComponent("skills", isDirectory: true)
			.appendingPathComponent("rp-orchestrate", isDirectory: true)
			.appendingPathComponent("agents", isDirectory: true)
			.appendingPathComponent("openai.yaml")

		XCTAssertEqual(
			try String(contentsOf: reviewPolicyURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)
		XCTAssertEqual(
			try String(contentsOf: oracleExportPolicyURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)
		XCTAssertTrue(FileManager.default.fileExists(atPath: orchestrateSkillURL.path))
		XCTAssertEqual(
			try String(contentsOf: orchestratePolicyURL, encoding: .utf8),
			"policy:\n  allow_implicit_invocation: false"
		)
	}

	private func makeTemporaryDirectory(named prefix: String) throws -> URL {
		let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
		addTeardownBlock {
			try? FileManager.default.removeItem(at: url)
		}
		return url
	}
}
