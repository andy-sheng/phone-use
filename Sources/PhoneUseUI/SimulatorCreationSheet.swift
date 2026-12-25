import PhoneUseKit
import SwiftUI

struct SimulatorCreationSheet: View {
    enum Family: String, CaseIterable, Identifiable {
        case iPhone, iPad, android = "Android"
        var id: Self { self }
        var icon: String {
            switch self {
            case .iPhone: "iphone"
            case .iPad: "ipad"
            case .android: "candybarphone"
            }
        }
    }

    let family: Family
    let created: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var runtimes: [SimulatorLifecycle.Runtime] = []
    @State private var runtimeID = ""
    @State private var modelID = ""
    @State private var name = ""
    @State private var loading = true
    @State private var creating = false
    @State private var error: String?

    private var models: [SimulatorLifecycle.Runtime.Model] {
        runtimes.first { $0.id == runtimeID }?.supportedDeviceTypes.filter { $0.productFamily == family.rawValue } ?? []
    }

    /// The name an unnamed simulator gets.
    private var defaultName: String {
        guard let model = models.first(where: { $0.id == modelID }) else { return "" }
        return family == .android ? AndroidEmulatorLifecycle.defaultName(model: model, runtime: runtimeID) : model.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Create \(family.rawValue) Simulator")).font(.headline)
            if loading {
                ProgressView(L("Reading simulator models and system versions…"))
            } else if runtimes.isEmpty, family == .android {
                if error == nil {
                    Text(L("No Android system image for this Mac is installed. In Android Studio, open SDK Manager, turn on Show Package Details and install an ARM 64 v8a system image."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if runtimes.isEmpty {
                Text(L("No simulator runtime is available for \(family.rawValue).")).foregroundStyle(.secondary)
                Link(L("Add Platform in Xcode…"), destination: URL(string: "xcode://settings/components/addSimulator")!)
            } else {
                Form {
                    TextField(L("Name"), text: $name, prompt: Text(defaultName))
                    Picker(L("System version"), selection: $runtimeID) {
                        ForEach(runtimes) { Text($0.name).tag($0.id) }
                    }
                    Picker(L("Model"), selection: $modelID) {
                        ForEach(models) { Text($0.name).tag($0.id) }
                    }
                }
                .disabled(creating)
                .onChange(of: runtimeID) { _, _ in
                    if !models.contains(where: { $0.id == modelID }) { modelID = models.first?.id ?? "" }
                }
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if !loading && runtimes.isEmpty {
                    Button(L("Reload")) { Task { await load() } }
                }
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(creating)
                Button(creating ? L("Creating…") : L("Create")) { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(loading || creating || !models.contains { $0.id == modelID })
            }
        }
        .padding(22)
        .frame(width: 420)
        .interactiveDismissDisabled(creating)
        .task { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let options = try await family == .android ? AndroidEmulatorLifecycle.creationOptions() : SimulatorLifecycle.creationOptions()
            runtimes = options.filter { runtime in
                runtime.supportedDeviceTypes.contains { $0.productFamily == family.rawValue }
            }
            runtimeID = runtimes.first?.id ?? ""
            modelID = models.first?.id ?? ""
        } catch {
            self.error = String(describing: error)
        }
    }

    private func create() {
        guard !creating else { return }
        creating = true
        error = nil
        Task {
            defer { creating = false }
            do {
                let id = try await SimulatorCreation.create(name: name, deviceType: modelID, runtime: runtimeID)
                created(id)
                dismiss()
            } catch {
                self.error = String(describing: error)
            }
        }
    }
}
