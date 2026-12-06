import SwiftUI

struct SettingsView: View {
    @ObservedObject var client = BridgeClient.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draftHost: String = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Mac Address (IP:port)") {
                    TextField("mac.local:17389", text: $draftHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button("Save & Test") {
                        client.hostAddress = draftHost.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            await client.refreshStatus()
                            if client.isConnected {
                                dismiss()
                            }
                        }
                    }
                    .tint(.cyan)
                }

                if !client.discoveredMacs.isEmpty {
                    Section("Discovered Macs (Wi-Fi)") {
                        ForEach(client.discoveredMacs) { mac in
                            Button {
                                draftHost = mac.endpoint
                                client.hostAddress = mac.endpoint
                                Task {
                                    await client.refreshStatus()
                                    if client.isConnected { dismiss() }
                                }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(mac.name)
                                        .font(.footnote)
                                    Text(mac.endpoint)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("Status") {
                    HStack {
                        Circle()
                            .fill(client.isConnected ? Color.green : Color.red)
                            .frame(width: 8, height: 8)
                        Text(client.isConnected ? "Connected: \(client.hostName)" : (client.lastError ?? "Disconnected"))
                            .font(.caption2)
                    }
                    let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
                    let bld = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                    Text("Version: \(ver) (\(bld))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                draftHost = client.hostAddress
            }
        }
    }
}
