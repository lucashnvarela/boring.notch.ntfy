import Defaults
import SwiftUI

private struct NtfyTopicPreferencesMenu: View {
    let account: String
    let topic: String
    let labelColor: Color
    @Default(.ntfyTopicPreferences) private var preferences

    private var settings: Binding<NtfyTopicPreferences> {
        let key = NtfyTopicPreferences.key(account: account, topic: topic)
        return Binding(
            get: { preferences[key] ?? NtfyTopicPreferences() },
            set: { preferences[key] = $0 }
        )
    }

    var body: some View {
        Menu {
            Toggle("Mute notifications", isOn: settings.muted)
            Toggle("Play sound", isOn: settings.sound)
                .disabled(settings.wrappedValue.muted)
            Picker("Minimum priority", selection: settings.minimumPriority) {
                ForEach(NtfyMessagePriority.allCases) { priority in
                    Text(LocalizedStringKey(priority.label.capitalized)).tag(priority)
                }
            }
            .disabled(settings.wrappedValue.muted)
        } label: {
            NtfyTopicMenuIcon(color: labelColor)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Topic notification preferences")
    }
}

private struct NtfyFailureStatus: View {
    let title: LocalizedStringKey
    let icon: String
    let reason: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(title)
        }
        .foregroundStyle(.red)
        .contentShape(Rectangle())
        .help(reason)
    }
}

struct NtfySettingsView: View {
    @ObservedObject private var viewModel = NtfyStateViewModel.shared
    @ObservedObject private var manager = NtfyManager.shared
    @ObservedObject private var readSync = NtfyManager.shared.readSync
    @ObservedObject private var history = NtfyHistory.shared
    @Default(.boringNtfy) private var boringNtfy
    @Default(.ntfyPreviewSeconds) private var previewSeconds
    @Default(.ntfyEnableSneakPeek) private var ntfyEnableSneakPeek
    @Default(.ntfyServerURL) private var serverURL
    @State private var configuring = false

    var body: some View {
        Form {
            Section("General") {
                Toggle("Enable ntfy", isOn: $boringNtfy)
                if boringNtfy {
                    NtfyServerStatusView(server: serverURL, configuring: $configuring)
                }
            }

            Section("Notifications") {
                Toggle("Show sneak peek on new messages", isOn: $ntfyEnableSneakPeek)
                Stepper(value: $previewSeconds, in: 1...15) {
                    HStack {
                        Text("Sneak peek duration")
                        Spacer()
                        Text("\(Double(previewSeconds), specifier: "%.0f") seconds")
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!ntfyEnableSneakPeek)
            }

            if boringNtfy {
                Section {
                    if !viewModel.topics.isEmpty {
                        topicTable
                    } else {
                        emptyTopics
                    }
                    if let reason = manager.refreshFailure {
                        Text("Topic refresh failed: \(reason)")
                            .foregroundStyle(.orange)
                    }
                    if let account = manager.accountKey, let reason = history.errors[account] {
                        Text("Local message history unavailable: \(reason)")
                            .foregroundStyle(.orange)
                    }
                } header: {
                    HStack {
                        Text("Topics")
                        Spacer()
                        Button(action: manager.refreshTopics) {
                            Label("Refresh topics", systemImage: "arrow.clockwise")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                        .help("Refresh topics")
                        .disabled(serverURL.isEmpty || manager.isOffline || manager.isRefreshing)
                    }
                }
            }
        }
        .navigationTitle("Ntfy")
        .sheet(isPresented: $configuring) {
            NtfyServerConfigurationSheet()
        }
    }

    private var emptyTopics: some View {
        VStack(spacing: 3) {
            if manager.isRefreshing {
                ProgressView().controlSize(.small)
            } else {
                Text("No topics yet").font(.subheadline)
                Text("You may not have access to any topic")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal)
        .frame(maxWidth: .infinity, minHeight: 112)
    }

    private var topicTable: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Text("Name")
                Text("Status")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(viewModel.topics) { topic in
                let labelColor = Color(nsColor: topic.isDisabled ? .tertiaryLabelColor : .labelColor)
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    Text(topic.displayName ?? topic.name)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(labelColor)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        switch topic.connectionState {
                        case .connected:
                            Image(systemName: "wifi")
                                .imageScale(.small)
                                .foregroundStyle(.green)
                            Text("Connected")
                                .foregroundStyle(.green)
                        case .connecting:
                            ProgressView()
                                .controlSize(.small)
                        case .failed(let error):
                            NtfyFailureStatus(title: "Failed", icon: "wifi.exclamationmark", reason: error)
                                .imageScale(.small)
                        case .disconnected:
                            Image(systemName: "wifi.slash")
                                .imageScale(.small)
                                .foregroundStyle(.tertiary)
                            Text("Disconnected")
                                .foregroundStyle(.tertiary)
                        case .disabled:
                            Text("-")
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(minWidth: 110, alignment: .leading)
                    .font(.callout)
                    HStack(spacing: 8) {
                        if let account = manager.accountKey {
                            NtfyTopicPreferencesMenu(account: account, topic: topic.id, labelColor: labelColor)
                        }
                        Toggle("", isOn: Binding(
                            get: { !topic.isDisabled },
                            set: { manager.toggleConnection($0, for: topic.id) }
                        ))
                        .labelsHidden()
                        .disabled(topic.isDisabled && !boringNtfy)
                    }
                    .gridColumnAlignment(.trailing)
                }
                .padding(.vertical, 4)
                if let reason = readSync.failures[topic.id] {
                    Text("Read sync failed: \(reason)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .gridCellUnsizedAxes(.horizontal)
                }
                if topic.isConnected, let failure = manager.historyFailures[topic.id] {
                    Text("History sync failed: \(failure.reason)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .gridCellUnsizedAxes(.horizontal)
                }
            }
        }
    }
}

private struct NtfyServerStatusView: View {
    let server: String
    @Binding var configuring: Bool
    @ObservedObject private var manager = NtfyManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent("Server") {
                Text(verbatim: server.isEmpty ? "—" : server)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack {
                status
                    .font(.callout)
                    .imageScale(.medium)
                Spacer()
                Button {
                    configuring = true
                } label: {
                    Label("Configure server", systemImage: "gearshape")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .tint(.accentColor)
                .help("Configure server")
            }
        }
    }

    @ViewBuilder private var status: some View {
        if server.isEmpty {
            statusRow("Not configured", icon: "gearshape", detail: Text("Configure a server to get started"))
        } else if manager.isOffline {
            statusRow("Offline", icon: "wifi.slash", detail: Text("Waiting for an internet connection"))
        } else if manager.isRefreshing && manager.authState == nil {
            statusRow("Connecting")
        } else {
            switch manager.authState {
            case .authenticated(let username):
                if manager.isRefreshing {
                    statusRow("Refreshing topics")
                } else {
                    let detail = username.map { Text("Signed in as \($0)") } ?? Text("Using anonymous access")
                    statusRow("Connected", icon: "wifi", color: .green, detail: detail)
                }
            case .unauthorized:
                statusRow("Unauthorized", icon: "wifi.exclamationmark", color: .red,
                          detail: Text("Check your credentials and permissions"))
            case .failed(let reason):
                let detail = reason.hasSuffix(".") ? String(reason.dropLast()) : reason
                statusRow("Failed", icon: "wifi.exclamationmark", color: .red, detail: Text(verbatim: detail))
            case nil:
                statusRow("Disconnected", icon: "wifi.slash")
            }
        }
    }

    private func statusRow(_ title: LocalizedStringKey, icon: String? = nil,
                           color: Color = .secondary, detail: Text? = nil) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Group {
                if let icon {
                    Image(systemName: icon).foregroundStyle(color)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).foregroundStyle(color)
                if let detail {
                    detail.font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct NtfyServerConfigurationSheet: View {
    private static let defaultServer = "https://ntfy.sh"

    @Environment(\.dismiss) private var dismiss
    @State private var server = ""
    @State private var method: NtfyAuthMethod = .none
    @State private var username = ""
    @State private var password = ""
    @State private var token = ""
    @State private var reveal = false
    @Namespace private var selection
    @FocusState private var secretFocused: Bool
    @FocusState private var serverFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var original: NtfyServerConfiguration?
    @State private var errorMessage: String?
    @State private var validation: Task<Void, Never>?

    private var auth: NtfyAuthConfig {
        switch method {
        case .none: return .none
        case .basic: return .basic(username: username, password: password)
        case .token: return .token(token)
        }
    }

    private var resolvedServer: String {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultServer : trimmed
    }

    private var canSave: Bool {
        guard validation == nil else { return false }
        if let original, original.origin == resolvedServer, original.auth == auth { return false }
        switch method {
        case .none: return true
        case .basic:
            return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .token: return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Configure server").font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("Server URL")
                    TextField("Server URL", text: Binding(
                        get: { server },
                        set: { value in
                            guard server != value else { return }
                            server = value
                            // Never carry credentials from a saved origin to a different server.
                            username = ""
                            password = ""
                            token = ""
                            reveal = false
                            errorMessage = nil
                        }
                    ), prompt: Text(verbatim: Self.defaultServer)
                        .foregroundColor(Color(nsColor: .placeholderTextColor)))
                    .labelsHidden()
                    .focused($serverFocused)
                }
                GridRow {
                    Text("Authentication")
                    HStack(spacing: 1) {
                        ForEach(NtfyAuthMethod.allCases) { option in
                            methodButton(option)
                        }
                    }
                    .padding(2)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                switch method {
                case .none:
                    EmptyView()
                case .basic:
                    GridRow {
                        Text("Username")
                        TextField("", text: $username)
                            .labelsHidden()
                    }
                    .transition(.opacity)
                    secretField("Password", text: $password).transition(.opacity)
                case .token:
                    secretField("Token", text: $token).transition(.opacity)
                }
            }
            .textFieldStyle(.roundedBorder)
            .disabled(validation != nil)
            .onChange(of: auth) { _, _ in errorMessage = nil }

            if method != .none {
                Label("Credentials are stored in macOS Keychain.", systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button {
                    validation?.cancel()
                    dismiss()
                } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .keyboardShortcut(.cancelAction)
                Button(action: save) {
                    HStack {
                        if validation != nil {
                            ProgressView().controlSize(.small)
                            Text("Connecting…")
                        } else {
                            Text("Save and connect")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .controlSize(.extraLarge)
        }
        .padding(24)
        .frame(width: 440)
        .onAppear {
            load()
            // Let macOS assign initial sheet focus before clearing it.
            DispatchQueue.main.async {
                serverFocused = false
            }
        }
        .onDisappear { validation?.cancel() }
    }

    private func methodButton(_ option: NtfyAuthMethod) -> some View {
        let selected = method == option
        return Button {
            guard !selected else { return }
            reveal = false
            secretFocused = false
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
                method = option
            }
        } label: {
            Text(LocalizedStringKey(option.rawValue))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 8)
                .frame(height: 21)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.accentColor)
                            .matchedGeometryEffect(id: "authentication", in: selection)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func secretField(_ label: LocalizedStringKey, text: Binding<String>) -> some View {
        GridRow {
            Text(label)
            Group {
                if reveal {
                    TextField("", text: text)
                } else {
                    SecureField("", text: text)
                }
            }
            .labelsHidden()
            .focused($secretFocused)
            .overlay(alignment: .trailing) {
                Button {
                    reveal.toggle()
                    secretFocused = true
                } label: {
                    Image(systemName: reveal ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 6)
            }
        }
    }

    private func load() {
        server = Defaults[.ntfyServerURL]
        guard !server.isEmpty else { return }
        do {
            let config = try NtfyCredentials.load(server: server)
            original = config
            server = config.origin
            switch config.auth {
            case .none: break
            case let .basic(user, secret):
                method = .basic
                username = user
                password = secret
            case let .token(secret):
                method = .token
                token = secret
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func save() {
        guard canSave else { return }
        errorMessage = nil
        validation = Task { @MainActor [server = resolvedServer, auth] in
            defer { validation = nil }
            do {
                try await NtfyManager.shared.saveAndConnect(server: server, auth: auth)
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = NtfyError.describe(error)
            }
        }
    }
}
