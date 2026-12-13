import SwiftData
import SwiftUI
import UserNotifications

struct HistoryView: View {
    let unit: WeightUnit

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(HealthKitBridge.self) private var health
    @Environment(ServerSync.self) private var sync

    @Query(filter: #Predicate<WeightEntry> { $0.deletedAt == nil },
           sort: \WeightEntry.date, order: .reverse)
    private var entries: [WeightEntry]

    @Query(filter: #Predicate<CheckIn> { $0.deletedAt == nil }, sort: \CheckIn.takenAt, order: .reverse)
    private var checkIns: [CheckIn]

    @State private var tab = 0
    @State private var editing: CheckIn?

    var body: some View {
        NavigationStack {
            Group {
                if tab == 0 { dailyList } else { weeklyList }
            }
            .safeAreaInset(edge: .top) {
                Picker("History", selection: $tab) {
                    Text("Daily").tag(0)
                    Text("Weekly").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 6)
                .background(.bar)
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .fullScreenCover(item: $editing) { CheckInFlowView(existing: $0) }
        }
    }

    private var weeklyList: some View {
        List {
            ForEach(checkIns) { c in
                Button { editing = c } label: { weeklyRow(c) }
                    .foregroundStyle(.primary)
            }
            .onDelete(perform: deleteCheckIns)
        }
        .overlay {
            if checkIns.isEmpty {
                ContentUnavailableView("No check-ins yet", systemImage: "scalemass",
                                       description: Text("Start one from the Weekly check-in card."))
            }
        }
    }

    private func weeklyRow(_ c: CheckIn) -> some View {
        let all = Array(checkIns)
        let parts: [(Metric, String)] = [(.waist, "Waist"), (.fat, "Fat"), (.visceral, "Visceral")]
        return VStack(alignment: .leading, spacing: 4) {
            Text(c.takenAt.formatted(date: .abbreviated, time: .shortened)).font(.headline)
            HStack(spacing: 12) {
                ForEach(parts, id: \.0) { m, label in
                    if let v = c.body.value(m.key) {
                        let prev = CheckInMath.previous({ $0.value(m.key) }, before: c.takenAt, in: all, excluding: c.id)
                        HStack(spacing: 3) {
                            Text("\(label) \(m.format(v))").monospacedDigit()
                            if let prev {
                                let d = v - prev.value
                                Text(d < 0 ? "▼" : (d > 0 ? "▲" : "="))
                                    .foregroundStyle(DeltaChip.color(d, good: m.good, neutralBand: 0, decimals: m.decimals))
                            }
                        }
                    } else if c.body.isNotRead(m.key) {
                        Text("\(label) –").foregroundStyle(.secondary)
                    }
                }
            }
            .font(.caption)
        }
    }

    private func deleteCheckIns(at offsets: IndexSet) {
        for c in offsets.map({ checkIns[$0] }) {
            c.deletedAt = .now
            c.updatedAt = .now
        }
        try? context.save()
        Task {
            await sync.reconcileCheckIns(context: context, health: health)
            await sync.sync(context: context, health: health)
        }
    }

    private var dailyList: some View {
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
    @State private var heightAtOpen: Double = 0
    @AppStorage("checkin.weekday") private var checkInWeekday = 7
    @AppStorage("checkin.reminder") private var reminder = false
    @AppStorage("checkin.arms") private var arms = ""

    var body: some View {
        NavigationStack {
            Form {
                serverSection
                Section("Profile") {
                    LabeledContent("Height (cm)") {
                        TextField("Not set", value: optional($heightCm), format: .number.precision(.fractionLength(0)))
                            .keyboardType(.numberPad)
                            .accessibilityIdentifier("heightField")
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Goal weight (\(unit.label))") {
                        TextField("Not set", value: optional(goalBinding), format: .number.precision(.fractionLength(0...1)))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Section {
                    Picker("Check-in day", selection: $checkInWeekday) {
                        ForEach(1...7, id: \.self) { d in Text(Calendar.current.weekdaySymbols[d - 1]).tag(d) }
                    }
                    Toggle("Reminder at 08:00", isOn: $reminder)
                    Picker("Biceps measured", selection: $arms) {
                        Text("Not set").tag("")
                        Text("Relaxed").tag("relaxed")
                        Text("Flexed").tag("flexed")
                    }
                } header: {
                    Text("Weekly check-in")
                } footer: {
                    Text("Pick relaxed or flexed once and keep it, or the biceps numbers cannot be compared.")
                }
                .onChange(of: reminder) { _, _ in Task { await CheckInReminder.update(on: reminder, weekday: checkInWeekday) } }
                .onChange(of: checkInWeekday) { _, _ in Task { await CheckInReminder.update(on: reminder, weekday: checkInWeekday) } }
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
            .onAppear { heightAtOpen = heightCm }
            .onDisappear {
                // Height goes to Apple Health when it changes (only if Health already allows it).
                if heightCm > 0, heightCm != heightAtOpen { Task { await health.saveHeight(cm: heightCm) } }
            }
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

/// The optional weekly reminder: one repeating local notification on the check-in day.
enum CheckInReminder {
    static let id = "checkin.reminder"

    static func update(on: Bool, weekday: Int) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        guard on, (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = "Weekly check-in"
        content.body = "Omron and tape, before breakfast."
        var when = DateComponents()
        when.weekday = weekday
        when.hour = 8
        let request = UNNotificationRequest(identifier: id, content: content,
                                            trigger: UNCalendarNotificationTrigger(dateMatching: when, repeats: true))
        try? await center.add(request)
    }
}
