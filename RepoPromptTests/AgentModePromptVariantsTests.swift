import XCTest
@testable import RepoPrompt

final class AgentModePromptVariantsTests: XCTestCase {

	// MARK: - Variant matrix

	/// The interesting combinations of (taskLabelKind, agentKind) to generate.
	/// We skip exhaustive cross-product and focus on the combos that actually differ.
	private struct PromptVariant {
		let label: String
		let taskLabelKind: AgentModelCatalog.TaskLabelKind?
		let agentKind: DiscoverAgentKind?
		let includeWaitTool: Bool
		let includeShareThoughts: Bool
	}

	private static let claudeFamilyAgentKinds: [DiscoverAgentKind] = [
		.claudeCode,
		.claudeCodeGLM,
		.kimiCode,
		.customClaudeCompatible,
	]

	private static let variants: [PromptVariant] = [
		// --- Standard (no role) ---
		PromptVariant(label: "standard_claude", taskLabelKind: nil, agentKind: .claudeCode, includeWaitTool: false, includeShareThoughts: false),
		PromptVariant(label: "standard_codex", taskLabelKind: nil, agentKind: .codexExec, includeWaitTool: false, includeShareThoughts: false),
		PromptVariant(label: "standard_gemini", taskLabelKind: nil, agentKind: .antigravity, includeWaitTool: false, includeShareThoughts: false),

		// --- Explore role ---
		PromptVariant(label: "explore_claude", taskLabelKind: .explore, agentKind: .claudeCode, includeWaitTool: false, includeShareThoughts: false),
		PromptVariant(label: "explore_codex", taskLabelKind: .explore, agentKind: .codexExec, includeWaitTool: false, includeShareThoughts: false),
		PromptVariant(label: "explore_gemini", taskLabelKind: .explore, agentKind: .antigravity, includeWaitTool: false, includeShareThoughts: false),

		// --- Engineer role ---
		PromptVariant(label: "engineer_claude", taskLabelKind: .engineer, agentKind: .claudeCode, includeWaitTool: false, includeShareThoughts: false),
		PromptVariant(label: "engineer_codex", taskLabelKind: .engineer, agentKind: .codexExec, includeWaitTool: false, includeShareThoughts: false),
		PromptVariant(label: "engineer_gemini", taskLabelKind: .engineer, agentKind: .antigravity, includeWaitTool: false, includeShareThoughts: false),

		// --- Pair role (should match standard) ---
		PromptVariant(label: "pair_claude", taskLabelKind: .pair, agentKind: .claudeCode, includeWaitTool: false, includeShareThoughts: false),

		// --- Design role (should match standard) ---
		PromptVariant(label: "design_claude", taskLabelKind: .design, agentKind: .claudeCode, includeWaitTool: false, includeShareThoughts: false),
	]

	// MARK: - Structural assertions

	/// Verify explore prompts do NOT mention tools that are hidden from explore agents.
	func testExplorePromptsOmitHiddenTools() {
		let forbiddenTerms = [
			"apply_edits",
			"file_actions",
			"agent_explore",
			"agent_run",
			"agent_manage",
			"ask_oracle",
			"oracle_chat_log",
			"context_builder",
			"manage_selection",
			"workspace_context",
		]

		for agentKind in [DiscoverAgentKind.claudeCode, .codexExec, .antigravity] {
			let prompt = SystemPromptService.agentModePrompt(
				agentKind: agentKind,
				taskLabelKind: .explore
			)

			for term in forbiddenTerms {
				XCTAssertFalse(
					prompt.contains(term),
					"Explore prompt for \(agentKind.rawValue) should not mention '\(term)'"
				)
			}
		}
	}

	/// Verify engineer prompts do NOT mention full delegation but DO mention editing and scoped explore tools.
	func testEngineerPromptsOmitDelegationButKeepEditing() {
		let forbiddenTerms = ["agent_run", "agent_manage"]
		let requiredTerms = ["apply_edits", "file_actions", "ask_oracle", "agent_explore"]

		for agentKind in [DiscoverAgentKind.claudeCode, .codexExec, .antigravity] {
			let prompt = SystemPromptService.agentModePrompt(
				agentKind: agentKind,
				taskLabelKind: .engineer
			)

			for term in forbiddenTerms {
				XCTAssertFalse(
					prompt.contains(term),
					"Engineer prompt for \(agentKind.rawValue) should not mention '\(term)'"
				)
			}
			for term in requiredTerms {
				XCTAssertTrue(
					prompt.contains(term),
					"Engineer prompt for \(agentKind.rawValue) should mention '\(term)'"
				)
			}
		}
	}

	/// Verify top-level (taskLabelKind == nil) prompts name `agent_run` / `agent_manage`
	/// but never `agent_explore`, which is hidden from top-level sessions by the MCP
	/// advertisement policy.
	func testTopLevelStandardPromptNamesAgentRunOnly() {
		for agentKind in Self.claudeFamilyAgentKinds {
			let prompt = SystemPromptService.agentModePrompt(
				agentKind: agentKind,
				taskLabelKind: nil
			)

			for term in ["apply_edits", "file_actions", "ask_oracle", "oracle_chat_log", "agent_run", "agent_manage"] {
				XCTAssertTrue(
					prompt.contains(term),
					"Top-level standard prompt for \(agentKind.rawValue) should mention '\(term)'"
				)
			}

			XCTAssertFalse(
				prompt.contains("agent_explore"),
				"Top-level standard prompt for \(agentKind.rawValue) must not name `agent_explore` — it is hidden from top-level sessions"
			)
		}
	}

	/// Verify non-explore sub-agent prompts (taskLabelKind == .pair / .design) name only
	/// `agent_explore` and do not mention `agent_run` / `agent_manage`, which are hidden
	/// from non-explore sub-agents by the MCP advertisement policy.
	func testSubAgentStandardPromptNamesAgentExploreOnly() {
		for agentKind in Self.claudeFamilyAgentKinds {
			for taskLabel in [AgentModelCatalog.TaskLabelKind.pair, .design] as [AgentModelCatalog.TaskLabelKind] {
				let prompt = SystemPromptService.agentModePrompt(
					agentKind: agentKind,
					taskLabelKind: taskLabel
				)

				for term in ["apply_edits", "file_actions", "ask_oracle", "oracle_chat_log", "agent_explore"] {
					XCTAssertTrue(
						prompt.contains(term),
						"Sub-agent prompt for \(agentKind.rawValue) (role=\(taskLabel.rawValue)) should mention '\(term)'"
					)
				}

				for term in ["agent_run", "agent_manage"] {
					XCTAssertFalse(
						prompt.contains(term),
						"Sub-agent prompt for \(agentKind.rawValue) (role=\(taskLabel.rawValue)) must not name '\(term)' — they are hidden by the advertisement policy"
					)
				}
			}
		}
	}

	/// Verify the export-delegation bullet names exactly one delegation tool per audience.
	/// A caller that sees `agent_run` must not be told about `agent_explore` and vice
	/// versa — the MCP advertisement policy never exposes both simultaneously to a given
	/// caller.
	func testExportDelegationBulletNamesCorrectToolPerAudience() {
		// Top-level agent session — should name agent_run, never agent_explore.
		let topLevelPrompt = SystemPromptService.agentModePrompt(
			agentKind: .claudeCode,
			taskLabelKind: nil
		)
		XCTAssertTrue(
			topLevelPrompt.contains("oracle_export_path"),
			"Top-level prompt should mention oracle_export_path export guidance"
		)
		XCTAssertTrue(
			topLevelPrompt.contains("`agent_run` `start` or `steer`"),
			"Top-level export guidance should name agent_run"
		)

		// Non-explore sub-agents — should name agent_explore, never agent_run.
		for taskLabel in [AgentModelCatalog.TaskLabelKind.pair, .design, .engineer] as [AgentModelCatalog.TaskLabelKind] {
			let prompt: String
			if taskLabel == .engineer {
				prompt = SystemPromptService.agentModePrompt(
					agentKind: .claudeCode,
					taskLabelKind: .engineer
				)
			} else {
				prompt = SystemPromptService.agentModePrompt(
					agentKind: .claudeCode,
					taskLabelKind: taskLabel
				)
			}
			XCTAssertTrue(
				prompt.contains("oracle_export_path"),
				"Sub-agent prompt (role=\(taskLabel.rawValue)) should mention oracle_export_path"
			)
			XCTAssertTrue(
				prompt.contains("`agent_explore` `start`"),
				"Sub-agent prompt (role=\(taskLabel.rawValue)) should name agent_explore in export guidance"
			)
			XCTAssertFalse(
				prompt.contains("`agent_run`"),
				"Sub-agent prompt (role=\(taskLabel.rawValue)) must not name agent_run anywhere"
			)
		}
	}

	/// The `Fragments.exportDelegationGuidance(for:)` helper should emit exactly one
	/// delegation tool per audience, matching the `ExportDelegationAudience` enum.
	/// `.none` must return an empty string.
	func testExportDelegationGuidanceFragmentMatchesAudience() {
		let runOnly = AgentModePrompts.Fragments.exportDelegationGuidance(for: .agentRunOnly)
		XCTAssertTrue(runOnly.contains("agent_run"))
		XCTAssertFalse(runOnly.contains("agent_explore"))
		XCTAssertFalse(runOnly.lowercased().contains("paste"))

		let exploreOnly = AgentModePrompts.Fragments.exportDelegationGuidance(for: .agentExploreOnly)
		XCTAssertTrue(exploreOnly.contains("agent_explore"))
		XCTAssertFalse(exploreOnly.contains("agent_run"))
		XCTAssertFalse(exploreOnly.lowercased().contains("paste"))

		let both = AgentModePrompts.Fragments.exportDelegationGuidance(for: .both)
		XCTAssertTrue(both.contains("agent_run"))
		XCTAssertTrue(both.contains("agent_explore"))
		XCTAssertFalse(both.lowercased().contains("paste"))

		XCTAssertEqual(
			AgentModePrompts.Fragments.exportDelegationGuidance(for: .none),
			"",
			".none audience must emit no guidance (explore/discover/delegate-edit surfaces cannot delegate)"
		)
	}

	/// Verify the explore prompt has no export-delegation wording — explore agents
	/// cannot produce or dispatch exports because ask_oracle / oracle_send /
	/// context_builder and agent_run / agent_explore are all hidden from them.
	func testExplorePromptHasNoDelegationWording() {
		for agentKind in [DiscoverAgentKind.claudeCode, .codexExec, .antigravity] {
			let prompt = SystemPromptService.agentModePrompt(
				agentKind: agentKind,
				taskLabelKind: .explore
			)
			for term in ["oracle_export_path", "oracle_export_instruction", "delegated-agent", "delegated agent"] {
				XCTAssertFalse(
					prompt.contains(term),
					"Explore prompt for \(agentKind.rawValue) must not mention '\(term)'"
				)
			}
		}
	}

	func testCodeMapsDisabledPromptVariantsDoNotAdvertiseGetCodeStructure() {
		for variant in Self.variants {
			let prompt = SystemPromptService.agentModePrompt(
				agentKind: variant.agentKind,
				taskLabelKind: variant.taskLabelKind,
				codeMapsDisabled: true
			)
			XCTAssertFalse(
				prompt.contains("get_code_structure"),
				"Disabled Code Maps prompt variant \(variant.label) should not advertise get_code_structure"
			)
			XCTAssertTrue(prompt.contains("file_search"))
			XCTAssertTrue(prompt.contains("read_file") || prompt.contains("RepoPrompt__read_file"))
		}
	}

	/// Verify Codex variants name the exact MCP tool for session naming with positive tool-call guidance.
	func testCodexVariantsUseExplicitSetStatusToolName() {
		for taskLabel in AgentModelCatalog.TaskLabelKind.allCases + [nil] as [AgentModelCatalog.TaskLabelKind?] {
			let prompt = SystemPromptService.agentModePrompt(
				agentKind: .codexExec,
				taskLabelKind: taskLabel
			)

			XCTAssertTrue(
				prompt.contains("mcp__RepoPrompt__set_status"),
				"Codex variant (role=\(taskLabel?.rawValue ?? "nil")) should name the exact RepoPrompt MCP set_status tool"
			)
			XCTAssertTrue(
				prompt.contains("RepoPrompt MCP tool call"),
				"Codex variant (role=\(taskLabel?.rawValue ?? "nil")) should describe set_status as a RepoPrompt MCP tool call"
			)
			XCTAssertFalse(
				prompt.lowercased().contains("bash/shell"),
				"Codex variant (role=\(taskLabel?.rawValue ?? "nil")) should use positive tool-call guidance instead of shell warnings"
			)
			XCTAssertFalse(
				prompt.lowercased().contains("session-title command"),
				"Codex variant (role=\(taskLabel?.rawValue ?? "nil")) should avoid shell-command-oriented session title wording"
			)
		}
	}

	func testCodexVariantsQualifyCommonRepoPromptToolRecommendations() {
		let standardPrompt = SystemPromptService.agentModePrompt(
			agentKind: .codexExec,
			taskLabelKind: nil
		)
		for toolName in [
			"file_search",
			"read_file",
			"get_code_structure",
			"apply_edits",
			"file_actions",
			"manage_selection",
			"prompt",
			"workspace_context",
			"ask_oracle",
			"oracle_chat_log",
			"agent_run",
			"agent_manage",
			"ask_user",
			"set_status",
		] {
			XCTAssertTrue(
				standardPrompt.contains("mcp__RepoPrompt__\(toolName)"),
				"Codex standard prompt should qualify RepoPrompt MCP tool '\(toolName)'"
			)
			XCTAssertFalse(
				standardPrompt.contains("`\(toolName)`"),
				"Codex standard prompt should not leave bare backticked tool '\(toolName)'"
			)
		}

		let engineerPrompt = SystemPromptService.agentModePrompt(
			agentKind: .codexExec,
			taskLabelKind: .engineer
		)
		XCTAssertTrue(engineerPrompt.contains("mcp__RepoPrompt__agent_explore"))
		XCTAssertFalse(engineerPrompt.contains("`agent_explore`"))
	}

	func testNonCodexVariantsDoNotUseCodexSetStatusToolName() {
		for agentKind in Self.claudeFamilyAgentKinds + [DiscoverAgentKind.antigravity] {
			for taskLabel in AgentModelCatalog.TaskLabelKind.allCases + [nil] as [AgentModelCatalog.TaskLabelKind?] {
				let prompt = SystemPromptService.agentModePrompt(
					agentKind: agentKind,
					taskLabelKind: taskLabel
				)

				XCTAssertFalse(
					prompt.contains("mcp__RepoPrompt__set_status"),
					"Non-Codex variant for \(agentKind.rawValue) (role=\(taskLabel?.rawValue ?? "nil")) should keep provider-native set_status wording"
				)
			}
		}
	}

	/// Verify Gemini variants no longer advertise removed tools but still advertise set_status.
	func testGeminiVariantsAdvertiseSetStatusButNotRemovedReasoningTools() {
		for taskLabel in AgentModelCatalog.TaskLabelKind.allCases + [nil] as [AgentModelCatalog.TaskLabelKind?] {
			let prompt = SystemPromptService.agentModePrompt(
				agentKind: .antigravity,
				taskLabelKind: taskLabel
			)

			XCTAssertTrue(
				prompt.contains("set_status"),
				"Gemini variant (role=\(taskLabel?.rawValue ?? "nil")) should mention set_status"
			)
			XCTAssertFalse(
				prompt.contains("wait_for_next_user_instruction"),
				"Gemini variant (role=\(taskLabel?.rawValue ?? "nil")) should not mention wait_for_next_user_instruction"
			)
			XCTAssertFalse(
				prompt.contains("share_thoughts"),
				"Gemini variant (role=\(taskLabel?.rawValue ?? "nil")) should not mention share_thoughts"
			)
		}
	}
}
