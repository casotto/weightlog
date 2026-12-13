import Foundation
import HealthKit
import Observation

/// Writes logged weights to Apple Health and reads the latest one back.
@MainActor
@Observable
final class HealthKitBridge {
    enum Status: Equatable {
        case unavailable          // device has no Health store
        case entitlementMissing   // the signing profile dropped the HealthKit capability
        case notDetermined
        case authorized
        case denied
    }

    private(set) var status: Status = .notDetermined
    private(set) var lastError: String?

    private let store = HKHealthStore()
    private let bodyMass = HKQuantityType(.bodyMass)

    init() { Task { await refreshStatus() } }

    /// The status lookup is a synchronous call to the Health service, which can be
    /// slow to answer right after boot, so it runs off the main thread.
    func refreshStatus() async {
        guard HKHealthStore.isHealthDataAvailable() else { status = .unavailable; return }
        guard Self.hasHealthKitEntitlement else { status = .entitlementMissing; return }
        let store = self.store, type = self.bodyMass
        let auth = await Task.detached { store.authorizationStatus(for: type) }.value
        switch auth {
        case .sharingAuthorized: status = .authorized
        case .sharingDenied: status = .denied
        default: status = .notDetermined
        }
    }

    func requestAuthorization() async {
        guard status != .unavailable, status != .entitlementMissing else { return }
        do {
            try await store.requestAuthorization(toShare: [bodyMass], read: [bodyMass])
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        await refreshStatus()
    }

    /// Saves the entry to Health. The sync identifier makes a repeated save replace
    /// the earlier sample instead of duplicating it.
    @discardableResult
    func save(id: UUID, kg: Double, date: Date, version: Int = 1) async -> Bool {
        await refreshStatus()
        if status == .notDetermined { await requestAuthorization() }
        guard status == .authorized else { return false }
        let sample = HKQuantitySample(
            type: bodyMass,
            quantity: HKQuantity(unit: .gramUnit(with: .kilo), doubleValue: kg),
            start: date,
            end: date,
            metadata: [
                HKMetadataKeySyncIdentifier: id.uuidString,
                HKMetadataKeySyncVersion: version,
            ]
        )
        do {
            try await store.save(sample)
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func delete(id: UUID) async {
        guard status == .authorized else { return }
        let predicate = HKQuery.predicateForObjects(
            withMetadataKey: HKMetadataKeySyncIdentifier,
            allowedValues: [id.uuidString]
        )
        do {
            _ = try await store.deleteObjects(of: bodyMass, predicate: predicate)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// True if Health already holds a weight within 0.05 kg on the same calendar day,
    /// written by anything other than this entry. Used to avoid duplicating history
    /// that another app (or an earlier install) already put there.
    func hasSample(sameDayAs date: Date, kg: Double, excluding id: UUID) async -> Bool {
        let day = Calendar.current.dateInterval(of: .day, for: date)
            ?? DateInterval(start: date.addingTimeInterval(-43_200), duration: 86_400)
        let query = HKSampleQueryDescriptor(
            predicates: [.quantitySample(
                type: bodyMass,
                predicate: HKQuery.predicateForSamples(withStart: day.start, end: day.end)
            )],
            sortDescriptors: []
        )
        guard let samples = try? await query.result(for: store) else { return false }
        return samples.contains { sample in
            sample.metadata?[HKMetadataKeySyncIdentifier] as? String != id.uuidString
                && abs(sample.quantity.doubleValue(for: .gramUnit(with: .kilo)) - kg) < 0.05
        }
    }

    /// Most recent weight in Health from any source, in kg.
    func latestKg() async -> Double? {
        await refreshStatus()
        guard status == .authorized else { return nil }
        let query = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: bodyMass)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 1
        )
        let samples = try? await query.result(for: store)
        return samples?.first?.quantity.doubleValue(for: .gramUnit(with: .kilo))
    }

    /// A sideloaded build is re-signed with someone else's certificate. If that
    /// profile lacks HealthKit, every Health call fails, so check the embedded
    /// profile up front. With no profile (simulator) assume the entitlement is there.
    static var hasHealthKitEntitlement: Bool {
        let info = SigningInfo.current
        return info.signatureHealthKit ?? info.healthKit ?? true
    }
}

/// What the app was actually signed as, read from the embedded provisioning profile.
/// Sideloaders can change the bundle ID and capabilities, so this is shown in Settings.
struct SigningInfo {
    var bundleID = Bundle.main.bundleIdentifier ?? "?"
    var profileName: String?
    var profileAppID: String?
    var healthKit: Bool?
    var expires: Date?
    /// From the entitlements embedded in the app's own code signature. This is what
    /// iOS enforces; the profile only says what the certificate is allowed to grant.
    var signatureAppID: String?
    var signatureHealthKit: Bool?

    static let current: SigningInfo = {
        var info = SigningInfo()
        if let signed = signatureEntitlements() {
            info.signatureAppID = signed["application-identifier"] as? String
            info.signatureHealthKit = (signed["com.apple.developer.healthkit"] as? Bool) == true
        }
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any]
        else { return info }
        info.profileName = plist["Name"] as? String
        info.expires = plist["ExpirationDate"] as? Date
        let entitlements = plist["Entitlements"] as? [String: Any] ?? [:]
        info.profileAppID = entitlements["application-identifier"] as? String
        info.healthKit = (entitlements["com.apple.developer.healthkit"] as? Bool) == true
        return info
    }()

    /// The signature stores its entitlements as an XML plist inside the executable.
    /// Scan for plists from the end of the file and take the first one that looks
    /// like entitlements.
    private static func signatureEntitlements() -> [String: Any]? {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let open = Data("<?xml".utf8), close = Data("</plist>".utf8)
        var upper = data.endIndex
        while let end = data.range(of: close, options: .backwards, in: data.startIndex..<upper) {
            guard let start = data.range(of: open, options: .backwards, in: data.startIndex..<end.lowerBound)
            else { return nil }
            if end.upperBound - start.lowerBound < 65_536,
               let plist = try? PropertyListSerialization.propertyList(
                   from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
               plist.keys.contains(where: { $0 == "application-identifier" || $0.hasPrefix("com.apple.") }) {
                return plist
            }
            upper = start.lowerBound
        }
        return nil
    }
}
