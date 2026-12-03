import Foundation
import EightyTwentyCore

/// UserDefaults keys for `@AppStorage`, in one place.
enum PrefKey {
    static let usesMiles = "usesMiles"
    static let meditationMinutes = "meditationMinutes"
    static let meditationBellMinutes = "meditationBellMinutes"
    /// Nap alarm length, and the nap in progress (a JSON `Nap`) while you sleep.
    static let napMinutes = "napMinutes"
    static let napInProgress = "napInProgress"
    static let moodReminderOn = "moodReminderOn"
    static let moodReminderMinutes = "moodReminderMinutes"
    static let gratitudeReminderOn = "gratitudeReminderOn"
    static let gratitudeReminderMinutes = "gratitudeReminderMinutes"
    static let windDownOn = "windDownOn"
    static let bedtimeMinutes = "bedtimeMinutes"
    static let windDownLeadMinutes = "windDownLeadMinutes"
    static let morningBriefOn = "morningBriefOn"
    /// Day (yyyy-MM-dd) the morning brief was last sent or made unnecessary.
    static let morningBriefDay = "morningBriefDay"
    /// Work hours, minutes since midnight. The coach plans around them.
    static let workStartMinutes = "workStartMinutes"
    static let workEndMinutes = "workEndMinutes"
    static let workWeekdaysOnly = "workWeekdaysOnly"
    /// "Energy right now", 1-5 (0 = not rated), and when, as seconds since 1970.
    /// Counts for `RankingSignals.currentEnergyWindow`.
    static let energyNow = "energyNow"
    static let energyNowAt = "energyNowAt"
    /// Running plan: first Monday (yyyy-MM-dd) and that week's miles. Empty until set up.
    static let runPlanStart = "runPlanStart"
    static let runPlanStartMiles = "runPlanStartMiles"
    /// JSON [yyyy-MM-dd: green/yellow/red], one per run day.
    static let runCheckIns = "runCheckIns"
    static let trainingGoal = "trainingGoal"
    /// What the recorder records when you open it: "auto" (run or walk picked from your
    /// pace), "run" or "walk". A new key, so auto is where everyone starts.
    static let recordChoice = "recordChoice"
    /// JSON `PaceHistory`: past recordings' speeds, which your run and walk paces are learned from.
    static let paceHistory = "paceHistory"
    /// Set once your recorded runs and walks in Apple Health have gone into `paceHistory`.
    static let paceHistoryImported = "paceHistoryImported"
    /// Distance updates while recording: every this many miles or km (0 = off), and
    /// whether they're read out loud as well as shown.
    static let cueEvery = "cueEvery"
    static let cueSpeak = "cueSpeak"
    /// What's read out at each mark (`DistanceCues.Spoken`): distance, time, average pace,
    /// last interval's pace. The notification always shows it all.
    static let cueSayDistance = "cueSayDistance"
    static let cueSayTime = "cueSayTime"
    static let cueSayAverage = "cueSayAverage"
    static let cueSayLast = "cueSayLast"
    /// Says "Running", "Walking" or "Stopped" out loud when the recorder's read of you changes.
    static let gaitCallouts = "gaitCallouts"
    /// Run map: whether every path is drawn or just the researched routes, and the route
    /// you picked to run (stays on the map while you record).
    static let showTrails = "showTrails"
    static let followedRoute = "followedRoute"
    /// What you want the coach to know (history, goals). Sent with each chat, never logged.
    static let coachNotes = "coachNotes"
    /// Coach answers read out loud: speed (1, 1.5 or 2) and the ElevenLabs voice.
    static let readAloudSpeed = "readAloudSpeed"
    static let readAloudVoice = "readAloudVoice"
    static let readAloudVoiceName = "readAloudVoiceName"
    /// Your weight in kg (0 = not set), for the calories in runs and walks you record.
    static let weightKilograms = "weightKilograms"
    /// The day of the last Apple Health weigh-in copied into `weightKilograms`.
    static let healthWeightDay = "healthWeightDay"

    /// Registered at launch so `@AppStorage` defaults and direct UserDefaults reads agree.
    static let defaults: [String: Any] = [
        moodReminderOn: false,
        moodReminderMinutes: 13 * 60,
        gratitudeReminderOn: false,
        gratitudeReminderMinutes: 21 * 60,
        // You asked for these two, so they start on.
        windDownOn: true,
        bedtimeMinutes: 22 * 60 + 15,
        windDownLeadMinutes: 45,
        morningBriefOn: true,
        meditationMinutes: 10,
        meditationBellMinutes: 0,
        napMinutes: 15,
        workStartMinutes: 6 * 60,
        workEndMinutes: 16 * 60,
        workWeekdaysOnly: true,
        cueEvery: 1.0,
        cueSpeak: true,
        // 190 lb, what you told me. Change it in Settings.
        weightKilograms: 190 * Units.kilogramsPerPound,
        cueSayDistance: true,
        cueSayTime: true,
        cueSayAverage: true,
        cueSayLast: true,
        gaitCallouts: true,
        showTrails: true,
    ]

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: defaults)
    }
}

enum Units {
    static var defaultUsesMiles: Bool {
        Locale.current.measurementSystem == .us || Locale.current.measurementSystem == .uk
    }

    static func meters(usesMiles: Bool) -> Double { usesMiles ? 1609.344 : 1000 }
    static func label(usesMiles: Bool) -> String { usesMiles ? "mi" : "km" }

    static let kilogramsPerPound = 0.45359237

    /// Your weight from Settings. Nil until you set it, and recordings go to Health without calories.
    static var bodyKilograms: Double? {
        let kilograms = UserDefaults.standard.double(forKey: PrefKey.weightKilograms)
        return kilograms > 0 ? kilograms : nil
    }

    /// A newer weigh-in in Apple Health replaces the weight in Settings. One you type in
    /// yourself stays until the next weigh-in.
    static func adoptHealthWeight(_ kilograms: Double, on day: DayKey) {
        let defaults = UserDefaults.standard
        guard day >= DayKey(date: .now).adding(days: -30) else { return }
        if let last = DayKey(defaults.string(forKey: PrefKey.healthWeightDay) ?? ""), day <= last { return }
        defaults.set(kilograms, forKey: PrefKey.weightKilograms)
        defaults.set(day.rawValue, forKey: PrefKey.healthWeightDay)
        Log.health.info("Weight updated from an Apple Health weigh-in")
    }
}

extension Date {
    /// Minutes since midnight <-> a Date today, for time pickers.
    static func todayAt(minutes: Int) -> Date {
        Calendar.current.startOfDay(for: .now).addingTimeInterval(TimeInterval(minutes * 60))
    }

    var minutesSinceMidnight: Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: self)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }
}

/// "10:15 PM" style, from minutes since midnight.
func clockString(minutes: Int) -> String {
    Date.todayAt(minutes: minutes).formatted(date: .omitted, time: .shortened)
}
