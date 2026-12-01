import Foundation

/// Where Auto Run delivers the instructions; chat and agent exclude each other.
enum AutoRunDestination: String {
	case none
	case chat
	case agent

	/// Checking a destination selects it and unchecking the selected one clears it, so only one is ever on.
	func toggling(_ destination: AutoRunDestination) -> AutoRunDestination {
		self == destination ? .none : destination
	}
}

/// The steps Auto Run performs, in their fixed order.
struct AutoRunSettings: Equatable {
	var gatherContext: Bool
	var generatePlan: Bool
	var destination: AutoRunDestination
	var switchView: Bool
	var sendMessage: Bool

	var hasSteps: Bool { gatherContext || generatePlan || destination != .none }
}
