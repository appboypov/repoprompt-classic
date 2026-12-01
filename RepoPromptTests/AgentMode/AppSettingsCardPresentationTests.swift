import XCTest
@testable import RepoPrompt

final class AppSettingsCardPresentationTests: XCTestCase {
	func testSetChangedButUnappliedUsesWarningPresentation() {
		let args = #"{"op":"set","key":"models.custom_planning_prompt","value":"new"}"#
		let result = #"{"op":"set","status":"ok","key":"models.custom_planning_prompt","old_value":"old","new_value":"new","changed":true,"applied":false}"#

		let presentation = AppSettingsCardPresentationBuilder.build(argsJSON: args, resultJSON: result, toolIsError: false)

		XCTAssertEqual(presentation.subtitle, "set • models.custom_planning_prompt • changed • not applied")
		XCTAssertEqual(presentation.detailText, "\"old\" → \"new\" • change not applied")
		XCTAssertEqual(presentation.status, .warning)
	}

	func testErrorSubtitlePrefixesAttemptedOperationForMinimalEnvelope() {
		let args = #"{"op":"set","key":"ui.appearance_mode"}"#
		let result = #"{"error":"Invalid value."}"#

		let presentation = AppSettingsCardPresentationBuilder.build(argsJSON: args, resultJSON: result, toolIsError: true)

		XCTAssertEqual(presentation.subtitle, "set • ui.appearance_mode")
		XCTAssertEqual(presentation.detailText, "Invalid value.")
		XCTAssertEqual(presentation.status, .failure)
	}
}
