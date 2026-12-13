import Foundation
import Observation
import Security
import SwiftData
import UIKit

/// Two-way sync with the Weight Log server on the tower, modelled on openGym:
/// pair once with a one-time code from the server's page, keep the bearer token in
/// the Keychain, then exchange changes. Each entry carries `updatedAt`; the newer
/// side wins. After every sync, Apple Health is brought in line with the entries.
@MainActor
@Observable
final class ServerSync {
    enum State: Equatable {
        case notPaired
        case idle
        case syncing
        case failed(String)
    }

    static let defaultURL = "https://tower.taild152e4.ts.net:8531"

    private(set) var state: State = .notPaired
    private(set) var lastSync: Date?
    private(set) var lastSummary: String?
    var serverURL: String {
        didSet { UserDefaults.standard.set(serverURL, forKey: Keys.url) }
    }

    private enum Keys {
        static let url = "server.url"
        static let cursor = "server.cursor"
        static let lastSync = "server.lastSync"
        static let token = "server.token"
    }

    private var cursor: Int {
        get { UserDefaults.standard.integer(forKey: Keys.cursor) }
        set { UserDefaults.standard.set(newValue, forKey: Keys.cursor) }
    }

    var isPaired: Bool { Keychain.read(Keys.token) != nil }

    init() {
        serverURL = UserDefaults.standard.string(forKey: Keys.url) ?? Self.defaultURL
        lastSync = UserDefaults.standard.object(forKey: Keys.lastSync) as? Date
        state = isPaired ? .idle : .notPaired
    }

    // MARK: Pairing

    func pair(code: String) async -> Bool {
        state = .syncing
        do {
            let body = ["code": code, "name": UIDevice.current.name]
            let (data, status) = try await request("/api/pair/redeem", body: body, token: nil)
            guard status == 200,
                  let token = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["token"] as? String
            else {
                state = .failed(status == 403 ? "The code is wrong or expired. Make a new one." : "Server answered HTTP \(status).")
                return false
            }
            guard Keychain.write(Keys.token, token) else {
                state = .failed("Could not save the pairing in the Keychain. Nothing was stored.")
                return false
            }
            cursor = 0   // a new pairing pulls everything
            state = .idle
            return true
        } catch {
            state = .failed(Self.describe(error))
            return false
        }
    }

    func disconnect() {
        Keychain.delete(Keys.token)
        cursor = 0
        state = .notPaired
        lastSummary = nil
    }

    // MARK: Sync

    func sync(context: ModelContext, health: HealthKitBridge) async {
        guard let token = Keychain.read(Keys.token) else { state = .notPaired; return }
        guard state != .syncing else { return }
        state = .syncing
        do {
            let all = try context.fetch(FetchDescriptor<WeightEntry>())
            let pending = all.filter(\.needsPush)
            let allCheckIns = try context.fetch(FetchDescriptor<CheckIn>())
            let pendingCheckIns = allCheckIns.filter(\.needsPush)
            let body: [String: Any] = ["since": cursor, "changes": pending.map(Wire.encode),
                                       "checkins": pendingCheckIns.map(Wire.encode)]
            let (data, status) = try await request("/api/sync", body: body, token: token)
            if status == 401 {
                state = .failed("The server no longer accepts this phone. Pair again.")
                Keychain.delete(Keys.token)
                return
            }
            guard status == 200 else { state = .failed("Server answered HTTP \(status)."); return }
            let reply = try JSONDecoder().decode(Wire.Reply.self, from: data)

            for entry in pending { entry.syncedAt = entry.updatedAt }
            for checkIn in pendingCheckIns { checkIn.syncedAt = checkIn.updatedAt }
            let pulledCheckIns = Self.apply(reply.checkins ?? [], to: allCheckIns, context: context)
            var byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var pulled = 0
            for change in reply.changes {
                guard let id = UUID(uuidString: change.id),
                      let date = Wire.date(change.date), let updated = Wire.date(change.updatedAt) else { continue }
                let deleted = change.deletedAt.flatMap(Wire.date)
                if let local = byID[id] {
                    // Keep the local copy if it is as new or newer (it just went up anyway).
                    guard updated > local.updatedAt.addingTimeInterval(0.001) else { continue }
                    if local.kg != change.kg || abs(local.date.timeIntervalSince(date)) > 0.5 {
                        local.inHealth = false   // rewrite in Health with a higher sync version
                    }
                    local.kg = change.kg
                    local.date = date
                    local.deletedAt = deleted
                    local.updatedAt = updated
                    local.syncedAt = updated
                } else {
                    let entry = WeightEntry(id: id, kg: change.kg, date: date)
                    entry.updatedAt = updated
                    entry.deletedAt = deleted
                    entry.syncedAt = updated
                    context.insert(entry)
                    byID[id] = entry
                }
                pulled += 1
            }
            try context.save()
            cursor = reply.cursor
            lastSync = .now
            UserDefaults.standard.set(lastSync, forKey: Keys.lastSync)

            // The server exchange is done: say so before Apple Health, which can be slow.
            let counts = "Sent \(pending.count + pendingCheckIns.count), received \(pulled + pulledCheckIns)"
            lastSummary = counts
            state = .idle
            let written = await reconcileHealth(entries: Array(byID.values), health: health)
            try? context.save()
            await reconcileCheckIns(context: context, health: health)
            lastSummary = "\(counts), Health \(written)"
        } catch {
            state = .failed(Self.describe(error))
        }
    }

    /// Merges check-ins from the server: the newer `updatedAt` wins for the whole check-in.
    private static func apply(_ changes: [Wire.CheckIn], to local: [CheckIn], context: ModelContext) -> Int {
        var byID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var pulled = 0
        for change in changes {
            guard let id = UUID(uuidString: change.id), let taken = Wire.date(change.takenAt),
                  let updated = Wire.date(change.updatedAt) else { continue }
            let deleted = change.deletedAt.flatMap(Wire.date)
            if let mine = byID[id] {
                guard updated > mine.updatedAt.addingTimeInterval(0.001) else { continue }
                mine.takenAt = taken
                mine.body = change.body
                mine.deletedAt = deleted
                mine.updatedAt = updated
                mine.syncedAt = updated
            } else {
                let c = CheckIn(id: id, takenAt: taken, body: change.body)
                c.updatedAt = updated
                c.deletedAt = deleted
                c.syncedAt = updated
                context.insert(c)
                byID[id] = c
            }
            pulled += 1
        }
        return pulled
    }

    /// Makes Apple Health match the check-ins. Runs after every sync and after a local save,
    /// paired or not. Never prompts: a check-in Health did not take is retried next time.
    func reconcileCheckIns(context: ModelContext, health: HealthKitBridge) async {
        guard let all = try? context.fetch(FetchDescriptor<CheckIn>()),
              all.contains(where: { c in
                  c.deletedAt == nil ? c.healthVersion != Wire.version(c.updatedAt) : c.healthVersion != nil
              }),
              await health.canWriteCheckIns() else { return }
        for c in all {
            let version = Wire.version(c.updatedAt)
            if c.deletedAt != nil {
                if c.healthVersion != nil {
                    await health.deleteCheckIn(id: c.id)
                    c.healthVersion = nil
                }
            } else if c.healthVersion != version {
                if await health.writeCheckIn(id: c.id, takenAt: c.takenAt, body: c.body, version: version) {
                    c.healthVersion = version
                }
            }
        }
        try? context.save()
    }

    /// Makes Apple Health match the entries: write the missing ones, remove deleted ones.
    /// A weight Health already has for that day (from another app, or an earlier install)
    /// is adopted instead of written twice.
    private func reconcileHealth(entries: [WeightEntry], health: HealthKitBridge) async -> Int {
        await health.refreshStatus()
        guard health.status == .authorized else { return 0 }
        var changed = 0
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            if entry.deletedAt != nil {
                if entry.inHealth {
                    await health.delete(id: entry.id)
                    entry.inHealth = false
                    changed += 1
                }
            } else if !entry.inHealth {
                if await health.hasSample(sameDayAs: entry.date, kg: entry.kg, excluding: entry.id) {
                    entry.inHealth = true
                } else if await health.save(id: entry.id, kg: entry.kg, date: entry.date,
                                            version: Wire.version(entry.updatedAt)) {
                    entry.inHealth = true
                    changed += 1
                }
            }
        }
        return changed
    }

    // MARK: HTTP

    private func request(_ path: String, body: Any, token: String?) async throws -> (Data, Int) {
        let base = serverURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + path), url.scheme == "https" || url.scheme == "http" else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func describe(_ error: Error) -> String {
        guard let url = error as? URLError else { return error.localizedDescription }
        switch url.code {
        case .badURL: return "The server address is not a valid URL."
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .timedOut, .networkConnectionLost:
            return "Server not reachable. Is Tailscale on?"
        default: return url.localizedDescription
        }
    }
}

/// The JSON shape the server speaks.
enum Wire {
    struct Entry: Decodable {
        let id: String
        let kg: Double
        let date: String
        let updatedAt: String
        let deletedAt: String?
    }

    struct CheckIn: Decodable {
        let id: String
        let takenAt: String
        let updatedAt: String
        let deletedAt: String?
        let body: CheckInBody
    }

    struct Reply: Decodable {
        let cursor: Int
        let changes: [Entry]
        /// Absent from a server older than 0.2.
        let checkins: [CheckIn]?
    }

    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func string(_ date: Date) -> String { formatter.string(from: date) }
    static func date(_ text: String) -> Date? { formatter.date(from: text) }

    /// Health replaces a sample with the same sync identifier only for a higher version.
    static func version(_ updatedAt: Date) -> Int { Int(updatedAt.timeIntervalSince1970 * 1000) }

    @MainActor
    static func encode(_ e: WeightEntry) -> [String: Any] {
        var out: [String: Any] = [
            "id": e.id.uuidString, "kg": e.kg,
            "date": string(e.date), "updatedAt": string(e.updatedAt),
        ]
        out["deletedAt"] = e.deletedAt.map(string) ?? NSNull()
        return out
    }

    @MainActor
    static func encode(_ c: WeightLog.CheckIn) -> [String: Any] {
        let body = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(c.body))) ?? [:]
        return [
            "id": c.id.uuidString, "takenAt": string(c.takenAt), "updatedAt": string(c.updatedAt),
            "deletedAt": c.deletedAt.map(string) ?? NSNull(), "body": body,
        ]
    }
}

/// Minimal Keychain wrapper for the bearer token (this device only, after first unlock).
enum Keychain {
    private static let service = "dev.miniapps.weightlog.server"

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    static func read(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func write(_ key: String, _ value: String) -> Bool {
        delete(key)
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}
