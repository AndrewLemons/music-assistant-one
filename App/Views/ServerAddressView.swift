import MusicAssistantCore
import SwiftUI

/// Changes where the server is found without signing out.
struct ServerAddressView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var awayAddress = ""
    @State private var checking = false
    @State private var problem: Problem?
    @State private var signInAddress: SignInAddress?
    @FocusState private var focused: Field?
    private enum Field { case address, away }

    private enum Problem {
        case message(String)
        /// Nothing answered; the person can still save it.
        case unreachable(String)
        case different(address: String, name: String)
    }

    private struct SignInAddress: Identifiable {
        let id: String
    }

    private var changed: Bool {
        address != model.saved?.address.baseURL.absoluteString ||
            awayAddress != model.saved?.awayAddress?.baseURL.absoluteString ?? ""
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    field("Server Address", text: $address, prompt: "music.example.com or 192.168.1.10")
                        .focused($focused, equals: .address)
                        .accessibilityIdentifier("editServerAddress")
                    DiscoveredServers(selection: $address)
                } header: {
                    Text("Address")
                } footer: {
                    Text("You stay signed in, and your downloads stay on this device.")
                }
                Section {
                    field("Away Address", text: $awayAddress, prompt: "Optional")
                        .focused($focused, equals: .away)
                        .accessibilityIdentifier("editAwayAddress")
                } header: {
                    Text("Away from Home")
                } footer: {
                    Text(
                        "Used when the first address can’t be reached, such as a public or VPN address for the same server."
                    )
                }
                if let problem {
                    Section { description(of: problem) }
                }
            }
            .formStyle(.grouped)
            .disabled(checking)
            .navigationTitle("Server Address")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if checking {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Save", systemImage: "checkmark") { save() }
                                .disabled(!changed || address.trimmingCharacters(in: .whitespaces).isEmpty)
                                .accessibilityIdentifier("saveServerAddress")
                        }
                    }
                }
        }
        #if os(macOS)
        .frame(width: 460, height: 440)
        #endif
        .onChange(of: address) { problem = nil }
        .onChange(of: awayAddress) { problem = nil }
        .task {
            address = model.saved?.address.baseURL.absoluteString ?? ""
            awayAddress = model.saved?.awayAddress?.baseURL.absoluteString ?? ""
            model.discovery.start()
        }
        .onDisappear { model.discovery.stop() }
        .sheet(item: $signInAddress, onDismiss: {
            // Signing in to the other server replaces this one, so there is nothing left to edit.
            if model.saved?.address.baseURL.absoluteString != nil, !changed {
                dismiss()
            }
        }) { SignInSheet(suggestedAddress: $0.id) }
    }

    private func field(_ title: String, text: Binding<String>, prompt: String) -> some View {
        TextField(title, text: text, prompt: Text(prompt))
            .textContentType(.URL)
            .submitLabel(.done)
            .onSubmit {
                if changed {
                    save()
                }
            }
        #if os(iOS)
            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            .labelsHidden()
        #endif
    }

    @ViewBuilder private func description(of problem: Problem) -> some View {
        switch problem {
        case let .message(text):
            Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case let .unreachable(text):
            Label(text, systemImage: "wifi.exclamationmark").foregroundStyle(.secondary)
            Button("Save Anyway") { save(verifying: false) }
                .accessibilityIdentifier("saveAnyway")
        case let .different(address, name):
            Label(
                "\(address) is a different server, \(name).",
                systemImage: "server.rack"
            )
            .foregroundStyle(.secondary)
            Button("Sign In to \(name)…") { signInAddress = SignInAddress(id: address) }
        }
    }

    private func save(verifying: Bool = true) {
        focused = nil
        problem = nil
        checking = true
        Task {
            defer { checking = false }
            do {
                let away = awayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let main = try await verified(address, when: verifying) else { return }
                var second: ServerAddress?
                if !away.isEmpty {
                    guard let checked = try await verified(away, when: verifying) else { return }
                    second = checked
                }
                try model.updateAddresses(main, away: second)
                dismiss()
            } catch { problem = .message(error.localizedDescription) }
        }
    }

    /// The address to save, or nil after explaining why it needs attention. Unchanged addresses
    /// aren't checked again: the other one is often edited because this one can't be reached.
    private func verified(_ input: String, when verifying: Bool) async throws -> ServerAddress? {
        let typed = try ServerAddress(input)
        guard verifying, model.saved?.addresses.contains(typed) != true else { return typed }
        switch try await model.checkAddress(input) {
        case let .verified(address):
            return address
        case let .unreachable(address, reason):
            problem =
                .unreachable(
                    "\(address.baseURL.absoluteString) didn’t answer. \(reason) You can still save it, such as for a VPN that isn’t connected now."
                )
        case let .different(address, name):
            problem = .different(address: address.baseURL.absoluteString, name: name)
        }
        return nil
    }
}
