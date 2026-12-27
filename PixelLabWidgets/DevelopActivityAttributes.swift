import ActivityKit
import Foundation

/// Shared Live Activity attributes for showing background RAW develop progress in Dynamic Island
/// and on the Lock Screen, with a completion animation before auto-dismissing.
struct DevelopActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var pending: Int
        var completed: Int
        var total: Int
        var isDone: Bool
        var status: String
    }

    var startedAt: Date = .now
}
