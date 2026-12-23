import PhoneUseKit
import SwiftUI

struct AppInstallationRequest: Identifiable {
    let id = UUID()
    let device: DeviceSummary
    let file: URL?
}

struct AppInstallationSheet: View {
    let request: AppInstallationRequest
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var download: URL?
    @State private var installing = false
    @State private var result: String?

    private var source: URL? { request.file ?? download }
    private var enteredURL: URL? {
        try? AppPackageDownload.url(link.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Install on \(request.device.name)")).font(.headline)
            if let source {
                Text(source.lastPathComponent.isEmpty ? (source.host ?? "") : source.lastPathComponent).lineLimit(2)
                if let result {
                    Text(result).textSelection(.enabled)
                } else {
                    ProgressView(installing || source.isFileURL ? L("Installing…") : L("Downloading package…")).controlSize(.small)
                }
            } else {
                Text(request.device.isSimulator ? L("Download a ZIP file that contains one simulator .app.") : L("Enter a direct download link to an .\(request.device.appPackageExtension) package."))
                TextField(L("http:// or https://"), text: $link)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { download = enteredURL }
            }
            HStack {
                Spacer()
                if result != nil {
                    Button(L("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
                } else if !installing && request.file == nil {
                    Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                    if download == nil {
                        Button(L("Download and Install")) { download = enteredURL }
                            .keyboardShortcut(.defaultAction).disabled(enteredURL == nil)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .interactiveDismissDisabled((installing || request.file != nil) && result == nil)
        .task(id: source) {
            guard let source else { return }
            do {
                try await DeviceHub.shared.installApp(from: source, on: request.device) {
                    await MainActor.run { installing = true }
                }
                result = L("Installed")
            } catch {
                if !Task.isCancelled { result = L("Installation failed: \(String(describing: error))") }
            }
        }
    }
}
