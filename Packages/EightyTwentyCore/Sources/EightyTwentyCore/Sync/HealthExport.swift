import Foundation

/// What the app uploads to the claude.ai connector (`server/`): one row per day and every
/// workout, about four months of each. Replaced whole on every upload.
///
/// Health numbers only. No mood notes, gratitude, coach conversations or anything typed.
/// Times are local ISO 8601 with the offset ("2026-11-28T07:40:00-08:00"), so the server
/// can read the day straight off the string.
public struct HealthExport: Codable, Equatable, Sendable {
    public struct Day: Codable, Equatable, Sendable {
        public var date: String
        public var steps: Int?
        public var exerciseMinutes: Int?
        public var activeCalories: Int?
        public var workoutMinutes: Int?
        public var runMiles: Double?
        public var weightKg: Double?
        public var sleepHours: Double?
        public var sleepScore: Int?
        public var readiness: Int?
        public var hrvMs: Int?
        public var lowestHeartRate: Int?
        public var vo2Max: Double?

        var isEmpty: Bool {
            steps == nil && exerciseMinutes == nil && activeCalories == nil && workoutMinutes == nil && runMiles == nil
                && weightKg == nil && sleepHours == nil && sleepScore == nil && readiness == nil && hrvMs == nil
                && lowestHeartRate == nil && vo2Max == nil
        }
    }

    public struct Workout: Codable, Equatable, Sendable {
        public var start: String
        public var end: String
        public var name: String
        public var minutes: Int
        public var distanceMeters: Int?
    }

    public var generatedAt: String
    public var timeZone: String
    public var usesMiles: Bool
    public var days: [Day]
    public var workouts: [Workout]

    public static let historyDays = 120

    public init(now: Date, timeZone: TimeZone, usesMiles: Bool, sensors: [DayKey: SensorDay],
                workouts: [WorkoutSummary], runs: [RunEntry]) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = DayKey(date: now, calendar: calendar)
        let first = today.adding(days: -(Self.historyDays - 1))

        let stamp = ISO8601DateFormatter()
        stamp.timeZone = timeZone
        stamp.formatOptions = [.withInternetDateTime]

        var miles: [DayKey: Double] = [:]
        for run in runs where run.day >= first && run.day <= today { miles[run.day, default: 0] += run.miles }

        generatedAt = stamp.string(from: now)
        self.timeZone = timeZone.identifier
        self.usesMiles = usesMiles
        days = DayKey.range(from: first, through: today).compactMap { key in
            let s = sensors[key]
            let day = Day(
                date: key.rawValue,
                steps: s?.steps.map(Self.whole),
                exerciseMinutes: s?.exerciseMinutes.map(Self.whole),
                activeCalories: s?.bestActiveCalories.map(Self.whole),
                workoutMinutes: s?.workoutMinutes.flatMap { $0 > 0 ? Self.whole($0) : nil },
                runMiles: miles[key].map { Self.round($0, 2) },
                weightKg: s?.weightKilograms.map { Self.round($0, 2) },
                sleepHours: s?.sleepHours.map { Self.round($0, 2) },
                sleepScore: s?.sleepScore.map(Self.whole),
                readiness: s?.readinessScore.map(Self.whole),
                hrvMs: s?.averageHRV.map(Self.whole),
                lowestHeartRate: s?.lowestHeartRate.map(Self.whole),
                vo2Max: s?.vo2Max.map { Self.round($0, 1) }
            )
            return day.isEmpty ? nil : day
        }
        let firstDate = first.startDate(in: calendar)
        self.workouts = workouts
            .filter { $0.start >= firstDate && $0.start <= now }
            .sorted { $0.start < $1.start }
            .map { workout in
                Workout(start: stamp.string(from: workout.start), end: stamp.string(from: workout.end), name: workout.name,
                        minutes: Self.whole(workout.minutes), distanceMeters: workout.distanceMeters.map(Self.whole))
            }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    private static func whole(_ value: Double) -> Int { Int(value.rounded()) }
    private static func round(_ value: Double, _ places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }
}
