import Foundation
import XCTest
@testable import AutomationMobileCore

final class HealthDayExporterTests: XCTestCase {
    // Use an IANA identifier accepted by the server. A fixed offset encodes as GMT+0400.
    private let gmtPlus4TZ = TimeZone(identifier: "Asia/Tbilisi")!
    private let newYorkTZ = TimeZone(identifier: "America/New_York")!

    private func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int,
        _ second: Int = 0,
        timeZone: TimeZone? = nil
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone ?? gmtPlus4TZ
        let comps = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        return cal.date(from: comps)!
    }

    // MARK: - All 31 Metrics & Exact Wire Units

    func testAll31MetricsExportExactNamesUnitsAndShapes() throws {
        XCTAssertEqual(HealthMetricName.allCases.count, 31)

        let day = HealthCalendarDay(year: 2026, month: 6, day: 15)
        let t0800 = makeDate(2026, 6, 15, 8, 0, 0)
        let t0815 = makeDate(2026, 6, 15, 8, 15, 0)
        let t081530 = makeDate(2026, 6, 15, 8, 15, 30)
        let t0900 = makeDate(2026, 6, 15, 9, 0, 0)
        let batchStartedAt = makeDate(2026, 6, 16, 0, 10, 0)
        let exportedAt = makeDate(2026, 6, 16, 0, 10, 4)

        var scalars: [HealthMetricName: [HealthScalarSample]] = [:]
        scalars[.stepCount] = [
            HealthScalarSample(date: t0815, value: 42.75, source: "Synthetic Watch"),
        ]
        scalars[.activeEnergy] = [
            HealthScalarSample(date: t0815, value: 18.4, source: "Synthetic Watch"),
        ]
        scalars[.appleExerciseTime] = [
            HealthScalarSample(date: t0815, value: 1, source: "Synthetic Watch"),
        ]
        scalars[.appleStandHour] = [
            HealthScalarSample(date: t0800, value: 1, source: "Synthetic Watch"),
            HealthScalarSample(date: t0900, value: 1, source: "Synthetic Watch"),
        ]
        scalars[.weightBodyMass] = [
            HealthScalarSample(date: t0800, value: 175.4, source: "Synthetic Scale"),
        ]
        scalars[.restingHeartRate] = [
            HealthScalarSample(date: t0900, value: 58, source: "Synthetic Watch"),
        ]
        scalars[.heartRateVariability] = [
            HealthScalarSample(date: t0800, value: 46.2, source: "Synthetic Watch"),
        ]
        scalars[.appleStandTime] = [
            HealthScalarSample(date: t0815, value: 3.5, source: "Synthetic Watch"),
        ]
        scalars[.appleSleepingWristTemperature] = [
            HealthScalarSample(date: t0800, value: 97.6, source: "Synthetic Watch"),
        ]
        scalars[.bloodOxygenSaturation] = [
            HealthScalarSample(date: t0800, value: 0.98, source: "Synthetic Watch"),
        ]
        scalars[.breathingDisturbances] = [
            HealthScalarSample(date: t0800, value: 1.5, source: "Synthetic Watch"),
        ]
        scalars[.flightsClimbed] = [
            HealthScalarSample(date: t0815, value: 2.5, source: "Synthetic Phone"),
        ]
        scalars[.timeInDaylight] = [
            HealthScalarSample(date: t0900, value: 14.5, source: "Synthetic Watch"),
        ]
        scalars[.walkingAsymmetryPercentage] = [
            HealthScalarSample(date: t0900, value: 0.02, source: "Synthetic Phone"),
        ]
        scalars[.walkingDoubleSupportPercentage] = [
            HealthScalarSample(date: t0900, value: 0.285, source: "Synthetic Phone"),
        ]
        scalars[.walkingHeartRateAverage] = [
            HealthScalarSample(date: t0900, value: 94.5, source: "Synthetic Watch"),
        ]
        scalars[.walkingRunningDistance] = [
            HealthScalarSample(date: t0815, value: 0.125, source: "Synthetic Watch"),
        ]
        scalars[.walkingSpeed] = [
            HealthScalarSample(date: t0815, value: 3.1, source: "Synthetic Phone"),
        ]
        scalars[.walkingStepLength] = [
            HealthScalarSample(date: t0815, value: 28.4, source: "Synthetic Phone"),
        ]

        for metric: HealthMetricName in [.runningStrideLength, .runningGroundContactTime,
            .runningVerticalOscillation, .runningSpeed, .runningPower, .runningCadence] {
            scalars[metric] = [HealthScalarSample(date: t0815, value: 12.75, source: "Synthetic Watch")]
        }

        for metric: HealthMetricName in [.vo2Max, .cardioRecovery, .mindfulMinutes] {
            scalars[metric] = [HealthScalarSample(date: t081530, value: 21.25, source: "Synthetic Watch")]
        }
        let pressure = try XCTUnwrap(HealthBloodPressureSample(date: t081530, systolic: [120],
                                                              diastolic: [80], source: "Synthetic Cuff"))

        let hrSamples = [
            HealthHeartRateSample(date: t0815, bpm: 64, source: "Synthetic Watch"),
            HealthHeartRateSample(date: t081530, bpm: 74, source: "Synthetic Watch"),
        ]

        let sleepIntervals = [
            HealthSleepInterval(
                start: makeDate(2026, 6, 14, 23, 0),
                end: makeDate(2026, 6, 15, 3, 0),
                stage: .asleepCore,
                source: "Synthetic Watch"
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 3, 0),
                end: makeDate(2026, 6, 15, 5, 0),
                stage: .asleepDeep,
                source: "Synthetic Watch"
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 5, 0),
                end: makeDate(2026, 6, 15, 7, 0),
                stage: .asleepREM,
                source: "Synthetic Watch"
            ),
        ]

        let input = HealthDayInput(
            day: day,
            timeZone: gmtPlus4TZ,
            exportedAt: exportedAt,
            queriedThrough: batchStartedAt,
            querySucceeded: true,
            scalarSamples: scalars,
            heartRateSamples: hrSamples,
            sleepIntervals: sleepIntervals,
            bloodPressureSamples: [pressure]
        )

        let doc = HealthDayExporter.buildDocument(from: input)
        XCTAssertEqual(doc.schemaVersion, 1)
        XCTAssertEqual(doc.day, "2026-06-15")
        XCTAssertEqual(doc.dayComplete, true)
        XCTAssertEqual(doc.data.metrics.count, 31)
        XCTAssertEqual(doc.metricLastSampleAt.count, 31)

        let jsonData = try HealthDayExporter.encodeJSON(doc)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertEqual(root["schemaVersion"] as? Int, 1)
        XCTAssertEqual(root["dayComplete"] as? Bool, true)

        let dataObj = try XCTUnwrap(root["data"] as? [String: Any])
        let metrics = try XCTUnwrap(dataObj["metrics"] as? [[String: Any]])
        XCTAssertEqual(metrics.count, 31)

        var byName: [String: [String: Any]] = [:]
        for m in metrics {
            let name = try XCTUnwrap(m["name"] as? String)
            byName[name] = m
        }

        let expectedUnits: [String: String] = [
            "step_count": "count",
            "active_energy": "kcal",
            "apple_exercise_time": "min",
            "apple_stand_hour": "count",
            "weight_body_mass": "lb",
            "sleep_analysis": "hr",
            "resting_heart_rate": "count/min",
            "heart_rate_variability": "ms",
            "heart_rate": "count/min",
            "apple_stand_time": "min",
            "apple_sleeping_wrist_temperature": "degF",
            "blood_oxygen_saturation": "%",
            "breathing_disturbances": "count",
            "flights_climbed": "count",
            "time_in_daylight": "min",
            "walking_asymmetry_percentage": "%",
            "walking_double_support_percentage": "%",
            "walking_heart_rate_average": "count/min",
            "walking_running_distance": "mi",
            "walking_speed": "mi/hr",
            "walking_step_length": "in",
            "running_stride_length": "m",
            "running_ground_contact_time": "ms",
            "running_vertical_oscillation": "cm",
            "running_speed": "mi/hr",
            "running_power": "W",
            "running_cadence": "count/min",
            "vo2_max": "ml/(kg·min)",
            "mindful_minutes": "min",
            "cardio_recovery": "count/min",
            "blood_pressure": "mmHg",
        ]
        XCTAssertEqual(expectedUnits.count, 31)

        for (metricName, expectedUnit) in expectedUnits {
            let entry = try XCTUnwrap(byName[metricName], "Missing metric \(metricName)")
            XCTAssertEqual(entry["units"] as? String, expectedUnit, "Wrong wire unit for \(metricName)")
        }

        for name in ["vo2_max", "mindful_minutes", "cardio_recovery"] {
            let rows = try XCTUnwrap(byName[name]?["data"] as? [[String: Any]])
            XCTAssertEqual(rows.first?["date"] as? String, "2026-06-15 08:15:00 +0400")
            XCTAssertEqual(rows.first?["qty"] as? Double, 21.25)
            XCTAssertEqual(doc.metricLastSampleAt[name], "2026-06-15T08:15:30+04:00")
        }
        let pairs = try XCTUnwrap(byName["blood_pressure"]?["data"] as? [[String: Any]])
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(Set(pairs[0].keys), ["date", "systolic", "diastolic", "source"])
        XCTAssertEqual(pairs[0]["date"] as? String, "2026-06-15 08:15:30 +0400")
        XCTAssertEqual(pairs[0]["systolic"] as? Double, 120)
        XCTAssertEqual(pairs[0]["diastolic"] as? Double, 80)
        XCTAssertEqual(pairs[0]["source"] as? String, "Synthetic Cuff")

        let stepRows = try XCTUnwrap(byName["step_count"]?["data"] as? [[String: Any]])
        XCTAssertEqual(stepRows[0]["date"] as? String, "2026-06-15 08:15:00 +0400")
        XCTAssertEqual(try XCTUnwrap(stepRows[0]["qty"] as? Double), 42.75, accuracy: 0.0001)

        let spo2Rows = try XCTUnwrap(byName["blood_oxygen_saturation"]?["data"] as? [[String: Any]])
        XCTAssertEqual(try XCTUnwrap(spo2Rows[0]["qty"] as? Double), 98.0, accuracy: 0.0001)

        let asymRows = try XCTUnwrap(byName["walking_asymmetry_percentage"]?["data"] as? [[String: Any]])
        XCTAssertEqual(try XCTUnwrap(asymRows[0]["qty"] as? Double), 2.0, accuracy: 0.0001)

        let dblRows = try XCTUnwrap(byName["walking_double_support_percentage"]?["data"] as? [[String: Any]])
        XCTAssertEqual(try XCTUnwrap(dblRows[0]["qty"] as? Double), 28.5, accuracy: 0.0001)

        let rhrRows = try XCTUnwrap(byName["resting_heart_rate"]?["data"] as? [[String: Any]])
        XCTAssertEqual(rhrRows[0]["date"] as? String, "2026-06-15 00:00:00 +0400")

        let hrRows = try XCTUnwrap(byName["heart_rate"]?["data"] as? [[String: Any]])
        XCTAssertEqual(try XCTUnwrap(hrRows[0]["Min"] as? Double), 64.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(hrRows[0]["Avg"] as? Double), 69.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(hrRows[0]["Max"] as? Double), 74.0, accuracy: 0.0001)

        let decoded = try JSONDecoder().decode(HealthDayDocument.self, from: jsonData)
        XCTAssertEqual(decoded, doc)
    }

    func testBloodPressureRequiresOneCompleteCorrelationAndPreservesCorrections() throws {
        let start = makeDate(2026, 6, 15, 9, 0)
        let end = makeDate(2026, 6, 16, 0, 0)
        func pair(_ systolic: [Double], _ diastolic: [Double], at date: Date) -> HealthBloodPressureSample? {
            .init(date: date, systolic: systolic, diastolic: diastolic, source: nil)
        }
        let invalid = [pair([120], [], at: start), pair([], [80], at: start),
                       pair([120, 122], [80], at: start), pair([120], [80, 81], at: start),
                       pair([0], [80], at: start), pair([120], [.nan], at: start)]
        XCTAssertTrue(invalid.allSatisfy { $0 == nil })
        var input = HealthDayInput(day: HealthCalendarDay(date: start, timeZone: gmtPlus4TZ),
                                   timeZone: gmtPlus4TZ, exportedAt: end, queriedThrough: end)
        input.bloodPressureSamples = [try XCTUnwrap(pair([110], [70], at: end))]
        input.scalarSamples[.bloodPressure] = [.init(date: start, value: 120, source: nil)]
        let absent = HealthDayExporter.buildDocument(from: input)
        XCTAssertNil(absent.metric(named: .bloodPressure))
        XCTAssertNil(absent.metricLastSampleAt["blood_pressure"])
        input.bloodPressureSamples = [try XCTUnwrap(pair([120], [80], at: start))]
        let first = HealthDayExporter.buildDocument(from: input)
        let restored = HealthDayExporter.mergePreservingPreviousMetrics(incoming: absent, previousDocument: first)
        XCTAssertEqual(restored.document, first)
        input.bloodPressureSamples = [try XCTUnwrap(pair([118], [78], at: start.addingTimeInterval(5)))]
        let corrected = HealthDayExporter.buildDocument(from: input)
        let merged = HealthDayExporter.mergePreservingPreviousMetrics(incoming: corrected, previousDocument: first)
        XCTAssertEqual(merged.document, corrected)
        XCTAssertEqual(merged.document.metricLastSampleAt["blood_pressure"], "2026-06-15T09:00:05+04:00")
    }

    func testRunningPermissionsAndCorrectionsPreservePriorMetrics() throws {
        let start = makeDate(2026, 6, 15, 9, 0)
        let end = makeDate(2026, 6, 16, 1, 0)
        var input = HealthDayInput(day: HealthCalendarDay(date: start, timeZone: gmtPlus4TZ),
                                   timeZone: gmtPlus4TZ, exportedAt: end, queriedThrough: end)
        input.scalarSamples[.stepCount] = [.init(date: start, value: 100, source: nil)]
        let denied = HealthDayExporter.buildDocument(from: input)
        XCTAssertEqual(denied.populatedMetricNames, ["step_count"])
        input.scalarSamples[.runningCadence] = [.init(date: start, value: 160, source: "Watch")]
        input.scalarSamples[.runningSpeed] = [.init(date: start, value: 7, source: "Watch")]
        let previous = HealthDayExporter.buildDocument(from: input)
        input.scalarSamples[.runningSpeed] = []
        input.scalarSamples[.runningCadence] = [.init(date: start.addingTimeInterval(10), value: 165, source: "Watch")]
        let fresh = HealthDayExporter.buildDocument(from: input)
        let merged = HealthDayExporter.mergePreservingPreviousMetrics(incoming: fresh, previousDocument: previous)
        XCTAssertEqual(merged.preservedMetricNames, ["running_speed"])
        XCTAssertEqual(merged.document.metric(named: .runningSpeed), previous.metric(named: .runningSpeed))
        XCTAssertEqual(merged.document.metric(named: .runningCadence), fresh.metric(named: .runningCadence))
        XCTAssertEqual(merged.document.metricLastSampleAt["running_cadence"], "2026-06-15T09:00:10+04:00")
    }

    func testFull25HourRunningDayFitsUploadLimit() throws {
        let start = makeDate(2026, 11, 1, 0, 0, timeZone: newYorkTZ)
        let end = makeDate(2026, 11, 2, 0, 0, timeZone: newYorkTZ)
        let rows = (0..<1500).map { HealthScalarSample(date: start.addingTimeInterval(Double($0 * 60)),
                                                        value: 123.456, source: "Synthetic Watch") }
        var input = HealthDayInput(day: HealthCalendarDay(date: start, timeZone: newYorkTZ),
                                   timeZone: newYorkTZ, exportedAt: end, queriedThrough: end)
        for metric: HealthMetricName in [.runningStrideLength, .runningGroundContactTime,
            .runningVerticalOscillation, .runningSpeed, .runningPower] {
            input.scalarSamples[metric] = rows
        }
        let doc = HealthDayExporter.buildDocument(from: input)
        XCTAssertEqual(doc.data.metrics.map { $0.data.count }, Array(repeating: 1500, count: 5))
        XCTAssertLessThan(try HealthDayExporter.encodeJSON(doc).count, 16 << 20)
    }

    // MARK: - Heart Rate Minute Bucketing & Pre-Aggregated Series Buckets

    func testHeartRatePreAggregatedBucketsTakePrecedenceAndPreserveOrder() throws {
        let day = HealthCalendarDay(year: 2026, month: 6, day: 15)
        let m1 = makeDate(2026, 6, 15, 10, 5, 0)
        let m2 = makeDate(2026, 6, 15, 10, 6, 0)
        let doc = HealthDayExporter.buildDocument(
            from: HealthDayInput(
                day: day,
                timeZone: gmtPlus4TZ,
                exportedAt: makeDate(2026, 6, 15, 11, 0, 0),
                queriedThrough: makeDate(2026, 6, 15, 11, 0, 0),
                heartRateBuckets: [
                    HealthHeartRateBucket(minuteStart: m2, minBPM: 130, avgBPM: 142.5, maxBPM: 155, source: "Watch"),
                    HealthHeartRateBucket(minuteStart: m1, minBPM: 110, avgBPM: 120.0, maxBPM: 128, source: "Watch"),
                ]
            )
        )
        let hrMetric = try XCTUnwrap(doc.metric(named: .heartRate))
        guard case .heartRate(let rows) = hrMetric.data else {
            return XCTFail("Expected heartRate rows")
        }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].date, "2026-06-15 10:05:00 +0400")
        XCTAssertEqual(rows[0].min, 110, accuracy: 0.0001)
        XCTAssertEqual(rows[1].date, "2026-06-15 10:06:00 +0400")
        XCTAssertEqual(rows[1].max, 155, accuracy: 0.0001)
    }

    // MARK: - DST Fallback Repeated Hour Bucketing

    func testDSTFallbackRepeatedHourPreservesDistinctHeartRateAndStandHourBuckets() throws {
        // America/New_York falls back on 2026-11-01 at 02:00 EDT (-0400) -> 01:00 EST (-0500).
        // 01:30 EDT = 05:30 UTC; 01:30 EST = 06:30 UTC (exactly 3600s later).
        let first0130EDT = try XCTUnwrap(HealthTimestampFormatter.parseRFC3339("2026-11-01T05:30:10Z"))
        let second0130EST = try XCTUnwrap(HealthTimestampFormatter.parseRFC3339("2026-11-01T06:30:10Z"))

        let (hrRows, _) = HealthDayExporter.aggregateHeartRate(
            [
                HealthHeartRateSample(date: first0130EDT, bpm: 62, source: "Watch"),
                HealthHeartRateSample(date: second0130EST, bpm: 78, source: "Watch"),
            ],
            timeZone: newYorkTZ
        )
        XCTAssertEqual(hrRows.count, 2, "DST repeated hour must NOT collapse into one minute bucket")
        XCTAssertEqual(hrRows[0].date, "2026-11-01 01:30:00 -0400")
        XCTAssertEqual(hrRows[0].avg, 62, accuracy: 0.0001)
        XCTAssertEqual(hrRows[1].date, "2026-11-01 01:30:00 -0500")
        XCTAssertEqual(hrRows[1].avg, 78, accuracy: 0.0001)

        // Same DST repeated hour for apple_stand_hour: 01:15 EDT (-0400) and 01:15 EST (-0500).
        let first0115EDT = try XCTUnwrap(HealthTimestampFormatter.parseRFC3339("2026-11-01T05:15:00Z"))
        let second0115EST = try XCTUnwrap(HealthTimestampFormatter.parseRFC3339("2026-11-01T06:15:00Z"))
        let stoodBuckets = HealthDayExporter.bucketStoodHours(
            [
                HealthScalarSample(date: first0115EDT, value: 1, source: "Watch"),
                HealthScalarSample(date: second0115EST, value: 1, source: "Watch"),
            ],
            timeZone: newYorkTZ
        )
        XCTAssertEqual(stoodBuckets.count, 2, "DST repeated hour stand hours must stay distinct")
        XCTAssertEqual(
            HealthTimestampFormatter.formatExportDate(stoodBuckets[0].date, timeZone: newYorkTZ),
            "2026-11-01 01:00:00 -0400"
        )
        XCTAssertEqual(
            HealthTimestampFormatter.formatExportDate(stoodBuckets[1].date, timeZone: newYorkTZ),
            "2026-11-01 01:00:00 -0500"
        )
    }

    // MARK: - Sleep Interval Merging, Nap Separation & Trailing inBed Attribution

    func testSleepMergerCrossMidnightAndWatchOverIPhoneDeduplication() throws {
        let wakeDay = HealthCalendarDay(year: 2026, month: 6, day: 15)

        let intervals: [HealthSleepInterval] = [
            HealthSleepInterval(
                start: makeDate(2026, 6, 14, 23, 0),
                end: makeDate(2026, 6, 15, 1, 0),
                stage: .asleepCore,
                source: "Apple Watch",
                sourcePriority: 100
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 1, 0),
                end: makeDate(2026, 6, 15, 2, 30),
                stage: .asleepDeep,
                source: "Apple Watch",
                sourcePriority: 100
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 2, 30),
                end: makeDate(2026, 6, 15, 3, 0),
                stage: .awake,
                source: "Apple Watch",
                sourcePriority: 100
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 3, 0),
                end: makeDate(2026, 6, 15, 5, 0),
                stage: .asleepCore,
                source: "Apple Watch",
                sourcePriority: 100
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 5, 0),
                end: makeDate(2026, 6, 15, 7, 0),
                stage: .asleepREM,
                source: "Apple Watch",
                sourcePriority: 100
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 14, 23, 15),
                end: makeDate(2026, 6, 15, 7, 30),
                stage: .asleepUnspecified,
                source: "iPhone",
                sourcePriority: 50
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 14, 22, 45),
                end: makeDate(2026, 6, 15, 7, 30),
                stage: .inBed,
                source: "iPhone",
                sourcePriority: 50
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 14, 23, 0),
                end: makeDate(2026, 6, 15, 7, 15),
                stage: .inBed,
                source: "Apple Watch",
                sourcePriority: 100
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 23, 20),
                end: makeDate(2026, 6, 16, 6, 45),
                stage: .asleepCore,
                source: "Apple Watch",
                sourcePriority: 100
            ),
        ]

        let result = try XCTUnwrap(HealthSleepMerger.summarize(intervals: intervals, forWakeDay: wakeDay, timeZone: gmtPlus4TZ))
        let row = result.row

        XCTAssertEqual(row.date, "2026-06-15 00:00:00 +0400")
        XCTAssertEqual(row.core, 4.0, accuracy: 0.0001)
        XCTAssertEqual(row.deep, 1.5, accuracy: 0.0001)
        XCTAssertEqual(row.rem, 2.0, accuracy: 0.0001)
        XCTAssertEqual(row.asleep, 0.5, accuracy: 0.0001)
        XCTAssertEqual(row.awake, 0.5, accuracy: 0.0001)
        XCTAssertEqual(row.inBed, 8.75, accuracy: 0.0001)
        XCTAssertEqual(row.totalSleep, row.asleep + row.core + row.deep + row.rem, accuracy: 0.0001)
        XCTAssertEqual(row.totalSleep, 8.0, accuracy: 0.0001)
    }

    func testSleepMergerDoesNotMergeEveningNapWithNightSleep() throws {
        // 19:00-19:45 nap on June 15 + 22:30-06:30 night sleep waking June 16 (2h45m gap > 90m).
        let intervals = [
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 19, 0),
                end: makeDate(2026, 6, 15, 19, 45),
                stage: .asleepCore,
                source: "Apple Watch"
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 22, 30),
                end: makeDate(2026, 6, 16, 6, 30),
                stage: .asleepCore,
                source: "Apple Watch"
            ),
        ]

        let day15 = try XCTUnwrap(
            HealthSleepMerger.summarize(intervals: intervals, forWakeDay: HealthCalendarDay(year: 2026, month: 6, day: 15), timeZone: gmtPlus4TZ)
        )
        XCTAssertEqual(day15.row.totalSleep, 0.75, accuracy: 0.0001, "June 15 should include ONLY the 45-min nap")

        let day16 = try XCTUnwrap(
            HealthSleepMerger.summarize(intervals: intervals, forWakeDay: HealthCalendarDay(year: 2026, month: 6, day: 16), timeZone: gmtPlus4TZ)
        )
        XCTAssertEqual(day16.row.totalSleep, 8.0, accuracy: 0.0001, "June 16 should include ONLY the 8h night sleep")
    }

    func testSleepMergerAttributesWakeDayFromLastAsleepEndNotTrailingInBedCrossingMidnight() throws {
        // Asleep ends at 23:40 on June 15, while trailing inBed and awake cross midnight to 00:20 on June 16.
        let intervals = [
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 20, 0),
                end: makeDate(2026, 6, 15, 23, 40),
                stage: .asleepCore,
                source: "Apple Watch"
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 23, 40),
                end: makeDate(2026, 6, 16, 0, 15),
                stage: .awake,
                source: "Apple Watch"
            ),
            HealthSleepInterval(
                start: makeDate(2026, 6, 15, 19, 55),
                end: makeDate(2026, 6, 16, 0, 20),
                stage: .inBed,
                source: "iPhone"
            ),
        ]

        let day15 = HealthSleepMerger.summarize(
            intervals: intervals,
            forWakeDay: HealthCalendarDay(year: 2026, month: 6, day: 15),
            timeZone: gmtPlus4TZ
        )
        XCTAssertNotNil(day15, "Session whose last asleep end is June 15 23:40 must attribute to June 15")
        XCTAssertEqual(try XCTUnwrap(day15).row.totalSleep, 3.0 + 40.0 / 60.0, accuracy: 0.0001)

        let day16 = HealthSleepMerger.summarize(
            intervals: intervals,
            forWakeDay: HealthCalendarDay(year: 2026, month: 6, day: 16),
            timeZone: gmtPlus4TZ
        )
        XCTAssertNil(day16, "Trailing inBed/awake past midnight must NOT move session to June 16")
    }

    // MARK: - Earliest-Query Timestamp, Partial Permission Denial Preservation & Upload Decisions

    func testDayCompleteRequiresEarliestQueryTimestampPostMidnight() {
        let day = HealthCalendarDay(year: 2026, month: 6, day: 15)
        let sample = [HealthMetricName.stepCount: [HealthScalarSample(date: makeDate(2026, 6, 15, 12, 0), value: 100)]]

        // Batch started at 23:59:55 (before midnight) even though exportedAt is 00:00:05 -> NOT complete!
        let straddlingMidnight = HealthDayExporter.buildDocument(
            from: HealthDayInput(
                day: day,
                timeZone: gmtPlus4TZ,
                exportedAt: makeDate(2026, 6, 16, 0, 0, 5),
                queriedThrough: makeDate(2026, 6, 15, 23, 59, 55),
                querySucceeded: true,
                scalarSamples: sample
            )
        )
        XCTAssertFalse(straddlingMidnight.dayComplete)

        // Batch started at 00:00:00 -> complete!
        let atMidnight = HealthDayExporter.buildDocument(
            from: HealthDayInput(
                day: day,
                timeZone: gmtPlus4TZ,
                exportedAt: makeDate(2026, 6, 16, 0, 0, 5),
                queriedThrough: makeDate(2026, 6, 16, 0, 0, 0),
                querySucceeded: true,
                scalarSamples: sample
            )
        )
        XCTAssertTrue(atMidnight.dayComplete)
    }

    func testPartialPermissionDenialPreservesPreviouslyExportedMetrics() throws {
        let day = HealthCalendarDay(year: 2026, month: 6, day: 15)
        let prevDoc = HealthDayExporter.buildDocument(
            from: HealthDayInput(
                day: day,
                timeZone: gmtPlus4TZ,
                exportedAt: makeDate(2026, 6, 16, 1, 0),
                queriedThrough: makeDate(2026, 6, 16, 1, 0),
                scalarSamples: [
                    .stepCount: [HealthScalarSample(date: makeDate(2026, 6, 15, 10, 0), value: 1000, source: "Watch")],
                    .restingHeartRate: [HealthScalarSample(date: makeDate(2026, 6, 15, 9, 0), value: 58, source: "Watch")],
                ]
            )
        )

        // Later HealthKit read returns steps updated to 1200, but resting_heart_rate is empty (revoked permission).
        let incomingPartial = HealthDayExporter.buildDocument(
            from: HealthDayInput(
                day: day,
                timeZone: gmtPlus4TZ,
                exportedAt: makeDate(2026, 6, 16, 2, 0),
                queriedThrough: makeDate(2026, 6, 16, 2, 0),
                scalarSamples: [
                    .stepCount: [HealthScalarSample(date: makeDate(2026, 6, 15, 10, 0), value: 1200, source: "Watch")],
                ]
            )
        )

        // Without cache merge, planner blocks partial metric drop!
        let priorRecord = HealthUploadedDayRecord(
            day: day,
            exportedAt: makeDate(2026, 6, 16, 1, 0),
            dayComplete: true,
            hadNonEmptyMetrics: true,
            populatedMetrics: prevDoc.populatedMetricNames
        )
        XCTAssertEqual(
            HealthSyncPlanner.uploadDecision(for: incomingPartial, querySucceeded: true, previousRecord: priorRecord),
            .skipPartialMetricDropProtection(missingMetrics: ["resting_heart_rate"])
        )

        // With mergePreservingPreviousMetrics, resting_heart_rate is preserved while step_count updates!
        let (merged, preserved) = HealthDayExporter.mergePreservingPreviousMetrics(
            incoming: incomingPartial,
            previousDocument: prevDoc
        )
        XCTAssertEqual(preserved, ["resting_heart_rate"])
        XCTAssertEqual(merged.populatedMetricNames, ["step_count", "resting_heart_rate"])
        XCTAssertNotNil(merged.metricLastSampleAt["resting_heart_rate"])
        XCTAssertEqual(
            HealthSyncPlanner.uploadDecision(for: merged, querySucceeded: true, previousRecord: priorRecord),
            .upload
        )
    }

    // MARK: - Contiguous Watermark, Astra's June 15 Regression & Batch-Capped Outage Catch-Up

    func testContiguousWatermarkNeverDropsFailedJune15WhenJune16Through19Succeed() {
        var state = HealthSyncState(
            pendingDays: [],
            uploadedDays: [:],
            lastExportDate: makeDate(2026, 6, 15, 1, 0),
            completedThroughDay: HealthCalendarDay(year: 2026, month: 6, day: 14)
        )

        // June 15 fails/is empty (NOT recorded complete).
        HealthSyncPlanner.recordPending(in: &state, day: HealthCalendarDay(year: 2026, month: 6, day: 15))

        // June 16, 17, 18, 19 all succeed with dayComplete = true!
        for d in 16...19 {
            let day = HealthCalendarDay(year: 2026, month: 6, day: d)
            HealthSyncPlanner.recordSuccess(
                in: &state,
                day: day,
                exportedAt: makeDate(2026, 6, d + 1, 1, 0),
                dayComplete: true,
                populatedMetrics: ["step_count"],
                now: makeDate(2026, 6, 20, 10, 0),
                timeZone: gmtPlus4TZ
            )
        }

        // Contiguous watermark MUST stay at June 14 (NOT jump to June 19)!
        XCTAssertEqual(state.completedThroughDay, HealthCalendarDay(year: 2026, month: 6, day: 14))

        // Even if pendingDays were somehow cleared, the contiguous watermark STILL schedules June 15!
        state.pendingDays.removeAll()
        let plan = HealthSyncPlanner.planSyncPass(
            now: makeDate(2026, 6, 20, 10, 0),
            timeZone: gmtPlus4TZ,
            state: state
        )
        XCTAssertTrue(
            plan.days.contains(HealthCalendarDay(year: 2026, month: 6, day: 15)),
            "June 15 MUST remain in the next sync plan until completed!"
        )
        // Completed days June 16 & 17 (outside 2-day rolling window) don't need redundant re-sync.
        XCTAssertFalse(plan.days.contains(HealthCalendarDay(year: 2026, month: 6, day: 16)))
        XCTAssertFalse(plan.days.contains(HealthCalendarDay(year: 2026, month: 6, day: 17)))

        // Now June 15 succeeds -> contiguous watermark MUST jump straight through June 19!
        HealthSyncPlanner.recordSuccess(
            in: &state,
            day: HealthCalendarDay(year: 2026, month: 6, day: 15),
            exportedAt: makeDate(2026, 6, 20, 10, 5),
            dayComplete: true,
            populatedMetrics: ["step_count"],
            now: makeDate(2026, 6, 20, 10, 5),
            timeZone: gmtPlus4TZ
        )
        XCTAssertEqual(state.completedThroughDay, HealthCalendarDay(year: 2026, month: 6, day: 19))
    }

    func testLongOutageOver40DaysBatchesWithoutSilentlyDroppingOldDays() {
        // 45-day outage: completedThroughDay = May 1, now = June 15 -> 45 unresolved days!
        let state = HealthSyncState(
            pendingDays: [],
            uploadedDays: [:],
            lastExportDate: makeDate(2026, 5, 2, 1, 0),
            completedThroughDay: HealthCalendarDay(year: 2026, month: 5, day: 1)
        )
        let plan = HealthSyncPlanner.planSyncPass(
            now: makeDate(2026, 6, 15, 10, 0),
            timeZone: gmtPlus4TZ,
            state: state,
            maxDaysPerPass: 7
        )
        XCTAssertTrue(plan.hasMoreBacklog)
        XCTAssertEqual(plan.days.count, 7)
        // Oldest backlog days (May 2–5) are included WITHOUT starving the rolling window (June 13–15)!
        XCTAssertEqual(
            plan.days.map(\.isoString),
            ["2026-05-02", "2026-05-03", "2026-05-04", "2026-05-05", "2026-06-13", "2026-06-14", "2026-06-15"]
        )
    }

    func testLegacyLastCompletedDayMigrationPreservesJune15Gap() throws {
        // Encode legacy 0945835 state shape (lastCompletedDay = June 19, June 15 missing from uploadedDays).
        let legacyJSON = """
        {
          "pendingDays": [],
          "uploadedDays": {
            "2026-06-14": {"day": "2026-06-14", "exportedAt": 803088000, "dayComplete": true, "hadNonEmptyMetrics": true},
            "2026-06-16": {"day": "2026-06-16", "exportedAt": 803260800, "dayComplete": true, "hadNonEmptyMetrics": true},
            "2026-06-17": {"day": "2026-06-17", "exportedAt": 803347200, "dayComplete": true, "hadNonEmptyMetrics": true},
            "2026-06-18": {"day": "2026-06-18", "exportedAt": 803433600, "dayComplete": true, "hadNonEmptyMetrics": true},
            "2026-06-19": {"day": "2026-06-19", "exportedAt": 803520000, "dayComplete": true, "hadNonEmptyMetrics": true}
          },
          "lastCompletedDay": "2026-06-19"
        }
        """
        let decoded = try JSONDecoder().decode(HealthSyncState.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.completedThroughDay, HealthCalendarDay(year: 2026, month: 6, day: 14))

        let plan = HealthSyncPlanner.planSyncPass(
            now: makeDate(2026, 6, 20, 10, 0),
            timeZone: gmtPlus4TZ,
            state: decoded
        )
        XCTAssertTrue(plan.days.contains(HealthCalendarDay(year: 2026, month: 6, day: 15)))
    }

    func testMergingIncompleteMiddayCacheNeverAssertsDayCompleteTrue() {
        let day = HealthCalendarDay(year: 2026, month: 6, day: 15)
        let middayCache = HealthDayExporter.buildDocument(from: HealthDayInput(
            day: day,
            timeZone: gmtPlus4TZ,
            exportedAt: makeDate(2026, 6, 15, 14, 0),
            queriedThrough: makeDate(2026, 6, 15, 14, 0),
            scalarSamples: [
                .stepCount: [HealthScalarSample(date: makeDate(2026, 6, 15, 12, 0), value: 3000)],
                .restingHeartRate: [HealthScalarSample(date: makeDate(2026, 6, 15, 0, 0), value: 58)],
            ]
        ))
        XCTAssertFalse(middayCache.dayComplete)

        let postMidnightPartial = HealthDayExporter.buildDocument(from: HealthDayInput(
            day: day,
            timeZone: gmtPlus4TZ,
            exportedAt: makeDate(2026, 6, 16, 1, 0),
            queriedThrough: makeDate(2026, 6, 16, 1, 0),
            scalarSamples: [
                .stepCount: [HealthScalarSample(date: makeDate(2026, 6, 15, 12, 0), value: 3000)],
            ]
        ))
        XCTAssertTrue(postMidnightPartial.dayComplete)

        let (merged, preserved) = HealthDayExporter.mergePreservingPreviousMetrics(
            incoming: postMidnightPartial,
            previousDocument: middayCache
        )
        XCTAssertEqual(preserved, ["resting_heart_rate"])
        XCTAssertFalse(merged.dayComplete, "Must not assert dayComplete=true when metrics were rescued from an incomplete cache")
    }

    // MARK: - Monotonic exportedAt & 409 Server Conflict Reconciliation

    func testMonotonicExportedAtAnd409Reconciliation() {
        let prev = makeDate(2026, 6, 16, 1, 0, 10)
        // Clock stepped backwards by 30 seconds -> still emits strictly newer timestamp!
        let backwardsClock = makeDate(2026, 6, 16, 0, 59, 40)
        let next = HealthSyncPlanner.nextMonotonicExportedAt(now: backwardsClock, previousExportedAt: prev)
        XCTAssertGreaterThan(next, prev)

        // 409 reconciliation when server has incomplete day (dayComplete: false) while local wanted complete:
        var state = HealthSyncState(completedThroughDay: HealthCalendarDay(year: 2026, month: 6, day: 14))
        let day15 = HealthCalendarDay(year: 2026, month: 6, day: 15)
        let serverTime = makeDate(2026, 6, 16, 2, 0, 0)
        HealthSyncPlanner.reconcileServerConflict(
            in: &state,
            day: day15,
            serverExportedAt: serverTime,
            serverDayComplete: false,
            localWantedDayComplete: true,
            now: makeDate(2026, 6, 16, 1, 59, 0),
            timeZone: gmtPlus4TZ
        )
        XCTAssertTrue(state.pendingDays.contains(day15), "Must stay pending so next pass retries with newer exportedAt")
        XCTAssertEqual(state.completedThroughDay, HealthCalendarDay(year: 2026, month: 6, day: 14))
        XCTAssertEqual(state.uploadedDays[day15.isoString]?.exportedAt, serverTime)
        XCTAssertEqual(state.uploadedDays[day15.isoString]?.dayComplete, false)

        // Next retry generates exportedAt strictly > serverTime!
        let retryExportedAt = HealthSyncPlanner.nextMonotonicExportedAt(
            now: makeDate(2026, 6, 16, 1, 59, 30),
            previousExportedAt: state.uploadedDays[day15.isoString]?.exportedAt
        )
        XCTAssertGreaterThan(retryExportedAt, serverTime)

        // 409 reconciliation when server already has dayComplete: true -> converges cleanly!
        HealthSyncPlanner.reconcileServerConflict(
            in: &state,
            day: day15,
            serverExportedAt: makeDate(2026, 6, 16, 3, 0, 0),
            serverDayComplete: true,
            localWantedDayComplete: true,
            now: makeDate(2026, 6, 16, 3, 5, 0),
            timeZone: gmtPlus4TZ
        )
        XCTAssertFalse(state.pendingDays.contains(day15))
        XCTAssertEqual(state.completedThroughDay, day15)
    }

    func testPassA_EmptyHistoricalDaysRotateBackSoLaterNonEmptyDaysNeverStarve() {
        // 4 empty historical days (June 2–5) + 7 non-empty historical days (June 6–12) + 3 rolling days (June 13–15).
        // With maxDaysPerPass = 7 and rollingLookbackDays = 2, each pass has 4 backlog slots.
        let now = makeDate(2026, 6, 15, 10, 0)
        let emptyDays: Set<HealthCalendarDay> = [
            HealthCalendarDay(year: 2026, month: 6, day: 2),
            HealthCalendarDay(year: 2026, month: 6, day: 3),
            HealthCalendarDay(year: 2026, month: 6, day: 4),
            HealthCalendarDay(year: 2026, month: 6, day: 5),
        ]
        var state = HealthSyncState(
            pendingDays: [],
            uploadedDays: [:],
            lastExportDate: makeDate(2026, 6, 2, 1, 0),
            completedThroughDay: HealthCalendarDay(year: 2026, month: 6, day: 1)
        )

        var syncedHistoricalDays = Set<HealthCalendarDay>()

        for passIndex in 1...4 {
            let plan = HealthSyncPlanner.planSyncPass(
                now: now,
                timeZone: gmtPlus4TZ,
                state: state,
                rollingLookbackDays: 2,
                maxDaysPerPass: 7
            )
            XCTAssertEqual(plan.backlogDays.count, 4, "Pass \(passIndex) should allocate 4 backlog slots")
            var attempted = Set<HealthCalendarDay>()
            for day in plan.backlogDays {
                if emptyDays.contains(day) {
                    HealthSyncPlanner.recordPending(in: &state, day: day)
                } else {
                    HealthSyncPlanner.recordSuccess(
                        in: &state,
                        day: day,
                        exportedAt: makeDate(2026, 6, 15, 10, passIndex),
                        dayComplete: true,
                        populatedMetrics: ["step_count"],
                        now: now,
                        timeZone: gmtPlus4TZ
                    )
                    syncedHistoricalDays.insert(day)
                }
                attempted.insert(day)
                if let cursor = plan.backlogDays.last(where: { attempted.contains($0) }) {
                    HealthSyncPlanner.recordBacklogAttempt(in: &state, day: cursor)
                }
            }
        }

        // All 7 non-empty historical days (June 6–12) MUST have been selected and synced!
        let expectedSynced = Set((6...12).map { HealthCalendarDay(year: 2026, month: 6, day: $0) })
        XCTAssertEqual(syncedHistoricalDays, expectedSynced, "Later non-empty historical days must never starve behind 4 empty days")
        // Contiguous watermark MUST still stay at June 1 while June 2–5 remain unresolved!
        XCTAssertEqual(state.completedThroughDay, HealthCalendarDay(year: 2026, month: 6, day: 1))
    }

    func testPassA_ServerNamespaceIsStableAndDistinctAcrossServers() throws {
        let a1 = try SetupBundle.normalizeOriginURL("https://SERVER-A.example.ts.net:443/extra")
        let a2 = try SetupBundle.normalizeOriginURL("https://server-a.example.ts.net")
        let b1 = try SetupBundle.normalizeOriginURL("https://server-b.example.ts.net")
        XCTAssertEqual(
            HealthSyncPlanner.serverNamespace(for: a1),
            HealthSyncPlanner.serverNamespace(for: a2)
        )
        XCTAssertNotEqual(
            HealthSyncPlanner.serverNamespace(for: a1),
            HealthSyncPlanner.serverNamespace(for: b1)
        )
    }
}
