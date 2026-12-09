import Foundation
import HealthKit
import CoreLocation
import EightyTwentyCore

struct HealthKitMood: Sendable {
    let uuid: UUID
    let date: Date
    let valence: Double
    let labels: [String]
}

/// A running workout from any app (Apple Fitness, this app's recorder).
struct HealthKitRun: Sendable {
    let uuid: UUID
    let start: Date
    let end: Date
    let meters: Double
}

struct HealthKitDailyExtras {
    var steps: [DayKey: Double] = [:]
    var vo2Max: [DayKey: Double] = [:]
    var mindfulMinutes: [DayKey: Double] = [:]
    var workoutMinutes: [DayKey: Double] = [:]
    var activeCalories: [DayKey: Double] = [:]
    var exerciseMinutes: [DayKey: Double] = [:]
    /// The day's last weigh-in.
    var weightKilograms: [DayKey: Double] = [:]
}

/// Reads from and writes to Apple Health.
///
/// Reading skips two kinds of source: the Oura app (we get Oura data straight
/// from its API, so counting its Health copy would double it) and this app
/// (those entries are already in our own store).
@MainActor
final class HealthKitService {
    let store = HKHealthStore()

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    private var readTypes: Set<HKObjectType> {
        [
            HKQuantityType(.stepCount),
            HKQuantityType(.vo2Max),
            HKCategoryType(.mindfulSession),
            HKObjectType.workoutType(),
            HKQuantityType(.distanceWalkingRunning),
            HKSampleType.stateOfMindType(),
            HKQuantityType(.activeEnergyBurned),
            HKQuantityType(.appleExerciseTime),
            HKQuantityType(.bodyMass),
        ]
    }

    private var shareTypes: Set<HKSampleType> {
        [
            HKSampleType.stateOfMindType(),
            HKCategoryType(.mindfulSession),
            HKObjectType.workoutType(),
            HKSeriesType.workoutRoute(),
            HKQuantityType(.distanceWalkingRunning),
            HKQuantityType(.activeEnergyBurned),
        ]
    }

    /// Whether recorded runs and walks can carry calories: Active Energy is allowed.
    var canWriteActiveEnergy: Bool {
        store.authorizationStatus(for: HKQuantityType(.activeEnergyBurned)) == .sharingAuthorized
    }

    /// True once iOS has shown the permission sheet for everything we use. After that,
    /// asking again shows nothing; changes happen in the Health app. (Whether you
    /// allowed *reading* is private by design, so "asked" is all we can know.)
    func hasAskedForAuthorization() async -> Bool {
        guard isAvailable else { return false }
        let status = try? await store.statusForAuthorizationRequest(toShare: shareTypes, read: readTypes)
        return status == .unnecessary
    }

    func requestAuthorization() async throws {
        guard isAvailable else { return }
        try await store.requestAuthorization(toShare: shareTypes, read: readTypes)
        Log.health.info("Authorization request finished")
    }

    // MARK: Reading

    func dailyExtras(from start: Date, to end: Date) async -> HealthKitDailyExtras {
        guard isAvailable else { return HealthKitDailyExtras() }
        var extras = HealthKitDailyExtras()
        // Each metric is best-effort: a denied permission just leaves that metric empty.
        extras.steps = (try? await dailySum(.stepCount, unit: .count(), from: start, to: end)) ?? [:]
        // Our own recordings count here: the statistics query keeps a watch and this app
        // from adding up on the same run.
        extras.activeCalories = (try? await dailySum(.activeEnergyBurned, unit: .kilocalorie(), from: start, to: end,
                                                     includeOwn: true)) ?? [:]
        extras.exerciseMinutes = (try? await dailySum(.appleExerciseTime, unit: .minute(), from: start, to: end)) ?? [:]
        extras.vo2Max = (try? await dailyLatest(.vo2Max, unit: HKUnit(from: "ml/kg*min"), from: start, to: end)) ?? [:]
        extras.weightKilograms = (try? await dailyLatest(.bodyMass, unit: .gramUnit(with: .kilo), from: start, to: end)) ?? [:]
        extras.mindfulMinutes = (try? await dailyDurationMinutes(of: HKCategoryType(.mindfulSession), from: start, to: end)) ?? [:]
        extras.workoutMinutes = (try? await dailyDurationMinutes(of: HKObjectType.workoutType(), from: start, to: end)) ?? [:]
        return extras
    }

    /// Running workouts with their distance, from every app including this one: the
    /// running plan dedupes against our own log by Health UUID, and counts runs that
    /// overlap in time (a watch and this app on the same run) once (`TrainingInput`).
    func runs(from start: Date, to end: Date) async -> [HealthKitRun] {
        guard isAvailable else { return [] }
        let workouts = (try? await samples(of: HKObjectType.workoutType(), from: start, to: end)) ?? []
        let distance = HKQuantityType(.distanceWalkingRunning)
        return workouts.compactMap { sample in
            guard let workout = sample as? HKWorkout, workout.workoutActivityType == .running else { return nil }
            let meters = workout.statistics(for: distance)?.sumQuantity()?.doubleValue(for: .meter())
                ?? workout.totalDistance?.doubleValue(for: .meter())
            guard let meters, meters > 0 else { return nil }
            return HealthKitRun(uuid: workout.uuid, start: workout.startDate, end: workout.endDate, meters: meters)
        }
    }

    /// Every workout in Health, of any kind, from every app and the watch, for the coach.
    /// Sessions saved twice (a watch and the Oura app) overlap in time and count once.
    func workouts(from start: Date, to end: Date) async -> [WorkoutSummary] {
        guard isAvailable else { return [] }
        let found = (try? await samples(of: HKObjectType.workoutType(), from: start, to: end)) ?? []
        let distance = HKQuantityType(.distanceWalkingRunning)
        let all = found.compactMap { sample -> WorkoutSummary? in
            guard let workout = sample as? HKWorkout else { return nil }
            let type = workout.workoutActivityType
            let meters = workout.statistics(for: distance)?.sumQuantity()?.doubleValue(for: .meter())
                ?? workout.totalDistance?.doubleValue(for: .meter())
            return WorkoutSummary(start: workout.startDate, end: workout.endDate, name: type.coachName,
                                  isStrength: type.isStrength, distanceMeters: meters.flatMap { $0 > 0 ? $0 : nil })
        }
        return WorkoutSummary.distinct(all)
    }

    /// The runs and walks this app recorded, each with the distance samples saved with it
    /// (10 seconds of moving each, for recordings since late October 2026), so the run/walk
    /// detection can learn your paces from what you've already recorded.
    func recordedDistances(from start: Date, to end: Date) async -> [(start: Date, samples: [DistanceSample])] {
        guard isAvailable else { return [] }
        let workouts = (try? await samples(of: HKObjectType.workoutType(), from: start, to: end, sources: [HKSource.default()])) ?? []
        var recordings: [(start: Date, samples: [DistanceSample])] = []
        for case let workout as HKWorkout in workouts
        where workout.workoutActivityType == .running || workout.workoutActivityType == .walking {
            let distances = (try? await samples(of: HKQuantityType(.distanceWalkingRunning),
                                                matching: HKQuery.predicateForObjects(from: workout))) ?? []
            let copies = distances.compactMap { $0 as? HKQuantitySample }.map {
                DistanceSample(start: $0.startDate, end: $0.endDate, meters: $0.quantity.doubleValue(for: .meter()))
            }
            recordings.append((start: workout.startDate, samples: copies))
        }
        return recordings
    }

    /// Moods you logged in Apple's Health app (or another app), for import.
    func externalMoods(from start: Date, to end: Date) async -> [HealthKitMood] {
        guard isAvailable else { return [] }
        let samples = (try? await samples(of: HKSampleType.stateOfMindType(), from: start, to: end)) ?? []
        let own = HKSource.default().bundleIdentifier
        return samples.compactMap { sample in
            guard let mind = sample as? HKStateOfMind, mind.sourceRevision.source.bundleIdentifier != own else { return nil }
            return HealthKitMood(
                uuid: mind.uuid,
                date: mind.startDate,
                valence: mind.valence,
                labels: mind.labels.compactMap { MoodLabels.name(for: $0) }
            )
        }
    }

    /// A per-day total: steps, calories, exercise minutes.
    private func dailySum(_ identifier: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date, to end: Date,
                          includeOwn: Bool = false) async throws -> [DayKey: Double] {
        let type = HKQuantityType(identifier)
        let sources = try await independentSources(for: type, includeOwn: includeOwn)
        guard !sources.isEmpty else { return [:] }
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end),
            HKQuery.predicateForObjects(from: sources),
        ])
        let calendar = Calendar.current
        let anchor = calendar.startOfDay(for: start)

        return try await withCheckedThrowingContinuation { continuation in
            // A statistics query (not a raw sum) so iPhone + Watch overlap is de-duplicated.
            let query = HKStatisticsCollectionQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum,
                anchorDate: anchor,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                var result: [DayKey: Double] = [:]
                collection?.enumerateStatistics(from: start, to: end) { statistics, _ in
                    if let sum = statistics.sumQuantity()?.doubleValue(for: unit) {
                        result[DayKey(date: statistics.startDate, calendar: calendar)] = sum
                    }
                }
                continuation.resume(returning: result)
            }
            store.execute(query)
        }
    }

    /// The day's last reading: VO2 max, weight.
    private func dailyLatest(_ identifier: HKQuantityTypeIdentifier, unit: HKUnit, from start: Date,
                             to end: Date) async throws -> [DayKey: Double] {
        let type = HKQuantityType(identifier)
        let sources = try await independentSources(for: type)
        guard !sources.isEmpty else { return [:] }
        var result: [DayKey: Double] = [:]
        // Sorted oldest first, so the latest reading of a day wins.
        for case let sample as HKQuantitySample in try await samples(of: type, from: start, to: end, sources: sources) {
            result[DayKey(date: sample.startDate)] = sample.quantity.doubleValue(for: unit)
        }
        return result
    }

    private func dailyDurationMinutes(of type: HKSampleType, from start: Date, to end: Date) async throws -> [DayKey: Double] {
        let sources = try await independentSources(for: type)
        guard !sources.isEmpty else { return [:] }
        var result: [DayKey: Double] = [:]
        for sample in try await samples(of: type, from: start, to: end, sources: sources) {
            result[DayKey(date: sample.startDate), default: 0] += sample.endDate.timeIntervalSince(sample.startDate) / 60
        }
        return result
    }

    private func independentSources(for type: HKSampleType, includeOwn: Bool = false) async throws -> Set<HKSource> {
        let own = HKSource.default().bundleIdentifier
        let all: Set<HKSource> = try await withCheckedThrowingContinuation { continuation in
            let query = HKSourceQuery(sampleType: type, samplePredicate: nil) { _, sources, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: sources ?? [])
                }
            }
            store.execute(query)
        }
        return all.filter { source in
            !source.bundleIdentifier.lowercased().contains("ouraring") && (includeOwn || source.bundleIdentifier != own)
        }
    }

    private func samples(of type: HKSampleType, from start: Date, to end: Date, sources: Set<HKSource>? = nil) async throws -> [HKSample] {
        var predicates = [HKQuery.predicateForSamples(withStart: start, end: end)]
        if let sources { predicates.append(HKQuery.predicateForObjects(from: sources)) }
        return try await samples(of: type, matching: NSCompoundPredicate(andPredicateWithSubpredicates: predicates))
    }

    private func samples(of type: HKSampleType, matching predicate: NSPredicate) async throws -> [HKSample] {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: samples ?? [])
                }
            }
            store.execute(query)
        }
    }

    // MARK: Writing (the second copy of your data)

    func saveMood(valence: Double, emotions: [String], date: Date) async throws -> UUID {
        let sample = HKStateOfMind(
            date: date,
            kind: .momentaryEmotion,
            valence: valence,
            labels: emotions.compactMap { MoodLabels.label(for: $0) },
            associations: []
        )
        _ = try await store.save(sample)
        return sample.uuid
    }

    func saveMindfulSession(start: Date, end: Date) async throws -> UUID {
        let sample = HKCategorySample(
            type: HKCategoryType(.mindfulSession),
            value: HKCategoryValue.notApplicable.rawValue,
            start: start,
            end: end
        )
        _ = try await store.save(sample)
        return sample.uuid
    }

    /// Saves a recorded run or walk as an outdoor running or walking workout with its
    /// GPS route, so it shows up in Apple Fitness/Health (and anything that syncs from Health).
    /// Only running workouts count toward the running plan (`runs(from:to:)`). With your
    /// weight, it carries an estimate of the calories too (`ActiveEnergy`).
    func saveWorkout(_ kind: ActivityKind, start: Date, end: Date, distances: [DistanceSample], kilograms: Double?,
                     pauses: [PauseInterval], route: [CLLocation]) async throws -> UUID? {
        let events = pauses.flatMap { pause in
            [
                HKWorkoutEvent(type: .pause, dateInterval: DateInterval(start: pause.start, duration: 0), metadata: nil),
                HKWorkoutEvent(type: .resume, dateInterval: DateInterval(start: pause.end, duration: 0), metadata: nil),
            ]
        }
        return try await saveWorkout(kind, start: start, end: end, distances: distances, kilograms: kilograms, events: events,
                                     route: route)?.uuid
    }

    /// A run or walk from the log that never reached Health (its recording is gone): one
    /// distance sample over its moving time, no pauses, and the saved route line timed as
    /// if at one pace. Splits can't be worked out from it, so none are shown for it.
    func saveLoggedWorkout(_ kind: ActivityKind, start: Date, seconds: Double, meters: Double, kilograms: Double?,
                           route: [RoutePoint]) async throws -> UUID? {
        let end = start.addingTimeInterval(seconds)
        let locations = route.map {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude),
                       altitude: 0, horizontalAccuracy: 10, verticalAccuracy: -1, timestamp: $0.timestamp)
        }
        return try await saveWorkout(kind, start: start, end: end,
                                     distances: [DistanceSample(start: start, end: end, meters: meters)],
                                     kilograms: kilograms, events: [], route: locations)?.uuid
    }

    /// Saves a recorded workout again as `kind` (run or walk), with the same times, distance
    /// samples, pauses and route, then deletes the original and the distance, calories and route
    /// saved with it. Calories are worked out again, since a walk burns less than a run.
    /// Health can't change a workout's type in place. Returns the new workout's UUID, or nil
    /// if the original isn't in Health anymore.
    func resaveWorkout(_ uuid: UUID, as kind: ActivityKind, kilograms: Double?) async throws -> UUID? {
        guard isAvailable,
              let original = try await samples(of: HKObjectType.workoutType(), matching: HKQuery.predicateForObject(with: uuid))
                .first as? HKWorkout else { return nil }
        let routes = try await samples(of: HKSeriesType.workoutRoute(), matching: HKQuery.predicateForObjects(from: original))
        var locations: [CLLocation] = []
        for case let route as HKWorkoutRoute in routes {
            locations += try await self.locations(in: route)
        }
        let distances = try await samples(of: HKQuantityType(.distanceWalkingRunning), matching: HKQuery.predicateForObjects(from: original))
        let copies = distances.compactMap { $0 as? HKQuantitySample }.map {
            DistanceSample(start: $0.startDate, end: $0.endDate, meters: $0.quantity.doubleValue(for: .meter()))
        }
        let calories = await energy(savedWith: original)
        let events = (original.workoutEvents ?? []).filter { $0.type == .pause || $0.type == .resume }

        // The new one first, so a failure leaves the original as it was.
        guard let replacement = try await saveWorkout(kind, start: original.startDate, end: original.endDate, distances: copies,
                                                      kilograms: kilograms, events: events, route: locations) else { return nil }
        let doomed: [HKObject] = [original] + (routes as [HKObject]) + (distances as [HKObject]) + (calories as [HKObject])
        do {
            try await store.delete(doomed)
        } catch {
            // Don't leave it in Health twice.
            try? await store.delete(replacement)
            throw error
        }
        return replacement.uuid
    }

    /// The distance samples saved with a workout, for its splits. Nil if it isn't in Health
    /// anymore or can't be read.
    func distances(ofWorkout uuid: UUID) async -> [DistanceSample]? {
        guard isAvailable,
              let workout = try? await samples(of: HKObjectType.workoutType(), matching: HKQuery.predicateForObject(with: uuid))
                .first as? HKWorkout,
              let distances = try? await samples(of: HKQuantityType(.distanceWalkingRunning),
                                                 matching: HKQuery.predicateForObjects(from: workout)) else { return nil }
        return distances.compactMap { $0 as? HKQuantitySample }.map {
            DistanceSample(start: $0.startDate, end: $0.endDate, meters: $0.quantity.doubleValue(for: .meter()))
        }
    }

    /// Deletes a workout this app saved, with the distance and route saved with it.
    func deleteWorkout(_ uuid: UUID) async throws {
        guard isAvailable,
              let workout = try await samples(of: HKObjectType.workoutType(), matching: HKQuery.predicateForObject(with: uuid))
                .first as? HKWorkout else { return }
        let routes = try await samples(of: HKSeriesType.workoutRoute(), matching: HKQuery.predicateForObjects(from: workout))
        let distances = try await samples(of: HKQuantityType(.distanceWalkingRunning), matching: HKQuery.predicateForObjects(from: workout))
        let calories = await energy(savedWith: workout)
        let doomed: [HKObject] = [workout] + (routes as [HKObject]) + (distances as [HKObject]) + (calories as [HKObject])
        try await store.delete(doomed)
    }

    /// Calories saved with a workout. None, rather than an error, if Active Energy was never allowed.
    private func energy(savedWith workout: HKWorkout) async -> [HKSample] {
        (try? await samples(of: HKQuantityType(.activeEnergyBurned), matching: HKQuery.predicateForObjects(from: workout))) ?? []
    }

    private func locations(in route: HKWorkoutRoute) async throws -> [CLLocation] {
        let batches = RouteBatches()
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKWorkoutRouteQuery(route: route) { _, locations, done, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    batches.locations += locations ?? []
                    if done { continuation.resume(returning: batches.locations) }
                }
            }
            store.execute(query)
        }
    }

    private func saveWorkout(_ kind: ActivityKind, start: Date, end: Date, distances: [DistanceSample], kilograms: Double?,
                             events: [HKWorkoutEvent], route: [CLLocation]) async throws -> HKWorkout? {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = kind == .walk ? .walking : .running
        configuration.locationType = .outdoor

        let builder = HKWorkoutBuilder(healthStore: store, configuration: configuration, device: .local())
        _ = try await builder.beginCollection(at: start)
        // Many short samples, none over a pause: Health drops the part of a sample that
        // falls in one, so a single sample over the whole workout lost the distance there.
        let moving = distances.filter { $0.meters > 0 }
        var quantities = moving.map { quantity(.distanceWalkingRunning, .meter(), $0.meters, over: $0) }
        // Calories over the same stretches. Left out until Active Energy is allowed, so the
        // workout still saves.
        if let kilograms, canWriteActiveEnergy {
            quantities += moving.map {
                quantity(.activeEnergyBurned, .kilocalorie(),
                         ActiveEnergy.kilocalories(meters: $0.meters, kilograms: kilograms, kind: kind), over: $0)
            }
        }
        if !quantities.isEmpty {
            _ = try await builder.addSamples(quantities)
        }
        if !events.isEmpty {
            _ = try await builder.addWorkoutEvents(events)
        }
        _ = try await builder.endCollection(at: end)
        // Annotated so it compiles whether the SDK returns HKWorkout or HKWorkout?.
        let finished: HKWorkout? = try await builder.finishWorkout()
        guard let workout = finished else { return nil }

        if !route.isEmpty {
            let routeBuilder = HKWorkoutRouteBuilder(healthStore: store, device: .local())
            _ = try await routeBuilder.insertRouteData(route)
            _ = try await routeBuilder.finishRoute(with: workout, metadata: nil)
        }
        return workout
    }

    private func quantity(_ type: HKQuantityTypeIdentifier, _ unit: HKUnit, _ value: Double,
                          over stretch: DistanceSample) -> HKQuantitySample {
        HKQuantitySample(type: HKQuantityType(type), quantity: HKQuantity(unit: unit, doubleValue: value),
                         start: stretch.start, end: stretch.end)
    }
}

/// A route's points as HealthKit hands them over, a batch at a time on its own queue.
private final class RouteBatches: @unchecked Sendable {
    var locations: [CLLocation] = []
}

/// Our emotion words <-> HealthKit State of Mind labels.
enum MoodLabels {
    static let map: [String: HKStateOfMind.Label] = [
        "calm": .calm, "content": .content, "grateful": .grateful, "happy": .happy,
        "hopeful": .hopeful, "joyful": .joyful, "peaceful": .peaceful, "proud": .proud,
        "relieved": .relieved, "confident": .confident, "excited": .excited, "satisfied": .satisfied,
        "anxious": .anxious, "stressed": .stressed, "overwhelmed": .overwhelmed, "irritated": .irritated,
        "frustrated": .frustrated, "sad": .sad, "lonely": .lonely, "drained": .drained,
        "worried": .worried, "disappointed": .disappointed, "angry": .angry, "indifferent": .indifferent,
    ]

    static func label(for name: String) -> HKStateOfMind.Label? { map[name] }

    static func name(for label: HKStateOfMind.Label) -> String? {
        map.first { $0.value == label }?.key
    }
}


extension HKWorkoutActivityType {
    /// Lifting, for the gym days the training suggestions count.
    var isStrength: Bool {
        self == .traditionalStrengthTraining || self == .functionalStrengthTraining
    }

    /// A plain name for the coach. Anything unusual reads as "Workout" rather than a code.
    var coachName: String {
        switch self {
        case .running: return "Run"
        case .walking: return "Walk"
        case .hiking: return "Hike"
        case .cycling: return "Cycling"
        case .swimming: return "Swim"
        case .rowing: return "Rowing"
        case .elliptical: return "Elliptical"
        case .stairClimbing, .stairs, .stepTraining: return "Stairs"
        case .traditionalStrengthTraining: return "Strength training"
        case .functionalStrengthTraining: return "Functional strength"
        case .coreTraining: return "Core training"
        case .highIntensityIntervalTraining: return "HIIT"
        case .crossTraining: return "Cross training"
        case .mixedCardio: return "Mixed cardio"
        case .yoga: return "Yoga"
        case .pilates: return "Pilates"
        case .barre: return "Barre"
        case .flexibility: return "Flexibility"
        case .mindAndBody: return "Mind and body"
        case .cooldown: return "Cooldown"
        case .socialDance, .cardioDance: return "Dance"
        case .tennis: return "Tennis"
        case .pickleball: return "Pickleball"
        case .basketball: return "Basketball"
        case .soccer: return "Soccer"
        case .golf: return "Golf"
        case .climbing: return "Climbing"
        case .skatingSports: return "Skating"
        case .downhillSkiing, .crossCountrySkiing, .snowboarding: return "Snow sports"
        case .paddleSports: return "Paddling"
        case .surfingSports: return "Surfing"
        case .kickboxing, .boxing, .martialArts: return "Combat sport"
        default: return "Workout"
        }
    }
}
