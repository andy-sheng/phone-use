import PhoneUseKit
import SwiftUI

struct SimulatorActionsSection: View {
    let device: DeviceSummary

    @State private var url = ""
    @State private var bundleID = ""
    @State private var payload = """
    {
      "aps": {
        "alert": "测试通知"
      }
    }
    """
    @State private var operation: Task<Void, Never>?
    @State private var feedback: String?
    @State private var failed = false

    var body: some View {
        Section(device.isAndroid ? L("Developer Tools") : L("Simulator Tools")) {
            LabeledContent(L("Screenshot status bar")) {
                HStack {
                    Button(L("Set to 9:41")) {
                        run(.screenshotStatusBar, success: device.isAndroid ? L("Demo mode is on: 9:41, full battery and full signal") : L("The 9:41 screenshot status bar is applied"))
                    }
                    Button(L("Restore Default")) {
                        run(.clearStatusBar, success: L("Status bar overrides are cleared"))
                    }
                    .help(device.isAndroid ? L("Leave the system UI demo mode") : L("Clear every status bar override of this simulator"))
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Label(L("Open Deep Link"), systemImage: "link")
                HStack {
                    TextField(L("Link"), text: $url, prompt: Text(verbatim: "myapp://path"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(openLink)
                    Button(L("Open"), action: openLink)
                        .disabled(trimmedURL.isEmpty)
                }
            }

            if !device.isAndroid {
                DisclosureGroup(L("Simulate Push Notification")) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Bundle ID", text: $bundleID, prompt: Text(verbatim: "com.example.app"))
                            .textFieldStyle(.roundedBorder)
                        Text(L("APNs JSON")).font(.caption)
                        TextEditor(text: $payload)
                            .font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled()
                            .accessibilityLabel(L("APNs JSON"))
                            .frame(height: 96)
                            .border(.secondary.opacity(0.25))
                        Button(L("Send Notification")) {
                            run(.push(bundleID: bundleID.trimmingCharacters(in: .whitespacesAndNewlines),
                                      payload: payload), success: L("The push was sent to the simulator"))
                        }
                        .disabled(bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.vertical, 4)
                }
            }

            if operation != nil {
                ProgressView().controlSize(.small)
            } else if let feedback {
                Label(feedback, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(failed ? Color.orange : .secondary)
                    .textSelection(.enabled)
            }
        }
        .disabled(operation != nil)
        .onDisappear { operation?.cancel() }
    }

    private var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func openLink() {
        guard !trimmedURL.isEmpty else { return }
        run(.openURL(trimmedURL), success: device.isAndroid ? L("The link was sent. If the device asks which app should open it, choose one on the device.")
            : L("The link was sent. If the simulator asks whether to open it, confirm in the simulator."))
    }

    private func run(_ action: SimulatorDeveloperAction, success: String) {
        guard operation == nil else { return }
        feedback = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                try await action.run(on: device)
                guard !Task.isCancelled else { return }
                failed = false
                feedback = success
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                feedback = String(describing: error)
            }
        }
    }
}
