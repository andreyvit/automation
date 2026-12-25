import CryptoKit
import Foundation

// MARK: - Calendar Day

/// A local calendar date (`YYYY-MM-DD`) decoupled from any single timezone instance.
public struct HealthCalendarDay: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    public init(date: Date, timeZone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        self.year = comps.year ?? 1970
        self.month = comps.month ?? 1
        self.day = comps.day ?? 1
    }

    public init?(isoString: String) {
        let trimmed = isoString.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d)
        else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.year = y
        comps.month = m
        comps.day = d
        guard let date = calendar.date(from: comps) else { return nil }
        let roundTrip = calendar.dateComponents([.year, .month, .day], from: date)
        guard roundTrip.year == y, roundTrip.month == m, roundTrip.day == d else {
            return nil
        }
        self.year = y
        self.month = m
        self.day = d
    }

    public var isoString: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public var description: String {
        isoString
    }

    public var exportFilename: String {
        "HealthAutoExport-\(isoString).json"
    }

    public func startOfDay(in timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        return calendar.date(from: comps) ?? Date(timeIntervalSince1970: 0)
    }

    public func addingDays(_ delta: Int, in timeZone: TimeZone) -> HealthCalendarDay {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = startOfDay(in: timeZone)
        guard let shifted = calendar.date(byAdding: .day, value: delta, to: start) else {
            return self
        }
        return HealthCalendarDay(date: shifted, timeZone: timeZone)
    }

    public func startOfNextDay(in timeZone: TimeZone) -> Date {
        addingDays(1, in: timeZone).startOfDay(in: timeZone)
    }

    public static func < (lhs: HealthCalendarDay, rhs: HealthCalendarDay) -> Bool {
        if lhs.year != rhs.year { return lhs.year < rhs.year }
        if lhs.month != rhs.month { return lhs.month < rhs.month }
        return lhs.day < rhs.day
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = HealthCalendarDay(isoString: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO calendar day: \(raw)")
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(isoString)
    }
}

// MARK: - Supported Exported Metrics

public enum HealthMetricName: String, CaseIterable, Codable, Sendable, Hashable {
    case stepCount = "step_count"
    case activeEnergy = "active_energy"
    case appleExerciseTime = "apple_exercise_time"
    case appleStandHour = "apple_stand_hour"
    case weightBodyMass = "weight_body_mass"
    case sleepAnalysis = "sleep_analysis"
    case restingHeartRate = "resting_heart_rate"
    case heartRateVariability = "heart_rate_variability"
    case heartRate = "heart_rate"
    case appleStandTime = "apple_stand_time"
    case appleSleepingWristTemperature = "apple_sleeping_wrist_temperature"
    case bloodOxygenSaturation = "blood_oxygen_saturation"
    case breathingDisturbances = "breathing_disturbances"
    case flightsClimbed = "flights_climbed"
    case timeInDaylight = "time_in_daylight"
    case walkingAsymmetryPercentage = "walking_asymmetry_percentage"
    case walkingDoubleSupportPercentage = "walking_double_support_percentage"
    case walkingHeartRateAverage = "walking_heart_rate_average"
    case walkingRunningDistance = "walking_running_distance"
    case walkingSpeed = "walking_speed"
    case walkingStepLength = "walking_step_length"
    case runningStrideLength = "running_stride_length"
    case runningGroundContactTime = "running_ground_contact_time"
    case runningVerticalOscillation = "running_vertical_oscillation"
    case runningSpeed = "running_speed"
    case runningPower = "running_power"
    case runningCadence = "running_cadence"
    case vo2Max = "vo2_max"
    case mindfulMinutes = "mindful_minutes"
    case cardioRecovery = "cardio_recovery"
    case bloodPressure = "blood_pressure"

    /// Exact `HealthAutoExport` wire unit string expected by LifeBase & downstream readers.
    public var wireUnit: String {
        switch self {
        case .stepCount: return "count"
        case .activeEnergy: return "kcal"
        case .appleExerciseTime: return "min"
        case .appleStandHour: return "count"
        case .weightBodyMass: return "lb"
        case .sleepAnalysis: return "hr"
        case .restingHeartRate: return "count/min"
        case .heartRateVariability: return "ms"
        case .heartRate: return "count/min"
        case .appleStandTime: return "min"
        case .appleSleepingWristTemperature: return "degF"
        case .bloodOxygenSaturation: return "%"
        case .breathingDisturbances: return "count"
        case .flightsClimbed: return "count"
        case .timeInDaylight: return "min"
        case .walkingAsymmetryPercentage: return "%"
        case .walkingDoubleSupportPercentage: return "%"
        case .walkingHeartRateAverage: return "count/min"
        case .walkingRunningDistance: return "mi"
        case .walkingSpeed: return "mi/hr"
        case .walkingStepLength: return "in"
        case .runningStrideLength: return "m"
        case .runningGroundContactTime: return "ms"
        case .runningVerticalOscillation: return "cm"
        case .runningSpeed: return "mi/hr"
        case .runningPower: return "W"
        case .runningCadence: return "count/min"
        case .vo2Max: return "ml/(kg·min)"
        case .mindfulMinutes: return "min"
        case .cardioRecovery: return "count/min"
        case .bloodPressure: return "mmHg"
        }
    }

    /// Whether raw HealthKit `.percent()` values (`0.0...1.0`) must be multiplied by 100
    /// to emit `0...100` percentage points on the wire.
    public var scalesPercentFractionToPoints: Bool {
        switch self {
        case .bloodOxygenSaturation, .walkingAsymmetryPercentage, .walkingDoubleSupportPercentage:
            return true
        default:
            return false
        }
    }

    /// Whether the metric is stamped at local midnight (`00:00:00`) as a daily aggregate.
    public var isDailyMidnightMetric: Bool {
        switch self {
        case .restingHeartRate, .walkingHeartRateAverage, .sleepAnalysis:
            return true
        default:
            return false
        }
    }
}

// MARK: - Timestamp Formatting

public enum HealthTimestampFormatter {
    /// Creates a `DateFormatter` configured for `HealthAutoExport` layout: `yyyy-MM-dd HH:mm:ss Z`.
    /// Callers formatting many rows should create one formatter per pass rather than per row.
    public static func makeExportDateFormatter(timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter
    }

    /// Formats a `Date` in the legacy `HealthAutoExport` layout: `yyyy-MM-dd HH:mm:ss Z`.
    public static func formatExportDate(_ date: Date, timeZone: TimeZone) -> String {
        makeExportDateFormatter(timeZone: timeZone).string(from: date)
    }

    /// Parses a `HealthAutoExport` date string (`yyyy-MM-dd HH:mm:ss Z`).
    public static func parseExportDate(_ string: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter.date(from: string)
    }

    /// Formats a `Date` as RFC 3339 in UTC (e.g. `2026-12-19T00:05:12Z`) or explicit timezone.
    public static func formatRFC3339(_ date: Date, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// Parses an RFC 3339 timestamp string.
    public static func parseRFC3339(_ string: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }

    /// Floors a `Date` to the start of its absolute epoch minute (preserving DST repeated hours).
    public static func floorToAbsoluteMinute(_ date: Date) -> Date {
        let epochMinute = floor(date.timeIntervalSince1970 / 60.0)
        return Date(timeIntervalSince1970: epochMinute * 60.0)
    }

    /// Floors a `Date` to the start of its local hour while keeping DST fallback repeated hours
    /// distinct by absolute UTC timestamp (and supporting non-integer-hour UTC offsets such as +05:30).
    public static func floorToAbsoluteLocalHour(_ date: Date, timeZone: TimeZone) -> Date {
        let offset = TimeInterval(timeZone.secondsFromGMT(for: date))
        let localSeconds = date.timeIntervalSince1970 + offset
        let flooredLocal = floor(localSeconds / 3600.0) * 3600.0
        return Date(timeIntervalSince1970: flooredLocal - offset)
    }
}

// MARK: - Raw Input Models (Platform-Independent)

/// A single raw scalar measurement ready for export.
/// For percentage metrics (`blood_oxygen_saturation`, `walking_asymmetry_percentage`,
/// `walking_double_support_percentage`), pass the canonical HealthKit `.percent()`
/// fraction (`0.0...1.0`, e.g., `0.98`); `HealthDayExporter` scales it to `0...100`.
public struct HealthScalarSample: Sendable, Equatable {
    public let date: Date
    public let value: Double
    public let source: String?

    public init(date: Date, value: Double, source: String? = nil) {
        self.date = date
        self.value = value
        self.source = source
    }
}

/// A raw instantaneous heart-rate sample (in beats per minute) for minute bucketing.
public struct HealthHeartRateSample: Sendable, Equatable {
    public let date: Date
    public let bpm: Double
    public let source: String?

    public init(date: Date, bpm: Double, source: String? = nil) {
        self.date = date
        self.bpm = bpm
        self.source = source
    }
}

/// A pre-aggregated 1-minute heart-rate bucket (e.g. from HealthKit `HKStatisticsCollectionQuery`
/// with `.discreteMin`, `.discreteAverage`, `.discreteMax`, which properly expands condensed
/// workout heart-rate series).
public struct HealthHeartRateBucket: Sendable, Equatable {
    public let minuteStart: Date
    public let minBPM: Double
    public let avgBPM: Double
    public let maxBPM: Double
    public let source: String?

    public init(minuteStart: Date, minBPM: Double, avgBPM: Double, maxBPM: Double, source: String? = nil) {
        self.minuteStart = minuteStart
        self.minBPM = minBPM
        self.avgBPM = avgBPM
        self.maxBPM = maxBPM
        self.source = source
    }
}

/// Sleep stages mirroring `HKCategoryValueSleepAnalysis`.
public enum HealthSleepStage: String, Codable, Sendable, Equatable, Hashable {
    case inBed
    case awake
    case asleepUnspecified
    case asleepCore
    case asleepDeep
    case asleepREM

    public var isAsleep: Bool {
        switch self {
        case .asleepUnspecified, .asleepCore, .asleepDeep, .asleepREM:
            return true
        case .inBed, .awake:
            return false
        }
    }

    /// Higher specificity breaks ties when two intervals share the same `sourcePriority`.
    var specificityRank: Int {
        switch self {
        case .asleepCore, .asleepDeep, .asleepREM: return 3
        case .asleepUnspecified: return 2
        case .awake: return 1
        case .inBed: return 0
        }
    }
}

/// A raw sleep interval from HealthKit (or synthetic test fixture).
public struct HealthSleepInterval: Sendable, Equatable {
    public let start: Date
    public let end: Date
    public let stage: HealthSleepStage
    public let source: String
    public let sourcePriority: Int

    public init(
        start: Date,
        end: Date,
        stage: HealthSleepStage,
        source: String,
        sourcePriority: Int? = nil
    ) {
        self.start = start
        self.end = end
        self.stage = stage
        self.source = source
        self.sourcePriority = sourcePriority ?? Self.defaultPriority(forSource: source)
    }

    /// Deterministic default priority: Apple Watch > iPhone > third-party apps.
    public static func defaultPriority(forSource source: String) -> Int {
        let lower = source.lowercased()
        if lower.contains("watch") {
            return 100
        }
        if lower.contains("iphone") || lower.contains("health") {
            return 50
        }
        return 25
    }
}

/// Each initializer call represents a single HealthKit correlation. Never
/// combine samples by timestamp or substitute a zero for a hidden reading.
public struct HealthBloodPressureSample: Sendable, Equatable {
    let date: Date
    let systolic: Double
    let diastolic: Double
    let source: String?

    public init?(date: Date, systolic: [Double], diastolic: [Double], source: String?) {
        guard systolic.count == 1, diastolic.count == 1,
              systolic[0].isFinite, systolic[0] > 0, diastolic[0].isFinite, diastolic[0] > 0 else { return nil }
        self.date = date
        self.systolic = systolic[0]
        self.diastolic = diastolic[0]
        self.source = source
    }
}

/// All raw HealthKit inputs collected for one calendar day.
public struct HealthDayInput: Sendable, Equatable {
    public let day: HealthCalendarDay
    public let timeZone: TimeZone
    public let exportedAt: Date
    /// Earliest query start timestamp across all HealthKit queries in this day's batch.
    /// `dayComplete` is `true` ONLY when `querySucceeded && queriedThrough >= nextLocalMidnight`.
    public let queriedThrough: Date
    /// Must be `true` only when HealthKit queries completed without protected-data or transport errors.
    public let querySucceeded: Bool
    /// Scalar samples keyed by metric name (all metrics except `heart_rate`, `blood_pressure` and `sleep_analysis`).
    /// For `resting_heart_rate` and `walking_heart_rate_average`, samples are stamped at local midnight.
    /// For percentage metrics, values are HealthKit `.percent()` fractions (`0.0...1.0`) scaled ×100 on export.
    public var scalarSamples: [HealthMetricName: [HealthScalarSample]]
    /// Raw heart rate samples (bucketed into sparse minute `Min`/`Avg`/`Max` rows when `heartRateBuckets` is empty).
    public var heartRateSamples: [HealthHeartRateSample]
    /// Pre-aggregated 1-minute heart rate buckets (preferred when collected via `HKStatisticsCollectionQuery`).
    public var heartRateBuckets: [HealthHeartRateBucket]
    /// Raw sleep intervals spanning the previous evening through the end of the wake day.
    public var sleepIntervals: [HealthSleepInterval]
    public var bloodPressureSamples: [HealthBloodPressureSample]

    public init(
        day: HealthCalendarDay,
        timeZone: TimeZone,
        exportedAt: Date,
        queriedThrough: Date,
        querySucceeded: Bool = true,
        scalarSamples: [HealthMetricName: [HealthScalarSample]] = [:],
        heartRateSamples: [HealthHeartRateSample] = [],
        heartRateBuckets: [HealthHeartRateBucket] = [],
        sleepIntervals: [HealthSleepInterval] = [],
        bloodPressureSamples: [HealthBloodPressureSample] = []
    ) {
        self.day = day
        self.timeZone = timeZone
        self.exportedAt = exportedAt
        self.queriedThrough = queriedThrough
        self.querySucceeded = querySucceeded
        self.scalarSamples = scalarSamples
        self.heartRateSamples = heartRateSamples
        self.heartRateBuckets = heartRateBuckets
        self.sleepIntervals = sleepIntervals
        self.bloodPressureSamples = bloodPressureSamples
    }
}

// MARK: - Wire JSON Models (`HealthAutoExport-YYYY-MM-DD.json` + Additive Metadata)

public struct HealthQuantityRow: Codable, Sendable, Equatable {
    public let date: String
    public let qty: Double
    public let source: String?

    public init(date: String, qty: Double, source: String? = nil) {
        self.date = date
        self.qty = qty
        self.source = source
    }
}

public struct HealthBloodPressureRow: Codable, Sendable, Equatable {
    public let date: String
    public let systolic: Double
    public let diastolic: Double
    public let source: String?
}

public struct HealthHeartRateRow: Codable, Sendable, Equatable {
    public let date: String
    public let min: Double
    public let avg: Double
    public let max: Double
    public let source: String?

    private enum CodingKeys: String, CodingKey {
        case date
        case min = "Min"
        case avg = "Avg"
        case max = "Max"
        case source
    }

    public init(date: String, min: Double, avg: Double, max: Double, source: String? = nil) {
        self.date = date
        self.min = min
        self.avg = avg
        self.max = max
        self.source = source
    }
}

public struct HealthSleepSummaryRow: Codable, Sendable, Equatable {
    public let date: String
    public let sleepStart: String
    public let sleepEnd: String
    public let inBedStart: String
    public let inBedEnd: String
    public let totalSleep: Double
    public let asleep: Double
    public let core: Double
    public let deep: Double
    public let rem: Double
    public let awake: Double
    public let inBed: Double
    public let source: String

    public init(
        date: String,
        sleepStart: String,
        sleepEnd: String,
        inBedStart: String,
        inBedEnd: String,
        totalSleep: Double,
        asleep: Double,
        core: Double,
        deep: Double,
        rem: Double,
        awake: Double,
        inBed: Double,
        source: String
    ) {
        self.date = date
        self.sleepStart = sleepStart
        self.sleepEnd = sleepEnd
        self.inBedStart = inBedStart
        self.inBedEnd = inBedEnd
        self.totalSleep = totalSleep
        self.asleep = asleep
        self.core = core
        self.deep = deep
        self.rem = rem
        self.awake = awake
        self.inBed = inBed
        self.source = source
    }
}

public enum HealthMetricRows: Sendable, Equatable {
    case quantity([HealthQuantityRow])
    case heartRate([HealthHeartRateRow])
    case bloodPressure([HealthBloodPressureRow])
    case sleep([HealthSleepSummaryRow])

    public var isEmpty: Bool {
        switch self {
        case .quantity(let rows): return rows.isEmpty
        case .heartRate(let rows): return rows.isEmpty
        case .bloodPressure(let rows): return rows.isEmpty
        case .sleep(let rows): return rows.isEmpty
        }
    }

    public var count: Int {
        switch self {
        case .quantity(let rows): return rows.count
        case .heartRate(let rows): return rows.count
        case .bloodPressure(let rows): return rows.count
        case .sleep(let rows): return rows.count
        }
    }
}

public struct HealthExportMetric: Codable, Sendable, Equatable {
    public let name: String
    public let units: String
    public let data: HealthMetricRows

    private enum CodingKeys: String, CodingKey {
        case name
        case units
        case data
    }

    public init(name: String, units: String, data: HealthMetricRows) {
        self.name = name
        self.units = units
        self.data = data
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.units = try container.decode(String.self, forKey: .units)
        if name == HealthMetricName.heartRate.rawValue {
            self.data = .heartRate(try container.decode([HealthHeartRateRow].self, forKey: .data))
        } else if name == HealthMetricName.bloodPressure.rawValue {
            self.data = .bloodPressure(try container.decode([HealthBloodPressureRow].self, forKey: .data))
        } else if name == HealthMetricName.sleepAnalysis.rawValue {
            self.data = .sleep(try container.decode([HealthSleepSummaryRow].self, forKey: .data))
        } else {
            self.data = .quantity(try container.decode([HealthQuantityRow].self, forKey: .data))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(units, forKey: .units)
        switch data {
        case .quantity(let rows):
            try container.encode(rows, forKey: .data)
        case .heartRate(let rows):
            try container.encode(rows, forKey: .data)
        case .bloodPressure(let rows):
            try container.encode(rows, forKey: .data)
        case .sleep(let rows):
            try container.encode(rows, forKey: .data)
        }
    }
}

public struct HealthDayData: Codable, Sendable, Equatable {
    public let metrics: [HealthExportMetric]

    public init(metrics: [HealthExportMetric]) {
        self.metrics = metrics
    }
}

/// Full daily Health export document: strict `HealthAutoExport` `data.metrics[]`
/// plus additive top-level metadata ignored safely by LifeBase Go.
public struct HealthDayDocument: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let day: String
    public let timeZone: String
    public let exportedAt: String
    public let queriedThrough: String
    public let dayComplete: Bool
    public let metricLastSampleAt: [String: String]
    public let data: HealthDayData

    public init(
        schemaVersion: Int = HealthDayDocument.currentSchemaVersion,
        day: String,
        timeZone: String,
        exportedAt: String,
        queriedThrough: String,
        dayComplete: Bool,
        metricLastSampleAt: [String: String],
        data: HealthDayData
    ) {
        self.schemaVersion = schemaVersion
        self.day = day
        self.timeZone = timeZone
        self.exportedAt = exportedAt
        self.queriedThrough = queriedThrough
        self.dayComplete = dayComplete
        self.metricLastSampleAt = metricLastSampleAt
        self.data = data
    }

    public var isEmpty: Bool {
        data.metrics.isEmpty
    }

    public var populatedMetricNames: Set<String> {
        Set(data.metrics.filter { !$0.data.isEmpty }.map(\.name))
    }

    public func metric(named name: HealthMetricName) -> HealthExportMetric? {
        data.metrics.first { $0.name == name.rawValue }
    }
}

// MARK: - Sleep Interval Merger

public enum HealthSleepMerger {
    /// Maximum gap between intervals to cluster into the same sleep session
    /// for wake-day attribution (90 minutes bridges brief middle-of-the-night awakenings
    /// while keeping a 19:00 evening nap separate from a 22:30 night sleep).
    public static let sessionGapThreshold: TimeInterval = 90 * 60

    public struct MergedResult: Sendable, Equatable {
        public let row: HealthSleepSummaryRow
        public let lastSampleAt: Date

        public init(row: HealthSleepSummaryRow, lastSampleAt: Date) {
            self.row = row
            self.lastSampleAt = lastSampleAt
        }
    }

    /// Merges raw cross-midnight sleep intervals attributed to `wakeDay`:
    /// - Groups intervals into sessions (gap <= 90 minutes) and attributes each session
    ///   using the end of its last actual **asleep** interval (not trailing `inBed`/`awake`
    ///   crossing midnight), falling back to session `maxEnd` only if no asleep stages exist.
    /// - Resolves overlapping sleep-stage intervals via exact sweep-line partition:
    ///   higher `sourcePriority` wins (e.g., Apple Watch over iPhone), then higher stage
    ///   specificity (`core`/`deep`/`rem` > `asleepUnspecified` > `awake`), then alphabetical `source`.
    /// - Merges `.inBed` intervals separately without double counting.
    /// - Guarantees `totalSleep == asleep + core + deep + rem`.
    public static func summarize(
        intervals: [HealthSleepInterval],
        forWakeDay wakeDay: HealthCalendarDay,
        timeZone: TimeZone
    ) -> MergedResult? {
        let valid = intervals.filter { $0.end > $0.start }
        guard !valid.isEmpty else { return nil }

        let dayStart = wakeDay.startOfDay(in: timeZone)
        let nextDayStart = wakeDay.startOfNextDay(in: timeZone)

        // Group intervals into sessions by start/end proximity (<= 90 min gap).
        let sortedByStart = valid.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end < rhs.end
        }

        struct SleepSession {
            var intervals: [HealthSleepInterval]
            var maxEnd: Date
            var lastAsleepEnd: Date?

            var wakeAttributionDate: Date {
                lastAsleepEnd ?? maxEnd
            }
        }

        var sessions: [SleepSession] = []
        for interval in sortedByStart {
            if let lastIdx = sessions.indices.last,
               interval.start.timeIntervalSince(sessions[lastIdx].maxEnd) <= sessionGapThreshold {
                sessions[lastIdx].intervals.append(interval)
                if interval.end > sessions[lastIdx].maxEnd {
                    sessions[lastIdx].maxEnd = interval.end
                }
                if interval.stage.isAsleep {
                    if let currentAsleepEnd = sessions[lastIdx].lastAsleepEnd {
                        if interval.end > currentAsleepEnd {
                            sessions[lastIdx].lastAsleepEnd = interval.end
                        }
                    } else {
                        sessions[lastIdx].lastAsleepEnd = interval.end
                    }
                }
            } else {
                sessions.append(
                    SleepSession(
                        intervals: [interval],
                        maxEnd: interval.end,
                        lastAsleepEnd: interval.stage.isAsleep ? interval.end : nil
                    )
                )
            }
        }

        let attributedIntervals = sessions
            .filter {
                let wakeTime = $0.wakeAttributionDate
                return wakeTime >= dayStart && wakeTime < nextDayStart
            }
            .flatMap(\.intervals)

        guard !attributedIntervals.isEmpty else { return nil }

        let stageIntervals = attributedIntervals.filter { $0.stage != .inBed }
        let inBedIntervals = attributedIntervals.filter { $0.stage == .inBed }

        // 1. Exact sweep-line resolution for mutually exclusive sleep stages.
        var stageDurations: [HealthSleepStage: TimeInterval] = [:]
        var sleepStart: Date?
        var sleepEnd: Date?
        var sourceContributions: [String: (priority: Int, duration: TimeInterval)] = [:]

        if !stageIntervals.isEmpty {
            let boundaries = Array(Set(stageIntervals.flatMap { [$0.start, $0.end] })).sorted()
            for idx in 0..<(boundaries.count - 1) {
                let segStart = boundaries[idx]
                let segEnd = boundaries[idx + 1]
                let duration = segEnd.timeIntervalSince(segStart)
                guard duration > 0 else { continue }

                var winner: HealthSleepInterval?
                for candidate in stageIntervals where candidate.start <= segStart && candidate.end >= segEnd {
                    if let current = winner {
                        if isHigherPriority(candidate, than: current) {
                            winner = candidate
                        }
                    } else {
                        winner = candidate
                    }
                }

                guard let chosen = winner else { continue }
                stageDurations[chosen.stage, default: 0] += duration

                let existing = sourceContributions[chosen.source] ?? (chosen.sourcePriority, 0)
                sourceContributions[chosen.source] = (
                    priority: max(existing.priority, chosen.sourcePriority),
                    duration: existing.duration + duration
                )

                if chosen.stage.isAsleep {
                    if sleepStart == nil || segStart < sleepStart! {
                        sleepStart = segStart
                    }
                    if sleepEnd == nil || segEnd > sleepEnd! {
                        sleepEnd = segEnd
                    }
                }
            }
        }

        // 2. Merge `.inBed` intervals separately via interval union.
        var mergedInBedDuration: TimeInterval = 0
        var inBedStart: Date?
        var inBedEnd: Date?
        if !inBedIntervals.isEmpty {
            let sortedInBed = inBedIntervals.sorted { $0.start < $1.start }
            var currentStart = sortedInBed[0].start
            var currentEnd = sortedInBed[0].end
            inBedStart = currentStart
            for interval in sortedInBed.dropFirst() {
                if interval.start <= currentEnd {
                    if interval.end > currentEnd {
                        currentEnd = interval.end
                    }
                } else {
                    mergedInBedDuration += currentEnd.timeIntervalSince(currentStart)
                    currentStart = interval.start
                    currentEnd = interval.end
                }
            }
            mergedInBedDuration += currentEnd.timeIntervalSince(currentStart)
            inBedEnd = currentEnd

            if sourceContributions.isEmpty {
                for interval in inBedIntervals {
                    let duration = interval.end.timeIntervalSince(interval.start)
                    let existing = sourceContributions[interval.source] ?? (interval.sourcePriority, 0)
                    sourceContributions[interval.source] = (
                        priority: max(existing.priority, interval.sourcePriority),
                        duration: existing.duration + duration
                    )
                }
            }
        }

        let asleepHr = (stageDurations[.asleepUnspecified] ?? 0) / 3600.0
        let coreHr = (stageDurations[.asleepCore] ?? 0) / 3600.0
        let deepHr = (stageDurations[.asleepDeep] ?? 0) / 3600.0
        let remHr = (stageDurations[.asleepREM] ?? 0) / 3600.0
        let awakeHr = (stageDurations[.awake] ?? 0) / 3600.0
        let inBedHr = mergedInBedDuration / 3600.0
        let totalSleepHr = asleepHr + coreHr + deepHr + remHr

        let resolvedSleepStart = sleepStart ?? inBedStart
        let resolvedSleepEnd = sleepEnd ?? inBedEnd
        guard let finalSleepStart = resolvedSleepStart, let finalSleepEnd = resolvedSleepEnd else {
            return nil
        }
        let finalInBedStart = inBedStart ?? finalSleepStart
        let finalInBedEnd = inBedEnd ?? finalSleepEnd

        let orderedSources = sourceContributions
            .sorted { lhs, rhs in
                if lhs.value.priority != rhs.value.priority {
                    return lhs.value.priority > rhs.value.priority
                }
                if lhs.value.duration != rhs.value.duration {
                    return lhs.value.duration > rhs.value.duration
                }
                return lhs.key < rhs.key
            }
            .map(\.key)
            .filter { !$0.isEmpty }
        let sourceString = orderedSources.joined(separator: " | ")

        let dateFormatter = HealthTimestampFormatter.makeExportDateFormatter(timeZone: timeZone)
        let midnightDate = wakeDay.startOfDay(in: timeZone)
        let row = HealthSleepSummaryRow(
            date: dateFormatter.string(from: midnightDate),
            sleepStart: dateFormatter.string(from: finalSleepStart),
            sleepEnd: dateFormatter.string(from: finalSleepEnd),
            inBedStart: dateFormatter.string(from: finalInBedStart),
            inBedEnd: dateFormatter.string(from: finalInBedEnd),
            totalSleep: totalSleepHr,
            asleep: asleepHr,
            core: coreHr,
            deep: deepHr,
            rem: remHr,
            awake: awakeHr,
            inBed: inBedHr,
            source: sourceString
        )

        let lastSampleAt = max(finalSleepEnd, finalInBedEnd)
        return MergedResult(row: row, lastSampleAt: lastSampleAt)
    }

    private static func isHigherPriority(_ lhs: HealthSleepInterval, than rhs: HealthSleepInterval) -> Bool {
        if lhs.sourcePriority != rhs.sourcePriority {
            return lhs.sourcePriority > rhs.sourcePriority
        }
        if lhs.stage.specificityRank != rhs.stage.specificityRank {
            return lhs.stage.specificityRank > rhs.stage.specificityRank
        }
        return lhs.source < rhs.source
    }
}

// MARK: - Exporter

public enum HealthDayExporter {
    /// Builds a `HealthDayDocument` covering all populated metrics among the supported metrics.
    public static func buildDocument(from input: HealthDayInput) -> HealthDayDocument {
        let timeZone = input.timeZone
        let dayStart = input.day.startOfDay(in: timeZone)
        let nextDayStart = input.day.startOfNextDay(in: timeZone)

        // `dayComplete` is true ONLY when HealthKit queries succeeded AND queriedThrough >= next midnight.
        let dayComplete = input.querySucceeded && input.queriedThrough >= nextDayStart

        let dateFormatter = HealthTimestampFormatter.makeExportDateFormatter(timeZone: timeZone)
        let rfc3339UTC = ISO8601DateFormatter()
        rfc3339UTC.timeZone = TimeZone(secondsFromGMT: 0)!
        rfc3339UTC.formatOptions = [.withInternetDateTime]
        let rfc3339Local = ISO8601DateFormatter()
        rfc3339Local.timeZone = timeZone
        rfc3339Local.formatOptions = [.withInternetDateTime]

        var exportedMetrics: [HealthExportMetric] = []
        var metricLastSampleAt: [String: String] = [:]

        for metric in HealthMetricName.allCases {
            switch metric {
            case .heartRate:
                let rows: [HealthHeartRateRow]
                let latestDate: Date?
                if !input.heartRateBuckets.isEmpty {
                    let validBuckets = input.heartRateBuckets
                        .filter {
                            $0.minBPM.isFinite && $0.avgBPM.isFinite && $0.maxBPM.isFinite &&
                            $0.minBPM > 0 && $0.avgBPM > 0 && $0.maxBPM > 0
                        }
                        .sorted { $0.minuteStart < $1.minuteStart }
                    rows = validBuckets.map { bucket in
                        HealthHeartRateRow(
                            date: dateFormatter.string(from: bucket.minuteStart),
                            min: bucket.minBPM,
                            avg: bucket.avgBPM,
                            max: bucket.maxBPM,
                            source: nonEmptySource(bucket.source)
                        )
                    }
                    latestDate = validBuckets.last?.minuteStart
                } else {
                    let validSamples = input.heartRateSamples.filter { $0.bpm.isFinite && $0.bpm > 0 }
                    (rows, latestDate) = aggregateHeartRate(validSamples, timeZone: timeZone)
                }
                if !rows.isEmpty {
                    exportedMetrics.append(
                        HealthExportMetric(
                            name: metric.rawValue,
                            units: metric.wireUnit,
                            data: .heartRate(rows)
                        )
                    )
                    if let latestDate {
                        metricLastSampleAt[metric.rawValue] = rfc3339Local.string(from: latestDate)
                    }
                }

            case .bloodPressure:
                let samples = input.bloodPressureSamples.filter { (dayStart..<nextDayStart).contains($0.date) }
                    .sorted { $0.date < $1.date }
                guard let latest = samples.last else { continue }
                let rows = samples.map {
                    HealthBloodPressureRow(date: dateFormatter.string(from: $0.date), systolic: $0.systolic,
                                           diastolic: $0.diastolic, source: nonEmptySource($0.source))
                }
                exportedMetrics.append(.init(name: metric.rawValue, units: metric.wireUnit, data: .bloodPressure(rows)))
                metricLastSampleAt[metric.rawValue] = rfc3339Local.string(from: latest.date)

            case .sleepAnalysis:
                if let merged = HealthSleepMerger.summarize(
                    intervals: input.sleepIntervals,
                    forWakeDay: input.day,
                    timeZone: timeZone
                ) {
                    exportedMetrics.append(
                        HealthExportMetric(
                            name: metric.rawValue,
                            units: metric.wireUnit,
                            data: .sleep([merged.row])
                        )
                    )
                    metricLastSampleAt[metric.rawValue] = rfc3339Local.string(from: merged.lastSampleAt)
                }

            default:
                guard let rawSamples = input.scalarSamples[metric], !rawSamples.isEmpty else {
                    continue
                }
                let finiteSamples = rawSamples
                    .filter { $0.value.isFinite }
                    .sorted { $0.date < $1.date }
                guard !finiteSamples.isEmpty else { continue }

                let rows: [HealthQuantityRow]
                let latestSampleDate: Date
                if metric.isDailyMidnightMetric {
                    // Daily scalar metrics (`resting_heart_rate`, `walking_heart_rate_average`):
                    // stamp single daily value at wake-day midnight (`00:00:00`).
                    let latest = finiteSamples.last!
                    latestSampleDate = latest.date
                    let value = metric.scalesPercentFractionToPoints ? latest.value * 100.0 : latest.value
                    rows = [
                        HealthQuantityRow(
                            date: dateFormatter.string(from: dayStart),
                            qty: value,
                            source: nonEmptySource(latest.source)
                        ),
                    ]
                } else {
                    latestSampleDate = finiteSamples.last!.date
                    // Match the archive's minute labels without rounding durations
                    // or losing precision in the last-sample watermark.
                    let minuteLabel = metric == .vo2Max || metric == .mindfulMinutes || metric == .cardioRecovery
                    rows = finiteSamples.map { sample in
                        let date = minuteLabel ? HealthTimestampFormatter.floorToAbsoluteMinute(sample.date) : sample.date
                        let value = metric.scalesPercentFractionToPoints ? sample.value * 100.0 : sample.value
                        return HealthQuantityRow(
                            date: dateFormatter.string(from: date),
                            qty: value,
                            source: nonEmptySource(sample.source)
                        )
                    }
                }

                if !rows.isEmpty {
                    exportedMetrics.append(
                        HealthExportMetric(
                            name: metric.rawValue,
                            units: metric.wireUnit,
                            data: .quantity(rows)
                        )
                    )
                    metricLastSampleAt[metric.rawValue] = rfc3339Local.string(from: latestSampleDate)
                }
            }
        }

        // Keep metrics in deterministic alphabetical order matching HealthAutoExport output.
        exportedMetrics.sort { $0.name < $1.name }

        return HealthDayDocument(
            schemaVersion: HealthDayDocument.currentSchemaVersion,
            day: input.day.isoString,
            timeZone: timeZone.identifier,
            exportedAt: rfc3339UTC.string(from: input.exportedAt),
            queriedThrough: rfc3339UTC.string(from: input.queriedThrough),
            dayComplete: dayComplete,
            metricLastSampleAt: metricLastSampleAt,
            data: HealthDayData(metrics: exportedMetrics)
        )
    }

    /// Preserves previously exported metrics if a subsequent HealthKit read returns zero rows
    /// for one or more metrics (iOS HealthKit hides read denials by returning empty sets).
    public static func mergePreservingPreviousMetrics(
        incoming: HealthDayDocument,
        previousDocument: HealthDayDocument?
    ) -> (document: HealthDayDocument, preservedMetricNames: [String]) {
        guard let previousDocument, previousDocument.day == incoming.day else {
            return (incoming, [])
        }
        let incomingNames = incoming.populatedMetricNames
        var mergedMetrics = incoming.data.metrics
        var mergedLastSample = incoming.metricLastSampleAt
        var preserved: [String] = []

        for prevMetric in previousDocument.data.metrics where !prevMetric.data.isEmpty {
            if !incomingNames.contains(prevMetric.name) {
                mergedMetrics.append(prevMetric)
                if let prevTimestamp = previousDocument.metricLastSampleAt[prevMetric.name] {
                    mergedLastSample[prevMetric.name] = prevTimestamp
                }
                preserved.append(prevMetric.name)
            }
        }

        guard !preserved.isEmpty else {
            return (incoming, [])
        }

        mergedMetrics.sort { $0.name < $1.name }
        preserved.sort()
        // Never assert dayComplete: true when any previously populated metric had to be
        // rescued from an incomplete pre-midnight cache instead of freshly verified.
        let safeDayComplete = incoming.dayComplete && previousDocument.dayComplete
        let merged = HealthDayDocument(
            schemaVersion: incoming.schemaVersion,
            day: incoming.day,
            timeZone: incoming.timeZone,
            exportedAt: incoming.exportedAt,
            queriedThrough: incoming.queriedThrough,
            dayComplete: safeDayComplete,
            metricLastSampleAt: mergedLastSample,
            data: HealthDayData(metrics: mergedMetrics)
        )
        return (merged, preserved)
    }

    /// Encodes a `HealthDayDocument` to deterministic UTF-8 JSON bytes.
    public static func encodeJSON(_ document: HealthDayDocument, prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if prettyPrinted {
            formatting.insert(.prettyPrinted)
        }
        encoder.outputFormatting = formatting
        return try encoder.encode(document)
    }

    /// Buckets `.stood` stand-hour samples by absolute local-hour start timestamp so DST fallback
    /// repeated hours remain distinct buckets instead of collapsing on wall-clock `HH`.
    public static func bucketStoodHours(
        _ samples: [HealthScalarSample],
        timeZone: TimeZone
    ) -> [HealthScalarSample] {
        var byEpochSecond: [Int64: (date: Date, source: String?)] = [:]
        for sample in samples {
            let hourStart = HealthTimestampFormatter.floorToAbsoluteLocalHour(sample.date, timeZone: timeZone)
            let key = Int64(hourStart.timeIntervalSince1970.rounded())
            if byEpochSecond[key] == nil {
                byEpochSecond[key] = (hourStart, nonEmptySource(sample.source))
            }
        }
        return byEpochSecond.keys.sorted().compactMap { key in
            guard let entry = byEpochSecond[key] else { return nil }
            return HealthScalarSample(date: entry.date, value: 1, source: entry.source)
        }
    }

    /// Aggregates raw heart-rate samples into sparse absolute-minute buckets (`Min`/`Avg`/`Max`),
    /// preserving distinct buckets across DST fallback repeated hours.
    public static func aggregateHeartRate(
        _ samples: [HealthHeartRateSample],
        timeZone: TimeZone
    ) -> ([HealthHeartRateRow], Date?) {
        guard !samples.isEmpty else { return ([], nil) }

        struct BucketAccumulator {
            let minuteStart: Date
            var minBPM: Double
            var maxBPM: Double
            var sumBPM: Double
            var count: Int
            var sources: [String]
        }

        var buckets: [Int64: BucketAccumulator] = [:]
        var latestDate: Date?

        for sample in samples {
            if latestDate == nil || sample.date > latestDate! {
                latestDate = sample.date
            }
            let minuteStart = HealthTimestampFormatter.floorToAbsoluteMinute(sample.date)
            let key = Int64(minuteStart.timeIntervalSince1970.rounded())
            if var existing = buckets[key] {
                existing.minBPM = min(existing.minBPM, sample.bpm)
                existing.maxBPM = max(existing.maxBPM, sample.bpm)
                existing.sumBPM += sample.bpm
                existing.count += 1
                if let src = nonEmptySource(sample.source), !existing.sources.contains(src) {
                    existing.sources.append(src)
                }
                buckets[key] = existing
            } else {
                let initialSources = nonEmptySource(sample.source).map { [$0] } ?? []
                buckets[key] = BucketAccumulator(
                    minuteStart: minuteStart,
                    minBPM: sample.bpm,
                    maxBPM: sample.bpm,
                    sumBPM: sample.bpm,
                    count: 1,
                    sources: initialSources
                )
            }
        }

        let dateFormatter = HealthTimestampFormatter.makeExportDateFormatter(timeZone: timeZone)
        let sortedBuckets = buckets.values.sorted { $0.minuteStart < $1.minuteStart }
        let rows = sortedBuckets.map { bucket in
            HealthHeartRateRow(
                date: dateFormatter.string(from: bucket.minuteStart),
                min: bucket.minBPM,
                avg: bucket.sumBPM / Double(bucket.count),
                max: bucket.maxBPM,
                source: bucket.sources.isEmpty ? nil : bucket.sources.sorted().joined(separator: " | ")
            )
        }
        return (rows, latestDate)
    }

    private static func nonEmptySource(_ source: String?) -> String? {
        guard let trimmed = source?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

// MARK: - Sync Planner & Durable State

/// Persisted per-day upload record used to prevent empty/partial-denial overwrites,
/// enforce monotonic `exportedAt`, and advance the contiguous `completedThroughDay` watermark.
public struct HealthUploadedDayRecord: Codable, Sendable, Equatable {
    public let day: HealthCalendarDay
    public let exportedAt: Date
    public let dayComplete: Bool
    public let hadNonEmptyMetrics: Bool
    public let populatedMetrics: Set<String>

    public init(
        day: HealthCalendarDay,
        exportedAt: Date,
        dayComplete: Bool,
        hadNonEmptyMetrics: Bool,
        populatedMetrics: Set<String> = []
    ) {
        self.day = day
        self.exportedAt = exportedAt
        self.dayComplete = dayComplete
        self.hadNonEmptyMetrics = hadNonEmptyMetrics
        self.populatedMetrics = populatedMetrics
    }

    private enum CodingKeys: String, CodingKey {
        case day
        case exportedAt
        case dayComplete
        case hadNonEmptyMetrics
        case populatedMetrics
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.day = try container.decode(HealthCalendarDay.self, forKey: .day)
        self.exportedAt = try container.decode(Date.self, forKey: .exportedAt)
        self.dayComplete = try container.decode(Bool.self, forKey: .dayComplete)
        self.hadNonEmptyMetrics = try container.decode(Bool.self, forKey: .hadNonEmptyMetrics)
        self.populatedMetrics = try container.decodeIfPresent(Set<String>.self, forKey: .populatedMetrics) ?? []
    }
}

public struct HealthSyncState: Codable, Sendable, Equatable {
    /// Days queued for retry (locked-phone, offline, failed, or unverified empty days).
    public var pendingDays: Set<HealthCalendarDay>
    /// Previously uploaded day records keyed by ISO day string (`YYYY-MM-DD`).
    public var uploadedDays: [String: HealthUploadedDayRecord]
    /// Most recent successful upload timestamp across any day.
    public var lastExportDate: Date?
    /// Contiguous watermark: EVERY day `<= completedThroughDay` is verified complete & synced.
    /// Never jumps over a missing/failed gap day.
    public var completedThroughDay: HealthCalendarDay?
    /// Set when an observer wakeup arrives mid-pass or when a pass hits its batch cap,
    /// ensuring a follow-up pass runs right after the current pass finishes.
    public var needsFollowUpPass: Bool
    /// Rotating cursor of the most recently attempted backlog day so unresolved empty
    /// historical days move to the back of the queue instead of starving newer backlog days.
    public var lastAttemptedBacklogDay: HealthCalendarDay?

    public init(
        pendingDays: Set<HealthCalendarDay> = [],
        uploadedDays: [String: HealthUploadedDayRecord] = [:],
        lastExportDate: Date? = nil,
        completedThroughDay: HealthCalendarDay? = nil,
        needsFollowUpPass: Bool = false,
        lastAttemptedBacklogDay: HealthCalendarDay? = nil
    ) {
        self.pendingDays = pendingDays
        self.uploadedDays = uploadedDays
        self.lastExportDate = lastExportDate
        self.completedThroughDay = completedThroughDay
        self.needsFollowUpPass = needsFollowUpPass
        self.lastAttemptedBacklogDay = lastAttemptedBacklogDay
    }

    private enum CodingKeys: String, CodingKey {
        case pendingDays
        case uploadedDays
        case lastExportDate
        case completedThroughDay
        case lastCompletedDay // legacy key migration
        case needsFollowUpPass
        case lastAttemptedBacklogDay
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.pendingDays = try container.decodeIfPresent(Set<HealthCalendarDay>.self, forKey: .pendingDays) ?? []
        self.uploadedDays = try container.decodeIfPresent([String: HealthUploadedDayRecord].self, forKey: .uploadedDays) ?? [:]
        self.lastExportDate = try container.decodeIfPresent(Date.self, forKey: .lastExportDate)
        if let explicitCompletedThrough = try container.decodeIfPresent(HealthCalendarDay.self, forKey: .completedThroughDay) {
            self.completedThroughDay = explicitCompletedThrough
        } else if let legacyLastCompleted = try container.decodeIfPresent(HealthCalendarDay.self, forKey: .lastCompletedDay) {
            self.completedThroughDay = Self.computeContiguousCompletedThrough(
                uploadedDays: self.uploadedDays,
                fallbackCap: legacyLastCompleted
            )
        } else {
            self.completedThroughDay = nil
        }
        self.needsFollowUpPass = try container.decodeIfPresent(Bool.self, forKey: .needsFollowUpPass) ?? false
        self.lastAttemptedBacklogDay = try container.decodeIfPresent(HealthCalendarDay.self, forKey: .lastAttemptedBacklogDay)
    }

    private static func computeContiguousCompletedThrough(
        uploadedDays: [String: HealthUploadedDayRecord],
        fallbackCap: HealthCalendarDay
    ) -> HealthCalendarDay? {
        let completedDays = uploadedDays.values
            .filter { $0.dayComplete }
            .map(\.day)
            .sorted()
        guard let earliest = completedDays.first else {
            return nil
        }
        let completedSet = Set(completedDays)
        var contiguous = earliest
        let utc = TimeZone(secondsFromGMT: 0)!
        while contiguous < fallbackCap {
            let next = contiguous.addingDays(1, in: utc)
            if completedSet.contains(next) {
                contiguous = next
            } else {
                break
            }
        }
        return contiguous
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pendingDays, forKey: .pendingDays)
        try container.encode(uploadedDays, forKey: .uploadedDays)
        try container.encodeIfPresent(lastExportDate, forKey: .lastExportDate)
        try container.encodeIfPresent(completedThroughDay, forKey: .completedThroughDay)
        try container.encode(needsFollowUpPass, forKey: .needsFollowUpPass)
        try container.encodeIfPresent(lastAttemptedBacklogDay, forKey: .lastAttemptedBacklogDay)
    }
}

public struct HealthSyncPlan: Sendable, Equatable {
    public let days: [HealthCalendarDay]
    public let hasMoreBacklog: Bool
    /// Backlog days selected for this pass in round-robin rotation order.
    public let backlogDays: [HealthCalendarDay]

    public init(
        days: [HealthCalendarDay],
        hasMoreBacklog: Bool,
        backlogDays: [HealthCalendarDay] = []
    ) {
        self.days = days
        self.hasMoreBacklog = hasMoreBacklog
        self.backlogDays = backlogDays
    }
}

public enum HealthUploadDecision: Sendable, Equatable {
    case upload
    case skipQueryFailed
    case skipEmptyOverwriteProtection
    case skipPartialMetricDropProtection(missingMetrics: [String])
    case skipDayCompleteDowngrade
}

public enum HealthSyncPlanner {
    public static let defaultRollingLookbackDays = 2
    public static let defaultMaxDaysPerPass = 7
    public static let defaultStaleThreshold: TimeInterval = 24 * 3600

    /// Returns a stable, filesystem- and UserDefaults-safe namespace key derived from the
    /// canonicalized server origin (`scheme://host[:port]`) so switching servers never shares
    /// persisted `HealthSyncState` watermarks or cached day snapshots.
    public static func serverNamespace(for normalizedBaseURL: URL) -> String {
        let scheme = (normalizedBaseURL.scheme ?? "https").lowercased()
        let host = (normalizedBaseURL.host ?? normalizedBaseURL.absoluteString).lowercased()
        let portSegment: String
        if let port = normalizedBaseURL.port,
           !((scheme == "https" && port == 443) || (scheme == "http" && port == 80)) {
            portSegment = ":\(port)"
        } else {
            portSegment = ""
        }
        let canonical = "\(scheme)://\(host)\(portSegment)"
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Returns a strictly monotonic `exportedAt` timestamp for `day`, ensuring we never
    /// emit an `exportedAt <= previousExportedAt` even across backwards clock steps or sub-second retries.
    public static func nextMonotonicExportedAt(now: Date, previousExportedAt: Date?) -> Date {
        guard let previousExportedAt else { return now }
        let minimumNext = previousExportedAt.addingTimeInterval(1.0)
        return max(now, minimumNext)
    }

    /// Computes the ordered batch of calendar days (oldest first) for one sync pass:
    /// - Rolling window: `today` + `rollingLookbackDays` prior days (default: 3 days total).
    /// - All durable `pendingDays` (`<= today`).
    /// - All unresolved gap days from `completedThroughDay + 1` through `today` that are not yet
    ///   recorded with `dayComplete == true`.
    /// Never silently drops older backlog days — instead caps each pass to `maxDaysPerPass`
    /// (default 7) and signals `hasMoreBacklog = true` so subsequent passes drain the rest cleanly.
    public static func planSyncPass(
        now: Date,
        timeZone: TimeZone,
        state: HealthSyncState,
        rollingLookbackDays: Int = defaultRollingLookbackDays,
        maxDaysPerPass: Int = defaultMaxDaysPerPass
    ) -> HealthSyncPlan {
        let today = HealthCalendarDay(date: now, timeZone: timeZone)
        var rollingSet = Set<HealthCalendarDay>()
        var backlogSet = Set<HealthCalendarDay>()

        // 1. Rolling window: today + N prior days (ALWAYS prioritized so unresolved older days
        //    can never starve today's or recent days' exports).
        for offset in 0...max(0, rollingLookbackDays) {
            rollingSet.insert(today.addingDays(-offset, in: timeZone))
        }

        // 2. Durable pending days (do not schedule future days relative to `today`).
        for pending in state.pendingDays where pending <= today {
            if !rollingSet.contains(pending) {
                backlogSet.insert(pending)
            }
        }

        // 3. Contiguous catch-up from completedThroughDay + 1 ... today (no silent 30-day drop).
        if let completedThrough = state.completedThroughDay, completedThrough < today {
            var cursor = completedThrough.addingDays(1, in: timeZone)
            while cursor <= today {
                let record = state.uploadedDays[cursor.isoString]
                if (record?.dayComplete != true || state.pendingDays.contains(cursor)),
                   !rollingSet.contains(cursor) {
                    backlogSet.insert(cursor)
                }
                cursor = cursor.addingDays(1, in: timeZone)
            }
        }

        let limit = max(1, maxDaysPerPass)
        let sortedRolling = rollingSet.sorted()
        let sortedBacklog = backlogSet.sorted()
        let rotatedBacklog: [HealthCalendarDay]
        if let cursor = state.lastAttemptedBacklogDay {
            let afterCursor = sortedBacklog.filter { $0 > cursor }
            let atOrBeforeCursor = sortedBacklog.filter { $0 <= cursor }
            rotatedBacklog = afterCursor + atOrBeforeCursor
        } else {
            rotatedBacklog = sortedBacklog
        }

        let totalCount = sortedRolling.count + rotatedBacklog.count

        if totalCount <= limit {
            return HealthSyncPlan(
                days: rotatedBacklog + sortedRolling,
                hasMoreBacklog: false,
                backlogDays: rotatedBacklog
            )
        }

        // Prioritize the rolling window (newest days first if limit < rolling.count),
        // then fill remaining slots from the rotated backlog queue in exact rotation order
        // (preserving rotation order for execution AND checkpointing so interrupted passes
        // advance cleanly through the backlog instead of re-attempting the same leading days).
        let chosenRolling: [HealthCalendarDay]
        if sortedRolling.count <= limit {
            chosenRolling = sortedRolling
        } else {
            chosenRolling = Array(sortedRolling.suffix(limit))
        }
        let backlogSlots = max(0, limit - chosenRolling.count)
        let chosenBacklog = Array(rotatedBacklog.prefix(backlogSlots))
        let chosen = chosenBacklog + chosenRolling
        return HealthSyncPlan(
            days: chosen,
            hasMoreBacklog: totalCount > chosen.count,
            backlogDays: chosenBacklog
        )
    }

    /// Advances the rotating backlog cursor so unresolved/empty historical days rotate behind
    /// later backlog days on subsequent catch-up passes without advancing `completedThroughDay`.
    public static func recordBacklogAttempt(in state: inout HealthSyncState, day: HealthCalendarDay) {
        state.lastAttemptedBacklogDay = day
    }

    /// Convenience wrapper returning the planned batch of days for this pass.
    public static func daysToSync(
        now: Date,
        timeZone: TimeZone,
        state: HealthSyncState,
        rollingLookbackDays: Int = defaultRollingLookbackDays,
        maxDaysPerPass: Int = defaultMaxDaysPerPass
    ) -> [HealthCalendarDay] {
        planSyncPass(
            now: now,
            timeZone: timeZone,
            state: state,
            rollingLookbackDays: rollingLookbackDays,
            maxDaysPerPass: maxDaysPerPass
        ).days
    }

    /// Evaluates whether a built (and previously-merged) document is safe to upload for `day`.
    /// Prevents:
    /// - uploading a failed query result,
    /// - clobbering a previously non-empty day with an empty snapshot,
    /// - silently dropping any previously populated metric (partial HealthKit read denial),
    /// - downgrading an already-complete day (`dayComplete: true` -> `false`).
    public static func uploadDecision(
        for document: HealthDayDocument,
        querySucceeded: Bool,
        previousRecord: HealthUploadedDayRecord?
    ) -> HealthUploadDecision {
        guard querySucceeded else {
            return .skipQueryFailed
        }
        if document.isEmpty {
            return .skipEmptyOverwriteProtection
        }
        if let previousRecord {
            if previousRecord.dayComplete && !document.dayComplete {
                return .skipDayCompleteDowngrade
            }
            if !previousRecord.populatedMetrics.isEmpty {
                let currentMetrics = document.populatedMetricNames
                let missing = previousRecord.populatedMetrics.subtracting(currentMetrics)
                if !missing.isEmpty {
                    return .skipPartialMetricDropProtection(missingMetrics: missing.sorted())
                }
            }
        }
        return .upload
    }

    /// Updates `HealthSyncState` after a confirmed `200`/`204` upload for `day`,
    /// advancing `completedThroughDay` ONLY contiguously (never jumping over an incomplete gap).
    public static func recordSuccess(
        in state: inout HealthSyncState,
        day: HealthCalendarDay,
        exportedAt: Date,
        dayComplete: Bool,
        populatedMetrics: Set<String>,
        retentionDays: Int = 60,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) {
        state.pendingDays.remove(day)
        let priorMetrics = state.uploadedDays[day.isoString]?.populatedMetrics ?? []
        let combinedMetrics = priorMetrics.union(populatedMetrics)
        let record = HealthUploadedDayRecord(
            day: day,
            exportedAt: exportedAt,
            dayComplete: dayComplete,
            hadNonEmptyMetrics: !combinedMetrics.isEmpty,
            populatedMetrics: combinedMetrics
        )
        state.uploadedDays[day.isoString] = record
        if state.lastExportDate == nil || exportedAt > state.lastExportDate! {
            state.lastExportDate = exportedAt
        }
        advanceContiguousWatermark(in: &state, candidateDay: day, dayComplete: dayComplete, timeZone: timeZone)
        pruneUploadedDays(in: &state, retentionDays: retentionDays, now: now, timeZone: timeZone)
    }

    /// Reconciles local `HealthSyncState` after a typed `409 Conflict` response from the server,
    /// using the server's actual `currentExportedAt` and `currentDayComplete` metadata.
    /// If the server holds an incomplete snapshot while we wanted to upload a complete one,
    /// keeps `day` pending so the next pass retries with a strictly newer monotonic `exportedAt`.
    public static func reconcileServerConflict(
        in state: inout HealthSyncState,
        day: HealthCalendarDay,
        serverExportedAt: Date,
        serverDayComplete: Bool,
        localWantedDayComplete: Bool,
        retentionDays: Int = 60,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) {
        let existing = state.uploadedDays[day.isoString]
        let mergedExportedAt = max(serverExportedAt, existing?.exportedAt ?? serverExportedAt)
        let mergedComplete = serverDayComplete || (existing?.dayComplete ?? false)
        let record = HealthUploadedDayRecord(
            day: day,
            exportedAt: mergedExportedAt,
            dayComplete: mergedComplete,
            hadNonEmptyMetrics: existing?.hadNonEmptyMetrics ?? true,
            populatedMetrics: existing?.populatedMetrics ?? []
        )
        state.uploadedDays[day.isoString] = record

        if state.lastExportDate == nil || serverExportedAt > state.lastExportDate! {
            state.lastExportDate = serverExportedAt
        }

        if serverDayComplete {
            state.pendingDays.remove(day)
            advanceContiguousWatermark(in: &state, candidateDay: day, dayComplete: true, timeZone: timeZone)
        } else if localWantedDayComplete {
            // Server has an older/incomplete snapshot with a clock ahead of our previous exportedAt:
            // keep pending so the next pass retries with monotonic exportedAt > serverExportedAt.
            state.pendingDays.insert(day)
        } else {
            // Intraday conflict: server already has a newer intraday snapshot for this incomplete day.
            state.pendingDays.remove(day)
        }

        pruneUploadedDays(in: &state, retentionDays: retentionDays, now: now, timeZone: timeZone)
    }

    /// Marks a day as pending retry (e.g., locked phone, unverified empty day, or transient upload failure).
    public static func recordPending(in state: inout HealthSyncState, day: HealthCalendarDay) {
        state.pendingDays.insert(day)
    }

    /// Returns `true` when the last successful export is missing or older than `threshold` (default 24h).
    public static func isStale(
        lastExportDate: Date?,
        now: Date,
        threshold: TimeInterval = defaultStaleThreshold
    ) -> Bool {
        guard let lastExportDate else { return true }
        return now.timeIntervalSince(lastExportDate) > threshold
    }

    // MARK: - Watermark Helpers

    private static func advanceContiguousWatermark(
        in state: inout HealthSyncState,
        candidateDay: HealthCalendarDay,
        dayComplete: Bool,
        timeZone: TimeZone
    ) {
        guard dayComplete else { return }

        if state.completedThroughDay == nil {
            // Initialize contiguous watermark only if no older pending days exist before `candidateDay`.
            let hasOlderPending = state.pendingDays.contains { $0 < candidateDay }
            if !hasOlderPending {
                state.completedThroughDay = candidateDay
            } else {
                return
            }
        }

        while let current = state.completedThroughDay {
            let next = current.addingDays(1, in: timeZone)
            guard let nextRecord = state.uploadedDays[next.isoString],
                  nextRecord.dayComplete,
                  !state.pendingDays.contains(next)
            else {
                break
            }
            state.completedThroughDay = next
        }
    }

    private static func pruneUploadedDays(
        in state: inout HealthSyncState,
        retentionDays: Int,
        now: Date,
        timeZone: TimeZone
    ) {
        let cutoff = HealthCalendarDay(date: now, timeZone: timeZone).addingDays(-max(7, retentionDays), in: timeZone)
        state.uploadedDays = state.uploadedDays.filter { _, value in
            // Never prune unresolved records newer than `completedThroughDay`.
            if let watermark = state.completedThroughDay, value.day > watermark {
                return true
            }
            return value.day >= cutoff
        }
    }
}
