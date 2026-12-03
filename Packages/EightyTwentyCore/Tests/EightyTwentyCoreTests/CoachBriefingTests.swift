import XCTest
@testable import EightyTwentyCore

final class CoachBriefingTests: XCTestCase {
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private let today = DayKey(year: 2026, month: 10, day: 16)!

    private func snapshot(plan: RunningPlan?, notes: String = "", withData: Bool = true) -> CoachBriefing.Snapshot {
        var sensors: [DayKey: SensorDay] = [:]
        var runs: [RunEntry] = []
        var walks: [RunEntry] = []
        if withData {
            var sensor = SensorDay(day: today)
            sensor.readinessScore = 78
            sensor.averageHRV = 47.6
            sensor.bedtimeStart = today.startDate(in: Self.utc).addingTimeInterval(-90 * 60)
            sensors[today] = sensor
            runs = [RunEntry(day: today.adding(days: -2), miles: 4.5)]
            walks = [RunEntry(day: today, miles: 2.1), RunEntry(day: today.adding(days: -1), miles: 0)]
        }
        return CoachBriefing.Snapshot(
            now: today.startDate(in: Self.utc).addingTimeInterval(9 * 3600), calendar: Self.utc, bars: [],
            sensors: sensors, reports: [:], activities: [today: [.meditation, .workout]], runs: runs,
            walks: walks, checkIns: [today.adding(days: -2): .green], plan: plan, strengthDays: [today.adding(days: -1)],
            patterns: [], notes: notes
        )
    }

    private func workout(daysAgo: Int, hour: Int = 7, name: String, minutes: Double = 45, strength: Bool = false,
                         meters: Double? = nil) -> WorkoutSummary {
        let start = today.adding(days: -daysAgo).startDate(in: Self.utc).addingTimeInterval(Double(hour) * 3600)
        return WorkoutSummary(start: start, end: start.addingTimeInterval(minutes * 60), name: name, isStrength: strength,
                              distanceMeters: meters)
    }

    func testPromptListsWorkoutsFromHealth() {
        var snap = snapshot(plan: nil)
        snap.workouts = [
            workout(daysAgo: 30, name: "Cycling"),
            workout(daysAgo: 12, name: "Yoga", minutes: 30),
            workout(daysAgo: 5, hour: 8, name: "Strength training", minutes: 52, strength: true),
            workout(daysAgo: 1, name: "Run", minutes: 34, meters: 5000),
        ]
        let prompt = CoachBriefing.systemPrompt(snap)
        XCTAssertTrue(prompt.contains("## Workouts from Apple Health"))
        XCTAssertTrue(prompt.contains("Most recent: yesterday (2026-10-15). 3 in the last 30 days, 2 in the last 7."),
                      "30 days back is outside the window")
        XCTAssertTrue(prompt.contains("2026-10-15 (Thu) 7:00 AM: Run, 34 min, 3.1 mi"))
        XCTAssertTrue(prompt.contains("2026-10-11 (Sun) 8:00 AM: Strength training, 52 min"))
        XCTAssertFalse(prompt.contains("Cycling"))
        let newest = prompt.range(of: "Run, 34 min")!.lowerBound
        let oldest = prompt.range(of: "Yoga, 30 min")!.lowerBound
        XCTAssertLessThan(newest, oldest, "Newest first")
    }

    func testPromptSaysWhenHealthHasNoWorkouts() {
        let prompt = CoachBriefing.systemPrompt(snapshot(plan: nil))
        XCTAssertTrue(prompt.contains("None found. That can also mean Health access is off"))
        XCTAssertFalse(prompt.contains("Most recent:"))
        XCTAssertTrue(CoachBriefing.instructions.contains("Read the Workouts section"))
    }

    func testOverlappingWorkoutsAreOneSession() {
        let watch = workout(daysAgo: 2, name: "Strength training", minutes: 50, strength: true)
        let oura = workout(daysAgo: 2, name: "Workout", minutes: 44)
        let later = workout(daysAgo: 2, hour: 18, name: "Walking", minutes: 20)
        XCTAssertEqual(WorkoutSummary.distinct([oura, later, watch]), [watch, later])
    }

    func testPromptCarriesAppleActivityAndWeight() {
        var snap = snapshot(plan: nil)
        var day = snap.sensors[today]!
        day.exerciseMinutes = 41.6
        day.activeCalories = 380
        day.healthKitActiveCalories = 512
        day.weightKilograms = 85
        snap.sensors[today] = day
        var earlier = SensorDay(day: today.adding(days: -30))
        earlier.weightKilograms = 86.5
        snap.sensors[earlier.day] = earlier

        let prompt = CoachBriefing.systemPrompt(snap)
        XCTAssertTrue(prompt.contains("exercise 42 min, active 512 cal, weight 187.4 lb"), "Apple's calories win over Oura's")
        XCTAssertTrue(prompt.contains("## Weight (Apple Health)\nLatest: 187.4 lb on 2026-10-16; 190.7 lb on 2026-09-16 (-3.3 lb). 2 weigh-ins in the last 90 days."))
    }

    func testNoWeightNoWeightSection() {
        XCTAssertFalse(CoachBriefing.systemPrompt(snapshot(plan: nil)).contains("## Weight"))
    }

    func testLinksRoundTrip() {
        for link in CoachLink.allCases {
            XCTAssertEqual(CoachLink(url: link.url), link)
        }
        XCTAssertNil(CoachLink(url: URL(string: "https://pubmed.ncbi.nlm.nih.gov/123")!), "Research links open in Safari")
        XCTAssertNil(CoachLink(url: URL(string: "eightytwenty://oauth/oura")!), "The Oura callback isn't a coach link")
        XCTAssertEqual(CoachLink.addRun.url.absoluteString, "eightytwenty://app/add-run")
    }

    func testPromptCarriesTheData() {
        let plan = RunningPlan(start: DayKey(year: 2026, month: 10, day: 19)!, startMiles: 11)
        let prompt = CoachBriefing.systemPrompt(snapshot(plan: plan, notes: "Goal: a half marathon next spring."))
        XCTAssertTrue(prompt.contains("[Running](eightytwenty://app/running)"))
        XCTAssertTrue(prompt.contains("## Now\nFriday, October 16, 2026, 9:00 AM."))
        XCTAssertTrue(prompt.contains("2026-10-16: readiness 78, bedtime 22:30, HRV 48 ms, logged meditation, strength"))
        XCTAssertTrue(prompt.contains("2026-10-14: ran 4.5 mi"))
        XCTAssertTrue(prompt.contains("Plan starts the week of 2026-10-19 at 11 mi."))
        XCTAssertTrue(prompt.contains("No running until your plan starts Mon Oct 19."))
        XCTAssertTrue(prompt.contains("Coming weeks if each goes green: week of 2026-10-19: 11 mi (3.5/3.5/4); week of 2026-10-26: 12 mi"))
        XCTAssertTrue(prompt.contains("Runs, last 28 days: 2026-10-14: 4.5 mi, felt green."))
        XCTAssertTrue(prompt.contains("never count toward the plan or its weekly limits"))
        XCTAssertTrue(prompt.contains("Walks, last 28 days: 2026-10-16: 2.1 mi; 2026-10-15: walk."))
        XCTAssertTrue(prompt.contains("## Gym (strength sessions, last 28 days)\n2026-10-15"))
        XCTAssertTrue(prompt.contains("Strength: "), "One suggestion per goal")
        XCTAssertTrue(prompt.hasSuffix("## In their own words (history, goals, anything they want you to know)\nGoal: a half marathon next spring."))
    }

    func testEmptyAppStillBuilds() {
        let prompt = CoachBriefing.systemPrompt(snapshot(plan: nil, withData: false))
        XCTAssertTrue(prompt.contains("2026-10-15: no data"))
        XCTAssertTrue(prompt.contains("No running plan set up yet."))
        XCTAssertTrue(prompt.contains("No runs in the last 28 days."))
        XCTAssertTrue(prompt.contains("Walks, last 28 days: none logged."))
        XCTAssertTrue(prompt.contains("Not enough data yet: a pair needs 21 days."))
        XCTAssertFalse(prompt.contains("In their own words"), "No notes, no section")
    }
}
