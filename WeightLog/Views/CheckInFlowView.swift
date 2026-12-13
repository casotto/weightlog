import SwiftData
import SwiftUI

/// A check-in being entered or edited. Kept in UserDefaults while new, so a half-done
/// check-in survives the app being closed.
struct CheckInDraft: Codable, Equatable {
    var takenAt: Date = .now
    var values: [String: Double] = [:]
    var notRead: Set<String> = []
    var armState: String?
    var note = ""
    var page = 0

    static let key = "checkin.draft"

    static func load() -> CheckInDraft? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(CheckInDraft.self, from: $0) }
    }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }

    func store() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    init() {}

    init(_ c: CheckIn) {
        let b = c.body
        takenAt = c.takenAt
        values = b.fields
        notRead = Set(b.notRead)
        armState = b.armState
        note = b.note ?? ""
    }

    var body: CheckInBody {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return CheckInBody(fields: values, notRead: notRead.subtracting(values.keys).sorted(),
                           armState: armState, note: trimmed.isEmpty ? nil : String(trimmed.prefix(500)))
    }
}

/// The weekly check-in: time, then one page per measurement (the Omron's order, then the
/// tape), then a summary to save. Every ruler starts on, and marks, the last value.
struct CheckInFlowView: View {
    /// Nil for a new check-in.
    let existing: CheckIn?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(HealthKitBridge.self) private var health
    @Environment(ServerSync.self) private var sync

    @Query(filter: #Predicate<CheckIn> { $0.deletedAt == nil }, sort: \CheckIn.takenAt)
    private var checkIns: [CheckIn]

    @AppStorage("heightCm") private var heightCm: Double = 0
    @AppStorage("checkin.arms") private var defaultArms: String = ""

    @State private var draft: CheckInDraft
    @State private var ticks = 0
    @State private var touched = false
    @State private var confirmExit = false
    @State private var saving = false

    private let tint = Color.pink
    private let metrics = Metric.all
    private var summaryPage: Int { metrics.count + 1 }

    init(existing: CheckIn? = nil) {
        self.existing = existing
        if let existing {
            var d = CheckInDraft(existing)
            d.page = Metric.all.count + 1
            _draft = State(initialValue: d)
        } else {
            _draft = State(initialValue: CheckInDraft.load() ?? CheckInDraft())
        }
    }

    private var metric: Metric? {
        (1...metrics.count).contains(draft.page) ? metrics[draft.page - 1] : nil
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                progress
                Group {
                    if draft.page == 0 {
                        timePage
                    } else if let metric {
                        metricPage(metric)
                    } else {
                        summary
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .navigationTitle(existing == nil ? "Weekly check-in" : "Edit check-in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { exit() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
            .confirmationDialog("Leave the check-in?", isPresented: $confirmExit, titleVisibility: .visible) {
                if existing == nil {
                    Button("Keep draft") { draft.store(); dismiss() }
                    Button("Discard", role: .destructive) { CheckInDraft.clear(); dismiss() }
                } else {
                    Button("Discard changes", role: .destructive) { dismiss() }
                }
            }
        }
        .tint(tint)
        .onAppear { ticks = startTicks(for: draft.page) }
        .onChange(of: draft) { _, new in if existing == nil { new.store() } }
        .interactiveDismissDisabled()
    }

    // MARK: Progress

    private var progress: some View {
        HStack(spacing: 14) {
            group(.omron)
            group(.tape)
        }
        .padding(.vertical, 8)
    }

    private func group(_ g: Metric.Group) -> some View {
        let pages = metrics.indices.filter { metrics[$0].group == g }
        return Button {
            advance(to: pages[0] + 1)
        } label: {
            VStack(spacing: 4) {
                Text(g.rawValue).font(.caption.weight(.semibold))
                    .foregroundStyle(metric?.group == g ? tint : .secondary)
                HStack(spacing: 5) {
                    ForEach(pages, id: \.self) { i in
                        let key = metrics[i].key
                        let filled = draft.values[key] != nil || draft.notRead.contains(key)
                        Circle()
                            .fill(filled ? tint : Color.primary.opacity(0.15))
                            .overlay(Circle().stroke(tint, lineWidth: draft.page == i + 1 ? 2 : 0).padding(-3))
                            .frame(width: 8, height: 8)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("group-\(g.rawValue)")
    }

    // MARK: Pages

    private var timePage: some View {
        VStack(spacing: 18) {
            Spacer()
            Text("When").font(.headline.weight(.regular))
            DatePicker("Taken at", selection: $draft.takenAt, in: ...Date.now)
                .labelsHidden()
            Button("Now") { draft.takenAt = .now }
                .font(.subheadline)
            Text("Weigh before eating, barefoot, same spot on the floor.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
            bottomBar(canSkip: false)
        }
        .padding(.horizontal, 16)
    }

    private func metricPage(_ m: Metric) -> some View {
        let current = m.value(ticks: ticks)
        let prev = previous(m.key)
        return VStack(spacing: 14) {
            Spacer(minLength: 0)
            Text(m.title).font(.headline.weight(.regular)).accessibilityIdentifier("checkInTitle")
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(m.format(current))
                    .font(.system(size: 52, weight: .heavy, design: .rounded))
                    .foregroundStyle(tint)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text(m.unit).font(.title3)
            }
            DeltaChip(delta: prev.map { current - $0.value }, decimals: m.decimals, unit: m.unit == "%" ? "" : m.unit,
                      good: m.good, reference: prev.map { "vs \(short($0.date)) (\(m.format($0.value)))" } ?? "")
            if prev == nil {
                Text("No earlier value").font(.caption).foregroundStyle(.secondary)
            }
            RulerPicker(ticks: $ticks, range: m.tickRange, scale: RulerScale(m),
                        ghost: prev.map { m.ticks($0.value) }, tint: tint, identifier: "checkInRuler")
                .id(m.key)
            derivedLine(for: m, current: current)
                .frame(minHeight: 22)
            if draft.notRead.contains(m.key) {
                Text("Marked as not read").font(.caption).foregroundStyle(.orange)
            }
            Spacer(minLength: 0)
            bottomBar(canSkip: true, notRead: m.group == .omron)
        }
        .padding(.horizontal, 16)
        .onChange(of: ticks) { _, _ in touched = true }
    }

    @ViewBuilder
    private func derivedLine(for m: Metric, current: Double) -> some View {
        let b = draft.body.setting(m.key, current)
        let date = draft.takenAt
        switch m.key {
        case Metric.weight.key:
            if let bmi = WeightMath.bmi(kg: current, heightCm: heightCm) {
                derived("BMI", String(format: "%.1f", bmi))
            }
        case Metric.fat.key:
            if let v = CheckInMath.fatMassKg(b) {
                derived("Fat mass", String(format: "%.1f kg", v),
                        delta: prevDerived(CheckInMath.fatMassKg, before: date).map { v - $0 }, good: .down)
            }
        case Metric.muscle.key:
            if let v = CheckInMath.muscleMassKg(b) {
                derived("Muscle mass", String(format: "%.1f kg", v),
                        delta: prevDerived(CheckInMath.muscleMassKg, before: date).map { v - $0 }, good: .up, band: 0.3)
            }
        case Metric.visceral.key:
            derived("Band", CheckInMath.visceralBand(current))
        case Metric.waist.key:
            if let v = CheckInMath.waistToHeight(b, heightCm: heightCm) {
                derived("Waist-to-height", String(format: "%.2f", v))
            }
        case Metric.hips.key:
            if let v = CheckInMath.waistToHip(b) { derived("Waist-to-hip", String(format: "%.2f", v)) }
        case Metric.bicepsL.key:
            if let v = CheckInMath.bicepsGap(b) { derived("Left − right", String(format: "%+.1f cm", v)) }
        default:
            EmptyView()
        }
    }

    private func derived(_ label: String, _ value: String, delta: Double? = nil,
                         good: Metric.Good = .neutral, band: Double = 0) -> some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(.secondary)
            Text(value).fontWeight(.semibold).monospacedDigit()
            if let delta {
                Text(String(format: "(%@%.1f)", delta < -0.05 ? "▼" : (delta > 0.05 ? "▲" : ""), abs(delta)))
                    .foregroundStyle(DeltaChip.color(delta, good: good, neutralBand: band, decimals: 1))
                    .monospacedDigit()
            }
        }
        .font(.subheadline)
    }

    private func bottomBar(canSkip: Bool, notRead: Bool = false) -> some View {
        HStack(spacing: 10) {
            if draft.page > 0 {
                Button { back() } label: { Image(systemName: "chevron.left").frame(width: 22) }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Back")
                    .accessibilityIdentifier("checkInBack")
            }
            if notRead {
                Button { markNotRead() } label: { Text("Not read").lineLimit(1).fixedSize() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("checkInNotRead")
            }
            if canSkip {
                Button { skip() } label: { Text("Skip").lineLimit(1).fixedSize() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("checkInSkip")
            }
            Spacer(minLength: 0)
            Button { next() } label: {
                Text(draft.page == metrics.count ? "Review" : "Next").font(.headline)
                    .lineLimit(1).fixedSize().padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(Color(.label))
            .foregroundStyle(Color(.systemBackground))
            .accessibilityIdentifier("checkInNext")
        }
        .controlSize(.regular)
        .padding(.bottom, 12)
    }

    // MARK: Summary

    private var summary: some View {
        let b = draft.body
        return List {
            Section {
                Button { advance(to: 0) } label: {
                    LabeledContent("Taken", value: draft.takenAt.formatted(date: .abbreviated, time: .shortened))
                }
                .foregroundStyle(.primary)
            }
            Section("Omron") { ForEach(metrics.filter { $0.group == .omron }) { summaryRow($0) } }
            Section("Tape") { ForEach(metrics.filter { $0.group == .tape }) { summaryRow($0) } }
            derivedSection(b)
            Section {
                Picker("Arms", selection: Binding(
                    get: { draft.armState ?? "" },
                    set: { draft.armState = $0.isEmpty ? nil : $0; if !$0.isEmpty { defaultArms = $0 } }
                )) {
                    Text("Relaxed").tag("relaxed")
                    Text("Flexed").tag("flexed")
                }
                .pickerStyle(.segmented)
                TextField("Note (optional)", text: $draft.note, axis: .vertical)
                    .lineLimit(1...4)
            } header: {
                Text("Biceps measured")
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button { save() } label: {
                Text(saving ? "Saving…" : (existing == nil ? "Save check-in" : "Save changes"))
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(Color(.label))
            .foregroundStyle(Color(.systemBackground))
            .disabled(b.isEmpty || saving)
            .accessibilityIdentifier("checkInSave")
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .onAppear {
            if draft.armState == nil, !defaultArms.isEmpty, metrics.contains(where: { $0.group == .tape && b.value($0.key) != nil }) {
                draft.armState = defaultArms
            }
        }
    }

    private func summaryRow(_ m: Metric) -> some View {
        let b = draft.body
        let prev = previous(m.key)
        return Button { advance(to: (metrics.firstIndex(of: m) ?? 0) + 1) } label: {
            HStack {
                Text(m.title)
                Spacer()
                if let v = b.value(m.key) {
                    Text(m.formatWithUnit(v)).monospacedDigit()
                    if let prev {
                        DeltaChip(delta: v - prev.value, decimals: m.decimals, good: m.good, reference: "")
                            .font(.caption)
                            .frame(minWidth: 56, alignment: .trailing)
                    }
                } else {
                    Text(b.isNotRead(m.key) ? "not read" : "—").foregroundStyle(.secondary)
                }
            }
        }
        .foregroundStyle(.primary)
    }

    @ViewBuilder
    private func derivedSection(_ b: CheckInBody) -> some View {
        let date = draft.takenAt
        let fatPrev = prevDerived(CheckInMath.fatMassKg, before: date)
        let musclePrev = prevDerived(CheckInMath.muscleMassKg, before: date)
        let rows: [(String, String, Double?, Metric.Good, Double)] = [
            CheckInMath.fatMassKg(b).map { v in ("Fat mass", String(format: "%.1f kg", v), fatPrev.map { v - $0 }, .down, 0) },
            CheckInMath.muscleMassKg(b).map { v in ("Muscle mass", String(format: "%.1f kg", v), musclePrev.map { v - $0 }, .up, 0.3) },
            CheckInMath.waistToHeight(b, heightCm: heightCm).map { ("Waist-to-height", String(format: "%.2f", $0), nil, .neutral, 0) },
            CheckInMath.waistToHip(b).map { ("Waist-to-hip", String(format: "%.2f", $0), nil, .neutral, 0) },
            CheckInMath.navyBodyFat(b, heightCm: heightCm).map { ("US Navy body fat", String(format: "%.1f %%", $0), nil, .neutral, 0) },
            CheckInMath.bicepsGap(b).map { ("Biceps left − right", String(format: "%+.1f cm", $0), nil, .neutral, 0) },
        ].compactMap { $0 }
        if !rows.isEmpty {
            Section {
                ForEach(rows, id: \.0) { row in
                    HStack {
                        Text(row.0)
                        Spacer()
                        Text(row.1).monospacedDigit()
                        if let d = row.2 {
                            DeltaChip(delta: d, decimals: 1, good: row.3, neutralBand: row.4, reference: "")
                                .font(.caption).frame(minWidth: 56, alignment: .trailing)
                        }
                    }
                }
            } header: {
                Text("Derived")
            } footer: {
                if heightCm <= 0 { Text("Set your height in Settings for waist-to-height and the Navy estimate.") }
            }
        }
    }

    // MARK: Lookups

    private func previous(_ key: String) -> (value: Double, date: Date)? {
        CheckInMath.previous({ $0.value(key) }, before: draft.takenAt, in: checkIns, excluding: existing?.id)
    }

    private func prevDerived(_ f: @escaping (CheckInBody) -> Double?, before date: Date) -> Double? {
        CheckInMath.previous(f, before: date, in: checkIns, excluding: existing?.id)?.value
    }

    private func short(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated))
    }

    // MARK: Actions

    /// Where a page's ruler starts: the value entered, else the last check-in's, else a default.
    private func startTicks(for page: Int) -> Int {
        guard (1...metrics.count).contains(page) else { return ticks }
        let m = metrics[page - 1]
        return m.ticks(draft.values[m.key] ?? previous(m.key)?.value ?? m.fallback)
    }

    /// The page and its ruler value change in one update, so the new ruler is born on the
    /// right value instead of inheriting the previous page's.
    private func advance(to page: Int) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            ticks = startTicks(for: page)
            draft.page = page
        }
        DispatchQueue.main.async { touched = false }
    }

    private func next() {
        if let m = metric {
            draft.values[m.key] = m.value(ticks: ticks)
            draft.notRead.remove(m.key)
        }
        advance(to: min(draft.page + 1, summaryPage))
    }

    private func back() {
        if let m = metric, touched {
            draft.values[m.key] = m.value(ticks: ticks)
            draft.notRead.remove(m.key)
        }
        advance(to: max(draft.page - 1, 0))
    }

    private func skip() {
        if let m = metric {
            draft.values.removeValue(forKey: m.key)
            draft.notRead.remove(m.key)
        }
        advance(to: min(draft.page + 1, summaryPage))
    }

    private func markNotRead() {
        if let m = metric {
            draft.values.removeValue(forKey: m.key)
            draft.notRead.insert(m.key)
        }
        advance(to: min(draft.page + 1, summaryPage))
    }

    private func exit() {
        let untouched = existing == nil ? draft.body.isEmpty : draft == {
            var d = CheckInDraft(existing!)
            d.page = draft.page
            return d
        }()
        if untouched {
            if existing == nil { CheckInDraft.clear() }
            dismiss()
        } else {
            confirmExit = true
        }
    }

    private func save() {
        saving = true
        let body = draft.body
        let target: CheckIn
        if let existing {
            existing.takenAt = draft.takenAt
            existing.body = body
            existing.updatedAt = .now
            target = existing
        } else {
            target = CheckIn(takenAt: draft.takenAt, body: body)
            context.insert(target)
        }
        try? context.save()
        if existing == nil { CheckInDraft.clear() }
        let (health, sync, context, heightCm) = (self.health, self.sync, self.context, self.heightCm)
        dismiss()
        Task {
            // To the tower first, so a slow Health never holds the check-in back.
            await sync.sync(context: context, health: health)
            // First check-in: iOS asks once for body fat, lean mass, waist and height. Asked
            // after this full-screen cover is gone, so the Health sheet has a place to appear.
            if await health.checkInAccessUndetermined() {
                try? await Task.sleep(for: .milliseconds(700))
                await health.requestCheckInAuthorization()
                await health.saveHeight(cm: heightCm)
            }
            await sync.reconcileCheckIns(context: context, health: health)
        }
    }
}
