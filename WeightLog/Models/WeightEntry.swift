import Foundation
import SwiftData

/// One logged weight. Shaped for server sync later: stable UUID, `updatedAt` for
/// last-write-wins, and `deletedAt` as a tombstone instead of a hard delete.
@Model
final class WeightEntry {
    @Attribute(.unique) var id: UUID
    var kg: Double
    var date: Date
    var updatedAt: Date
    var deletedAt: Date?
    /// True once the sample has been written to Apple Health.
    var inHealth: Bool

    init(id: UUID = UUID(), kg: Double, date: Date = .now) {
        self.id = id
        self.kg = kg
        self.date = date
        self.updatedAt = .now
        self.deletedAt = nil
        self.inHealth = false
    }
}
