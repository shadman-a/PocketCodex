import SwiftUI
import UIKit
import UserNotifications

struct ConnectionView: View {
    @EnvironmentObject private var store: PocketStore
    @Environment(\.dismiss) private var dismiss
    @State private var publicKey = ""
    @ObservedObject private var alerts = RunAlerts.shared

    private static var privacyPolicy: String {
        guard let url = Bundle.main.url(forResource: "PrivacyPolicy", withExtension: "txt"),
              let policy = try? String(contentsOf: url, encoding: .utf8) else {
            return "The privacy policy could not be opened."
        }
        return policy
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac session") {
                    LabeledContent("Status", value: store.connected ? "Connected" : store.connectionStatus)
                    Toggle("Reconnect automatically", isOn: $store.autoReconnect)
                    Toggle("Keep Mac session running", isOn: $store.host.keepMacSessionAlive)
                    Text("A private Mac session keeps Codex running when the phone disconnects. Reconnect after changing this setting. iOS controls how long the phone itself stays connected.")
                        .font(.caption).foregroundStyle(.secondary)
                    if store.connected {
                        Button("Disconnect phone") { Task { await store.disconnectManually() } }
                    }
                }
                Section {
                    Toggle("Reply notifications", isOn: $alerts.notificationsEnabled)
                        .onChange(of: alerts.notificationsEnabled) { _, enabled in
                            if enabled { Task { await alerts.requestAuthorizationIfNeeded() } }
                        }
                    if alerts.notificationsEnabled && alerts.authorization == .notDetermined {
                        Button("Allow notifications") { Task { await alerts.requestAuthorizationIfNeeded() } }
                    } else if alerts.notificationsEnabled && alerts.authorization == .denied {
                        Button("Enable in iPhone Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                    if #available(iOS 26.0, *) {
                        Toggle("Live Activity", isOn: $alerts.liveActivityEnabled)
                    }
                    if let status = alerts.liveActivityStatus {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                } header: { Text("Alerts & Live Activity") }
                footer: {
                    Text("Get an alert when a reply finishes outside the chat. Ending a Live Activity stops phone monitoring; use Stop in the chat to stop Codex. Force-quitting ends phone updates; reconnect to sync the Mac’s result.")
                }
                Section("Mac SSH") {
                    TextField("Host / Tailscale IP", text: $store.host.hostname)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Username", text: $store.host.username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Port", value: $store.host.port, format: .number.grouping(.never))
                        .keyboardType(.numberPad)
                }
                Section("Phone's SSH login key") {
                    Text("Add this public key to ~/.ssh/authorized_keys on your Mac. The private key stays in iPhone Keychain.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(publicKey).font(.caption.monospaced()).textSelection(.enabled)
                    Button { UIPasteboard.general.string = publicKey } label: {
                        Label("Copy public key", systemImage: "doc.on.doc")
                    }
                }
                Section("Verify the Mac's identity") {
                    TextField("Mac's ssh-ed25519 host public key", text: $store.host.hostPublicKey, axis: .vertical)
                        .lineLimit(2...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("On the Mac, run: cat /etc/ssh/ssh_host_ed25519_key.pub. Paste its full ssh-ed25519 line here. This pins the host key to prevent impostor connections.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        Task {
                            await store.connect()
                            if store.connected { dismiss() }
                        }
                    } label: {
                        HStack {
                            if store.connecting { ProgressView().padding(.trailing, 6) }
                            Text(store.connected ? "Reconnect" : "Connect to Codex")
                        }.frame(maxWidth: .infinity)
                    }
                    .disabled(store.connecting || store.host.hostname.isEmpty || store.host.username.isEmpty || store.host.hostPublicKey.isEmpty)
                } footer: {
                    Text("Connects over pinned SSH. Persistent sessions use a private Unix socket on the Mac, with no network listener. Requires a signed-in Codex CLI with Unix-socket support.")
                }
                Section("About") {
                    NavigationLink("Privacy Policy") {
                        ScrollView {
                            Text(Self.privacyPolicy)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .navigationTitle("Privacy Policy")
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
            .navigationTitle("Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button("Done") { store.saveHost(); dismiss() }
            }}
            .task { await alerts.refreshAuthorization() }
            .onAppear {
                publicKey = (try? SSHKeys.publicKeyLine()) ?? "Could not generate iPhone SSH key"
            }
            .alert("Connection", isPresented: Binding(
                get: { store.issue != nil }, set: { if !$0 { store.issue = nil } }
            )) {
                Button("OK", role: .cancel) { store.issue = nil }
            } message: { Text(store.issue ?? "") }
        }
    }
}
