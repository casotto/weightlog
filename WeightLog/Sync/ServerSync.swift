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
            Keychain.write(Keys.token, token)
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
            let body: [String: Any] = ["since": cursor, "changes": pending.map(Wire.encode)]
            let (data, status) = try await request("/api/sync", body: body, token: token)
            if status == 401 {
                state = .failed("The server no longer accepts this phone. Pair again.")
                Keychain.delete(Keys.token)
                return
            }
            guard status == 200 else { state = .failed("Server answered HTTP \(status)."); return }
            let reply = try JSONDecoder().decode(Wire.Reply.self, from: data)

            for entry in pending { entry.syncedAt = entry.updatedAt }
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

            let written = await reconcileHealth(entries: Array(byID.values), health: health)
            try? context.save()
            lastSummary = "Sent \(pending.count), received \(pulled), Health \(written)"
            state = .idle
        } catch {
            state = .failed(Self.describe(error))
        }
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

    struct Reply: Decodable {
        let cursor: Int
        let changes: [Entry]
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
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data {
            return String(data: data, encoding: .utf8)
        }
        return UserDefaults.standard.string(forKey: fallbackKey(key))
    }

    static func write(_ key: String, _ value: String) {
        delete(key)
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        // A re-signed sideload build can lack a usable keychain group; then keep the token
        // in the app's own sandbox rather than silently losing the pairing.
        if SecItemAdd(q as CFDictionary, nil) != errSecSuccess {
            UserDefaults.standard.set(value, forKey: fallbackKey(key))
        }
    }

    static func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackKey(key))
    }

    private static func fallbackKey(_ key: String) -> String { "keychain-fallback.\(key)" }
}
