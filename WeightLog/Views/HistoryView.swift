import SwiftData
import SwiftUI

struct HistoryView: View {
    let unit: WeightUnit

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(HealthKitBridge.self) private var health
    @Environment(ServerSync.self) private var sync

    @Query(filter: #Predicate<WeightEntry> { $0.deletedAt == nil },
           sort: \WeightEntry.date, order: .reverse)
    private var entries: [WeightEntry]

    var body: some View {
        NavigationStack {
            List {
                ForEach(entries) { entry in
                    HStack {
                        VStack(alignment: .leading) {
                            Text("\(unit.format(kg: entry.kg)) \(unit.label)").font(.headline).monospacedDigit()
                            Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if entry.inHealth {
                            Image(systemName: "heart.fill").foregroundStyle(.pink)
                                .accessibilityLabel("Saved to Apple Health")
                        }
                    }
                }
                .onDelete(perform: delete)
            }
            .overlay {
                if entries.isEmpty {
                    ContentUnavailableView("No weights yet", systemImage: "scalemass")
                }
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func delete(at offsets: IndexSet) {
        let targets = offsets.map { entries[$0] }
        for entry in targets {
            // Tombstone, not a hard delete, so a later server sync can carry the removal.
            entry.deletedAt = .now
            entry.updatedAt = .now
            let id = entry.id
            Task { await health.delete(id: id) }
            entry.inHealth = false
        }
        try? context.save()
        Task { await sync.sync(context: context, health: health) }
    }
}

struct SettingsView: View {
    let unit: WeightUnit
    @Binding var heightCm: Double
    @Binding var goalKg: Double

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(HealthKitBridge.self) private var health
    @Environment(ServerSync.self) private var sync
    @State private var pairCode = ""

    var body: some View {
        NavigationStack {
            Form {
                serverSection
                Section("Profile") {
                    LabeledContent("Height (cm)") {
                        TextField("Not set", value: optional($heightCm), format: .number.precision(.fractionLength(0)))
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Goal weight (\(unit.label))") {
                        TextField("Not set", value: optional(goalBinding), format: .number.precision(.fractionLength(0...1)))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Section("Apple Health") {
                    LabeledContent("Status", value: statusText)
                    if health.status == .notDetermined || health.status == .denied {
                        Button("Connect Apple Health") { Task { await health.requestAuthorization() } }
                    }
                    if let error = health.lastError {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Signing") {
                    let info = SigningInfo.current
                    LabeledContent("Bundle ID", value: info.bundleID)
                    LabeledContent("Profile", value: info.profileName ?? "None")
                    LabeledContent("Profile app ID", value: info.profileAppID ?? "None")
                    LabeledContent("Health in profile", value: info.healthKit.map { $0 ? "Yes" : "No" } ?? "Unknown")
                    LabeledContent("Signed app ID", value: info.signatureAppID ?? "None")
                    LabeledContent("Health in signature", value: info.signatureHealthKit.map { $0 ? "Yes" : "No" } ?? "Unknown")
                    LabeledContent("Expires", value: info.expires?.formatted(date: .abbreviated, time: .omitted) ?? "Unknown")
                }
                .font(.footnote)
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    @ViewBuilder private var serverSection: some View {
        @Bindable var sync = sync
        Section {
            if sync.isPaired {
                LabeledContent("Server", value: sync.serverURL)
                LabeledContent("Status", value: syncStatusText)
                if let last = sync.lastSync {
                    LabeledContent("Last sync", value: last.formatted(date: .abbreviated, time: .shortened))
                }
                if let summary = sync.lastSummary {
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }
                Button("Sync now") { Task { await sync.sync(context: context, health: health) } }
                    .disabled(sync.state == .syncing)
                Button("Disconnect", role: .destructive) { sync.disconnect() }
            } else {
                TextField("Server address", text: $sync.serverURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("serverURL")
                TextField("Pairing code", text: $pairCode)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("pairCode")
                Button("Pair") {
                    Task {
                        if await sync.pair(code: pairCode) {
                            pairCode = ""
                            await sync.sync(context: context, health: health)
                        }
                    }
                }
                .disabled(pairCode.count < 8 || sync.state == .syncing)
                if case .failed(let message) = sync.state {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
            }
        } header: {
            Text("Server")
        } footer: {
            if !sync.isPaired {
                Text("Open the server address in a browser on your tailnet, tap Pair a device, and type the code here.")
            }
        }
    }

    private var syncStatusText: String {
        switch sync.state {
        case .notPaired: "Not paired"
        case .idle: "In sync"
        case .syncing: "Syncing…"
        case .failed(let message): message
        }
    }

    /// Shows an empty field with a placeholder instead of "0" when the value is unset.
    private func optional(_ binding: Binding<Double>) -> Binding<Double?> {
        Binding(
            get: { binding.wrappedValue > 0 ? binding.wrappedValue : nil },
            set: { binding.wrappedValue = max($0 ?? 0, 0) }
        )
    }

    private var goalBinding: Binding<Double> {
        Binding(
            get: { (unit.fromKg(goalKg) * 10).rounded() / 10 },
            set: { goalKg = unit.toKg($0) }
        )
    }

    private var statusText: String {
        switch health.status {
        case .authorized: "Connected"
        case .notDetermined: "Not connected"
        case .denied: "Access denied"
        case .entitlementMissing: "Not in signing profile"
        case .unavailable: "Unavailable"
        }
    }
}
