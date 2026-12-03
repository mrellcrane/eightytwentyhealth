import XCTest
@testable import EightyTwentyCore

final class HealthExportTests: XCTestCase {
    private let zone = TimeZone(identifier: "America/Los_Angeles")!
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }
    private let today = DayKey(year: 2026, month: 12, day: 2)!
    private var now: Date { today.startDate(in: calendar).addingTimeInterval(18 * 3600) }

    private func export(sensors: [DayKey: SensorDay] = [:], workouts: [WorkoutSummary] = [],
                        runs: [RunEntry] = []) -> HealthExport {
        HealthExport(now: now, timeZone: zone, usesMiles: true, sensors: sensors, workouts: workouts, runs: runs)
    }

    func testDaysCarryTheNumbersAndSkipEmptyOnes() {
        var day = SensorDay(day: today.adding(days: -1))
        day.healthKitSteps = 10_412.4
        day.exerciseMinutes = 41.6
        day.activeCalories = 400
        day.healthKitActiveCalories = 523.2
        day.weightKilograms = 85.004
        day.sleepSeconds = 7.25 * 3600
        day.readinessScore = 81
        day.averageHRV = 47.6
        let empty = SensorDay(day: today.adding(days: -2))

        let out = export(sensors: [day.day: day, empty.day: empty],
                         runs: [RunEntry(day: day.day, miles: 2), RunEntry(day: day.day, miles: 1.111)])
        XCTAssertEqual(out.days.count, 1, "A day with nothing in it isn't sent")
        let row = out.days[0]
        XCTAssertEqual(row.date, "2026-12-01")
        XCTAssertEqual(row.steps, 10_412)
        XCTAssertEqual(row.exerciseMinutes, 42)
        XCTAssertEqual(row.activeCalories, 523, "Apple's calories over Oura's")
        XCTAssertEqual(row.weightKg, 85)
        XCTAssertEqual(row.sleepHours, 7.25)
        XCTAssertEqual(row.readiness, 81)
        XCTAssertEqual(row.hrvMs, 48)
        XCTAssertEqual(row.runMiles, 3.11)
        XCTAssertNil(row.sleepScore)
    }

    func testWorkoutsAreLocalTimesWithinTheWindow() {
        let start = today.adding(days: -4).startDate(in: calendar).addingTimeInterval(7 * 3600 + 40 * 60)
        let lift = WorkoutSummary(start: start, end: start.addingTimeInterval(52 * 60), name: "Strength training", isStrength: true)
        let old = WorkoutSummary(start: start.addingTimeInterval(-200 * 86400), end: start.addingTimeInterval(-200 * 86400 + 600),
                                 name: "Yoga")
        let run = WorkoutSummary(start: now.addingTimeInterval(-3600), end: now.addingTimeInterval(-1600), name: "Run",
                                 distanceMeters: 5012.6)

        let out = export(workouts: [run, old, lift])
        XCTAssertEqual(out.workouts.map(\.name), ["Strength training", "Run"], "Oldest first; past the window left out")
        XCTAssertEqual(out.workouts[0].start, "2026-11-28T07:40:00-08:00")
        XCTAssertEqual(out.workouts[0].minutes, 52)
        XCTAssertEqual(out.workouts[1].distanceMeters, 5013)
        XCTAssertEqual(out.timeZone, "America/Los_Angeles")
        XCTAssertEqual(out.generatedAt, "2026-12-02T18:00:00-08:00")
    }

    func testEncodesWithoutNullsTheServerReads() throws {
        var day = SensorDay(day: today)
        day.healthKitSteps = 900
        let json = String(decoding: try export(sensors: [today: day]).encoded(), as: UTF8.self)
        XCTAssertTrue(json.contains(#""days":[{"date":"2026-12-02","steps":900}]"#), json)
        XCTAssertTrue(json.contains(#""workouts":[]"#))
        XCTAssertTrue(json.contains(#""usesMiles":true"#))
    }
}
