import Foundation
import SwiftData

/// One logged weight. Shaped for server sync: stable UUID, `updatedAt` for
/// last-write-wins, and `deletedAt` as a tombstone instead of a hard delete.
@Model
final class WeightEntry {
    @Attribute(.unique) var id: UUID
    var kg: Double
    var date: Date
    var updatedAt: Date
    var deletedAt: Date?
    /// True once Apple Health holds this weight (written by us, or already there).
    var inHealth: Bool
    /// The `updatedAt` the server last confirmed. Nil or older means a change is waiting to go up.
    var syncedAt: Date?

    init(id: UUID = UUID(), kg: Double, date: Date = .now) {
        self.id = id
        self.kg = kg
        self.date = date
        self.updatedAt = .now
        self.deletedAt = nil
        self.inHealth = false
        self.syncedAt = nil
    }

    var needsPush: Bool { syncedAt.map { updatedAt > $0 } ?? true }
}
