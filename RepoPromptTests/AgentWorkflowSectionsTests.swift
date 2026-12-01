import XCTest
@testable import RepoPrompt

final class AgentWorkflowSectionsTests: XCTestCase {
	func testBuiltInSectionsRespectHiddenIDsAndPreserveWorkflowOrder() {
		let sections = AgentWorkflow.builtInSections(hiddenBuiltInIDs: [
			AgentWorkflow.oracleExport.rawValue,
			AgentWorkflow.review.rawValue
		])

		XCTAssertEqual(
			sections.visibleBuiltIns.compactMap(\.builtInWorkflow),
			[.orchestrate, .deepPlan, .optimize, .build, .refactor, .investigate]
		)
		XCTAssertEqual(
			sections.hiddenBuiltIns.compactMap(\.builtInWorkflow),
			[.review, .oracleExport]
		)
	}

	func testBuiltInSectionsIgnoreUnknownHiddenIDs() {
		let sections = AgentWorkflow.builtInSections(hiddenBuiltInIDs: ["not-a-workflow"])

		XCTAssertEqual(
			sections.visibleBuiltIns.compactMap(\.builtInWorkflow),
			AgentWorkflow.displayOrder
		)
		XCTAssertTrue(sections.hiddenBuiltIns.isEmpty)
	}

	@MainActor
	func testAgentRunStartDefaultsToPairWhenModelIDIsOmitted() {
		XCTAssertEqual(AgentRunMCPToolService.defaultTaskLabelForStart(resolvedTabID: nil), .pair)
	}

	@MainActor
	func testAgentRunStartDefaultsToPairWhenWorkflowIsProvidedAndModelIDIsOmitted() {
		XCTAssertEqual(
			AgentRunMCPToolService.defaultTaskLabelForStart(
				resolvedTabID: nil,
				workflow: AgentWorkflow.oracleExport.definition
			),
			.pair
		)
	}

	@MainActor
	func testAgentRunStartKeepsExplicitTargetTabSelectionWhenModelIDIsOmitted() {
		XCTAssertNil(AgentRunMCPToolService.defaultTaskLabelForStart(resolvedTabID: UUID()))
	}

	func testBuiltInWorkflowCleanupGuidanceDefaultsEnabled() {
		let wrapped = AgentWorkflow.orchestrate.definition.wrapUserText("Do the thing")

		XCTAssertTrue(wrapped.contains("Do the thing"))
		XCTAssertTrue(wrapped.contains("### Housekeeping"))
		XCTAssertTrue(wrapped.contains("cleanup_sessions"))
		XCTAssertTrue(wrapped.contains("Dismiss a completed session"))
	}

	func testBuiltInWorkflowCleanupGuidanceCanBeDisabled() {
		let wrapped = AgentWorkflow.orchestrate.definition.wrapUserText(
			"Do the thing",
			includeBuiltInSessionCleanupGuidance: false
		)

		XCTAssertTrue(wrapped.contains("Do the thing"))
		XCTAssertFalse(wrapped.contains("cleanup_sessions"))
		XCTAssertFalse(wrapped.contains("Dismiss a completed session"))
		XCTAssertFalse(wrapped.contains("### Housekeeping"))
	}

	func testInvestigationAndRefactorCleanupGuidanceCanBeDisabled() {
		let investigate = AgentWorkflow.investigate.definition.wrapUserText(
			"Trace a bug",
			includeBuiltInSessionCleanupGuidance: false
		)
		let refactor = AgentWorkflow.refactor.definition.wrapUserText(
			"Clean up duplication",
			includeBuiltInSessionCleanupGuidance: false
		)

		XCTAssertFalse(investigate.contains("cleanup_sessions"))
		XCTAssertFalse(investigate.contains("#### Housekeeping"))
		XCTAssertFalse(refactor.contains("cleanup_sessions"))
		XCTAssertFalse(refactor.contains("### Housekeeping"))
	}

	func testCustomWorkflowIgnoresBuiltInCleanupGuidanceFlag() {
		let custom = AgentWorkflowDefinition(
			customID: UUID(),
			displayName: "Custom Cleanup Workflow",
			template: "Custom header\ncleanup_sessions sentinel\nTask: $ARGUMENTS"
		)

		let wrapped = custom.wrapUserText(
			"Do custom work",
			includeBuiltInSessionCleanupGuidance: false
		)

		XCTAssertTrue(wrapped.contains("cleanup_sessions sentinel"))
		XCTAssertTrue(wrapped.contains("Do custom work"))
	}
}
