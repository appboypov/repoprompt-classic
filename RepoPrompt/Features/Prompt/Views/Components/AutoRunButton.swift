import SwiftUI

/// Runs the Auto Run steps on click; a right-click menu turns each step on or off.
struct AutoRunButton: View {
	@ObservedObject var discoverAgentViewModel: DiscoverAgentViewModel
	let isRunning: Bool
	let onRun: (AutoRunSettings) -> Void

	@AppStorage("autoRunGatherContext") private var gatherContext = true
	@AppStorage("autoRunDestination") private var destinationRaw = AutoRunDestination.chat.rawValue
	@AppStorage("autoRunSwitchView") private var switchView = true
	@AppStorage("autoRunSendMessage") private var sendMessage = true
	@ObservedObject private var fontScale = FontScaleManager.shared

	private var destination: AutoRunDestination {
		AutoRunDestination(rawValue: destinationRaw) ?? .chat
	}

	private var settings: AutoRunSettings {
		AutoRunSettings(
			gatherContext: gatherContext,
			generatePlan: discoverAgentViewModel.autoGeneratePlan,
			destination: destination,
			switchView: switchView,
			sendMessage: sendMessage
		)
	}

	private var isDiscoveryRunning: Bool {
		guard let tabID = discoverAgentViewModel.currentTabID else { return false }
		return discoverAgentViewModel.tabsWithActiveDiscoverRun.contains(tabID)
	}

	var body: some View {
		Button {
			onRun(settings)
		} label: {
			HStack(spacing: 6) {
				if isRunning {
					ProgressView()
						.controlSize(.small)
				} else {
					Image(systemName: "play.circle")
				}
				Text("Auto Run")
			}
			.font(fontScale.preset.standardFont)
		}
		.buttonStyle(CustomButtonStyle())
		// Only a running Auto Run disables the button, so the right-click menu stays reachable when every step is off.
		.disabled(isRunning)
		.hoverTooltip("Run the checked steps in order\nRight-click to choose the steps")
		.contextMenu {
			Toggle("Gather Context", isOn: $gatherContext)
			Toggle("Generate Plan", isOn: $discoverAgentViewModel.autoGeneratePlan)
				.disabled(isDiscoveryRunning)
			Divider()
			Toggle("Send to Chat", isOn: destinationBinding(.chat))
			Toggle("Send to Agent", isOn: destinationBinding(.agent))
			Divider()
			Toggle(destination == .agent ? "Switch to Agent" : "Switch to Chat", isOn: $switchView)
				.disabled(destination == .none)
			Toggle("Send Message Automatically", isOn: $sendMessage)
				.disabled(destination == .none)
		}
	}

	private func destinationBinding(_ target: AutoRunDestination) -> Binding<Bool> {
		Binding(
			get: { destination == target },
			set: { _ in destinationRaw = destination.toggling(target).rawValue }
		)
	}
}
