import SwiftData
import SwiftUI

struct WeightLogView: View {
    @Environment(\.modelContext) private var context
    @Environment(HealthKitBridge.self) private var health
    @Environment(ServerSync.self) private var sync
    @Environment(\.scenePhase) private var scenePhase

    @Query(filter: #Predicate<WeightEntry> { $0.deletedAt == nil }, sort: \WeightEntry.date)
    private var entries: [WeightEntry]

    @Query(filter: #Predicate<CheckIn> { $0.deletedAt == nil }, sort: \CheckIn.takenAt)
    private var checkIns: [CheckIn]
    @AppStorage("checkin.weekday") private var checkInWeekday = 7

    @AppStorage("unit") private var unit: WeightUnit = .metric
    @AppStorage("heightCm") private var heightCm: Double = 0
    @AppStorage("goalKg") private var goalKg: Double = 0

    @State private var kg: Double = 75
    @State private var date: Date = .now
    @State private var didPrefill = false
    @State private var logged = 0
    @State private var showHistory = false
    @State private var showSettings = false
    @State private var showCheckIn = false

    private let tint = Color.pink
    private let card = Color(.secondarySystemBackground)

    private var start: WeightEntry? { entries.first }
    private var latest: WeightEntry? { entries.last }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                statCards
                dateRow
                checkInCard
                Spacer(minLength: 0)
                currentWeight
                RulerPicker(ticks: tenthsBinding, range: unit.tenthsRange, scale: .tenths(unit.label),
                            ghost: latest.map { unit.tenths(fromKg: $0.kg) }, tint: tint)
                    .id(unit)
                unitToggle
                Spacer(minLength: 0)
                healthNote
                logButton
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .navigationTitle("Weight Log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showHistory = true } label: { Image(systemName: "list.bullet") }
                        .accessibilityLabel("History")
                }
            }
            .sheet(isPresented: $showHistory) { HistoryView(unit: unit) }
            .fullScreenCover(isPresented: $showCheckIn) { CheckInFlowView() }
            .sheet(isPresented: $showSettings) {
                SettingsView(unit: unit, heightCm: $heightCm, goalKg: $goalKg)
            }
            .sensoryFeedback(.success, trigger: logged)
            .task {
                await sync.sync(context: context, health: health)
                await prefill()
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task {
                    await health.refreshStatus()
                    await sync.sync(context: context, health: health)
                }
            }
        }
        .tint(tint)
    }

    // MARK: Sections

    private var statCards: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Progress", systemImage: "flag.checkered").font(.subheadline.weight(.semibold))
                Text(goalKg > 0 ? "Goal \(unit.format(kg: goalKg)) \(unit.label)" : "Set a goal in settings")
                    .font(.caption2).foregroundStyle(.secondary)
                ProgressRing(fraction: progress, tint: tint)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(card, in: RoundedRectangle(cornerRadius: 12))

            VStack(spacing: 10) {
                statCard(title: "BMI", icon: "figure",
                         value: bmi.map { String(format: "%.1f", $0) } ?? "–",
                         caption: heightCm > 0 ? "At the selected weight" : "Set your height in settings")
                statCard(title: "Difference", icon: "arrow.up.arrow.down",
                         value: difference.map { "\(unit.format(kg: $0, signed: true)) \(unit.label)" } ?? "–",
                         caption: start.map { "Started at \(unit.format(kg: $0.kg)) \(unit.label), \($0.date.formatted(date: .numeric, time: .omitted))" } ?? "No entries yet")
            }
            .frame(maxWidth: .infinity)
        }
        .frame(height: 190)
    }

    private func statCard(title: String, icon: String, value: String, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold))
            Text(value).font(.title3.weight(.bold)).monospacedDigit()
            Text(caption).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(card, in: RoundedRectangle(cornerRadius: 12))
    }

    private var dateRow: some View {
        DatePicker(selection: $date, in: ...Date.now) {
            Label("Date", systemImage: "calendar").font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(card, in: RoundedRectangle(cornerRadius: 12))
    }

    private var currentWeight: some View {
        VStack(spacing: 2) {
            Text("Current Weight").font(.headline.weight(.regular))
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(unit.format(kg: kg))
                    .font(.system(size: 52, weight: .heavy, design: .rounded))
                    .foregroundStyle(tint)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text(unit.label).font(.title3)
            }
            DeltaChip(delta: latest.flatMap { last in
                let d = unit.fromKg(kg) - unit.fromKg(last.kg)
                return abs(d) < 0.05 ? nil : d
            }, unit: unit.label, good: .down, reference: latest.map { "vs last (\(unit.format(kg: $0.kg)))" } ?? "")
        }
    }

    private var checkInCard: some View {
        let last = checkIns.last
        let state = CheckInSchedule.state(lastCheckIn: last?.takenAt, weekday: checkInWeekday)
        let status: (String, Color) = switch state {
        case .dueToday: ("Due today", tint)
        case .overdue(let days): ("Overdue \(days) day\(days == 1 ? "" : "s")", .orange)
        case .next(let date): ("Next: \(date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))", .secondary)
        }
        return Button { showCheckIn = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "scalemass").font(.title3).foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Weekly check-in").font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(status.0).font(.caption.weight(.semibold)).foregroundStyle(status.1)
                    }
                    Text(checkInSubtitle(last)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(card, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("checkInCard")
    }

    private func checkInSubtitle(_ last: CheckIn?) -> String {
        guard let last else {
            return CheckInDraft.load() == nil ? "Omron and tape, once a week" : "Draft saved, tap to continue"
        }
        let day = last.takenAt.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        for m in [Metric.waist, Metric.fat, Metric.weight] {
            guard let v = last.body.value(m.key),
                  let prev = CheckInMath.previous({ $0.value(m.key) }, before: last.takenAt, in: checkIns, excluding: last.id)
            else { continue }
            let d = v - prev.value
            let arrow = d < 0 ? "▼" : (d > 0 ? "▲" : "=")
            let name = m == .waist ? "waist" : (m == .fat ? "body fat" : "Omron weight")
            return "Last: \(day) · \(name) \(arrow) \(m.format(abs(d))) \(m.unit)"
        }
        return "Last: \(day)"
    }

    private var unitToggle: some View {
        Picker("Unit", selection: $unit) {
            Text("imperial").tag(WeightUnit.imperial)
            Text("metric").tag(WeightUnit.metric)
        }
        .pickerStyle(.segmented)
        .frame(width: 200)
    }

    @ViewBuilder private var healthNote: some View {
        switch health.status {
        case .entitlementMissing:
            note("This install was signed without Apple Health access. Weights are saved in the app only.")
        case .denied:
            note("Apple Health access is off. Turn it on in Health > Sharing > Apps to save weights there.")
        case .unavailable:
            note("Apple Health is not available on this device.")
        case .notDetermined, .authorized:
            EmptyView()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }

    private var logButton: some View {
        Button(action: log) {
            Text("Log Weight")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .tint(Color(.label))
        .foregroundStyle(Color(.systemBackground))
    }

    // MARK: Derived values

    private var tenthsBinding: Binding<Int> {
        Binding(
            get: { unit.tenths(fromKg: kg) },
            set: { kg = unit.kg(fromTenths: $0) }
        )
    }

    private var bmi: Double? { WeightMath.bmi(kg: kg, heightCm: heightCm) }

    private var difference: Double? {
        guard let start, let latest, start.id != latest.id else { return nil }
        return latest.kg - start.kg
    }

    private var progress: Double? {
        guard goalKg > 0, let start, let latest else { return nil }
        return WeightMath.progress(startKg: start.kg, currentKg: latest.kg, goalKg: goalKg)
    }

    // MARK: Actions

    private func prefill() async {
        guard !didPrefill else { return }
        didPrefill = true
        let seeded = UserDefaults.standard.double(forKey: "startKg") // UI tests: -startKg 92.4
        if seeded > 0 {
            kg = seeded
        } else if let latest {
            kg = latest.kg
        } else if let fromHealth = await health.latestKg() {
            kg = fromHealth
        }
    }

    private func log() {
        let entry = WeightEntry(kg: kg, date: date)
        context.insert(entry)
        try? context.save()
        logged += 1
        date = .now
        Task {
            if await health.save(id: entry.id, kg: entry.kg, date: entry.date,
                                 version: Wire.version(entry.updatedAt)) {
                entry.inHealth = true
                try? context.save()
            }
            await sync.sync(context: context, health: health)
        }
    }
}

struct ProgressRing: View {
    let fraction: Double?
    let tint: Color

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.1), lineWidth: 9)
            Circle()
                .trim(from: 0, to: fraction ?? 0)
                .stroke(tint, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut, value: fraction)
            Text(fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "–")
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        }
        .frame(width: 100, height: 100)
        .accessibilityElement()
        .accessibilityLabel("Progress to goal")
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded())) percent" } ?? "No goal set")
    }
}
