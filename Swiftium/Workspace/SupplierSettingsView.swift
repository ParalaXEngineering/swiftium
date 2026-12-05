import SwiftUI
import SwiftiumEditor
import SwiftiumSession

/// Settings > Suppliers: DigiKey and Mouser API credentials (Keychain). Stored secrets are never shown back. Q11 and Component AI (D4): the on-device model
/// toggle (mapping suggestions; add-component U5: table, series description, Describe it) (on by default; disabled with the reason where the model cannot run, `SupplierModelSuggestions.unavailable`).
struct SupplierSettingsView: View {
    var store: any SupplierCredentialStore = KeychainSupplierCredentialStore()
    @AppStorage(SupplierModelSuggestions.key, store: EditorSettings.store) private var modelSuggestions = true
    var body: some View {
        Form {
            SupplierSection(provider: .digikey, title: "DigiKey", store: store)
            SupplierSection(provider: .mouser, title: "Mouser", store: store)
            Section("On-device model") {
                let unavailable = SupplierModelSuggestions.unavailable
                Toggle("Use the on-device model for mapping suggestions", isOn: unavailable == nil ? $modelSuggestions : .constant(false))
                    .disabled(unavailable != nil).accessibilityIdentifier("settings-supplier-model-suggestions")
                Text(unavailable ?? "Column names, values and supplier field names go to Apple's on-device model, which suggests mappings and flags values that may be the same fact or wrong. When adding components it also proposes the table, the series description and the values of Describe it. It never writes anything; nothing leaves this device.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {} footer: { Text("Requests send only the part number or keyword you type. Keys are stored in the Keychain.") }
        }
        .formStyle(.grouped)
    }
}

private struct SupplierSection: View {
    let provider: SupplierProvider
    let title: String
    let store: any SupplierCredentialStore
    @State private var clientID = ""
    @State private var secret = ""
    @State private var saved = false
    @State private var message: String?
    @State private var testing = false

    private var isDigiKey: Bool { provider == .digikey }
    private var typed: SupplierCredential? {
        let id = clientID.trimmingCharacters(in: .whitespaces), s = secret.trimmingCharacters(in: .whitespaces)
        if isDigiKey { return id.isEmpty || s.isEmpty ? nil : .digikey(clientID: id, clientSecret: s) }
        return s.isEmpty ? nil : .mouser(apiKey: s)
    }

    var body: some View {
        Section(title) {
            if isDigiKey { TextField("Client ID", text: $clientID).accessibilityLabel("\(title) client ID").autocorrectionDisabled() }
            SecureField(isDigiKey ? "Client Secret" : "API Key", text: $secret, prompt: Text(saved ? "Saved (hidden)" : ""))
                .accessibilityLabel("\(title) \(isDigiKey ? "client secret" : "API key")")
            LabeledContent("Status") {
                HStack {
                    if testing { ProgressView().controlSize(.small) }
                    Text(message ?? (saved ? "Saved" : "Not set")).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Save") { save() }.disabled(typed == nil || testing).accessibilityLabel("Save \(title) credentials")
                Button("Test") { test() }.disabled(!saved || testing).accessibilityLabel("Test \(title) credentials")
                Button("Delete", role: .destructive) { delete() }.disabled(!saved || testing).accessibilityLabel("Delete \(title) credentials")
            }
        }
        .task { load() }
    }

    private func load() {
        do {
            let c = try store.credential(for: provider)
            saved = c != nil
            if case .digikey(let id, _)? = c { clientID = id }
        } catch { message = String(describing: error) }
    }

    private func save() {
        guard let typed else { return }
        do { try store.save(typed); saved = true; secret = ""; message = nil } catch { message = String(describing: error) }
    }

    private func delete() {
        do { try store.delete(provider); saved = false; secret = ""; clientID = ""; message = nil } catch { message = String(describing: error) }
    }

    private func test() {
        let credential: SupplierCredential
        do { guard let c = try store.credential(for: provider) else { saved = false; message = nil; return }; credential = c } catch { message = String(describing: error); return }
        testing = true; message = nil
        Task {
            let result: String
            do { _ = try await makeSupplierClient(credential).search(keyword: "resistor", limit: 1); result = "OK" } catch { result = String(describing: error) }
            message = result; testing = false
        }
    }
}
