import MusicAssistantCore
import SwiftUI

/// Connects to a server, or signs in again when the server no longer accepts the saved sign-in.
struct OnboardingView: View {
    var isReturning = false
    /// Another server's address, chosen elsewhere.
    var suggestedAddress: String?
    @Environment(AppModel.self) private var model
    @Environment(\.accent) private var accent
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var token = ""
    @State private var useToken = false
    @State private var error: String?
    @State private var submitting = false
    @FocusState private var focusedField: Field?
    private enum Field: Hashable { case address, username, password, token }

    private var canConnect: Bool {
        !submitting && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (useToken ? !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty :
                !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty)
    }

    var body: some View {
        Form {
            Section { header }
                .listRowBackground(Color.clear)
                .listRowInsets(.init())
            Section {
                TextField("Server Address", text: $address, prompt: Text("music.example.com or 192.168.1.10"))
                    .textContentType(.URL)
                    .focused($focusedField, equals: .address)
                    .accessibilityIdentifier("serverAddress")
                    .submitLabel(.next)
                    .onSubmit { focusedField = useToken ? .token : .username }
                #if os(iOS)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
                DiscoveredServers(selection: $address) {
                    focusedField = useToken ? .token : .username
                }
            } header: {
                Text("Server")
            } footer: {
                if let message = model.discovery.message {
                    Text(message)
                }
            }

            Section {
                Picker("Sign In With", selection: $useToken) {
                    Text("Account").tag(false)
                    Text("Access Token").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if useToken {
                    SecureField("Access Token", text: $token, prompt: Text("Paste token"))
                        .focused($focusedField, equals: .token)
                        .accessibilityIdentifier("accessToken")
                        .submitLabel(.go)
                        .onSubmit(connect)
                } else {
                    TextField("Username", text: $username, prompt: Text("Username"))
                        .textContentType(.username)
                        .focused($focusedField, equals: .username)
                        .accessibilityIdentifier("username")
                        .submitLabel(.next)
                        .onSubmit { focusedField = .password }
                    #if os(iOS)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    #endif
                    SecureField("Password", text: $password, prompt: Text("Password"))
                        .textContentType(.password)
                        .focused($focusedField, equals: .password)
                        .accessibilityIdentifier("password")
                        .submitLabel(.go)
                        .onSubmit(connect)
                }
            } header: {
                Text("Sign In")
            } footer: {
                Text(
                    useToken
                        ? "Create a long-lived token in Music Assistant under Settings → Profile."
                        : "Your password isn’t stored. The app keeps an access token in Keychain and renews it, so you stay signed in."
                )
            }

            Section {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .listRowBackground(Color.clear)
                }
                Button(action: connect) {
                    HStack(spacing: 8) {
                        if submitting {
                            ProgressView().controlSize(.small)
                        }
                        Text(submitting ? "Connecting…" : isReturning ? "Sign In" : "Connect")
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(accent.onTint)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(!canConnect)
                .accessibilityIdentifier("connectButton")
                .keyboardShortcut(.defaultAction)
                .listRowBackground(Color.clear)
                .listRowInsets(.init())
            } footer: {
                Link("Privacy Policy", destination: AppLinks.privacy)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
            }
        }
        .formStyle(.grouped)
        .disabled(submitting)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
        .scrollDismissesKeyboard(.interactively)
        .task {
            if address.isEmpty {
                address = suggestedAddress ?? model.server?.baseURL.absoluteString ?? ""
                username = suggestedAddress == nil ? model.saved?.username ?? "" : ""
                // The app only keeps a pasted token's server, so offer a token again.
                useToken = isReturning && suggestedAddress == nil && model.saved?.ownsToken == false
                if isReturning {
                    focusedField = useToken ? .token : username.isEmpty ? .username : .password
                }
            }
            model.discovery.start()
        }
        .onChange(of: useToken) { _, _ in
            error = nil
            if focusedField != nil, focusedField != .address {
                focusedField = useToken ? .token : .username
            }
        }
        .onDisappear { model.discovery.stop() }
        .disabled(model.connection == .connecting && !submitting && !isReturning)
    }

    private var header: some View {
        VStack(spacing: 12) {
            AppGlyph(size: 72)
            Text(isReturning ? "Sign In Again" : "Music Assistant One")
                .font(.title.bold())
            Text(
                isReturning
                    ? "Your server needs you to sign in. Your queue, downloads, and settings stay on this device."
                    : "Connect to your Music Assistant server."
            )
            .font(.body)
            .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
        .padding(.bottom, 8)
    }

    private func connect() {
        guard canConnect else { return }
        focusedField = nil
        submitting = true; error = nil
        Task {
            do {
                try await model.signIn(
                    address: address,
                    username: username,
                    password: password,
                    accessToken: useToken ? token : ""
                )
                password = ""; token = ""
            } catch { self.error = error.localizedDescription }
            submitting = false
        }
    }
}

/// Servers found on this network. Choosing one fills in its address.
struct DiscoveredServers: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: String
    var onSelect: () -> Void = {}

    var body: some View {
        ForEach(model.discovery.servers) { server in
            Button {
                selection = server.address
                onSelect()
            } label: {
                LabeledContent {
                    if selection == server.address {
                        Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                    }
                } label: {
                    Label {
                        Text(server.name)
                        Text(server.address)
                    } icon: {
                        Image(systemName: "server.rack").foregroundStyle(.tint)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == server.address ? .isSelected : [])
        }
    }
}

/// Signing in again, over whatever the person was doing.
struct SignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    var suggestedAddress: String?

    var body: some View {
        NavigationStack {
            OnboardingView(isReturning: true, suggestedAddress: suggestedAddress)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Not Now", systemImage: "xmark") { dismiss() }
                            .accessibilityIdentifier("dismissSignIn")
                    }
                }
        }
        #if os(macOS)
        .frame(width: 480, height: 620)
        #endif
    }
}
