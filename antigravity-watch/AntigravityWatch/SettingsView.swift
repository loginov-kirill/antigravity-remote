import SwiftUI

struct SettingsView: View {
    @ObservedObject var client = BridgeClient.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draftHost: String = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Mac Address (IP:port)") {
                    // A bare text field tells a newcomer nothing about what belongs in it.
                    Text("Pair the iPhone app first and this fills itself in. To type it by hand, use the address \(ProductName.notchApp) shows on the Mac next to Connect iPhone.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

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

                // Always rendered: an empty list is itself information, as long as it says so.
                Section("Discovered Macs (Wi-Fi)") {
                    if client.discoveredMacs.isEmpty {
                        Text("Searching for Macs running \(ProductName.notchApp) on this Wi-Fi")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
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
