import Foundation

/// A workout from Apple Health, from any app or a watch, as the coach reads it.
/// Only what the coach needs: when, what kind, how long, how far.
public struct WorkoutSummary: Equatable, Sendable {
    public var start: Date
    public var end: Date
    /// "Strength training", "Cycling", "Run".
    public var name: String
    /// Lifting and the like: counts as a gym day for the training suggestions.
    public var isStrength: Bool
    public var distanceMeters: Double?

    public init(start: Date, end: Date, name: String, isStrength: Bool = false, distanceMeters: Double? = nil) {
        self.start = start
        self.end = max(start, end)
        self.name = name
        self.isStrength = isStrength
        self.distanceMeters = distanceMeters
    }

    public var minutes: Double { end.timeIntervalSince(start) / 60 }

    /// One workout from each group whose times overlap, the longest: a watch and the Oura
    /// app both saving the same session through Health is one session, not two.
    public static func distinct(_ items: [WorkoutSummary]) -> [WorkoutSummary] {
        Overlap.distinct(items, span: { Overlap.Span(start: $0.start, end: $0.end) }, size: { $0.minutes })
    }

    /// "Strength training, 52 min" or "Run, 34 min, 3.1 mi".
    func line(usesMiles: Bool = true) -> String {
        var parts = [name]
        if minutes >= 1 { parts.append("\(Int(minutes.rounded())) min") }
        if let meters = distanceMeters, meters > 0 {
            let perUnit = usesMiles ? 1609.344 : 1000
            parts.append(String(format: "%.1f %@", meters / perUnit, usesMiles ? "mi" : "km"))
        }
        return parts.joined(separator: ", ")
    }
}
