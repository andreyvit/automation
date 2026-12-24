#if canImport(HealthKit)
import AutomationMobileCore
import BackgroundTasks
import Foundation
import HealthKit
import Observation
import UIKit

/// Thread-safe one-shot guard guaranteeing a HealthKit observer `completionHandler`
/// is invoked exactly once on every exit path (including timeout, cancellation, or early return).
private final class ObserverCompletionGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (() -> Void)?

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    func complete() {
        let closure: (() -> Void)? = lock.withLock {
            let existing = handler
            handler = nil
            return existing
        }
        closure?()
    }

    deinit {
        complete()
    }
}

/// Thread-safe one-shot guard ensuring `BGAppRefreshTask.setTaskCompleted(success:)`
/// is invoked exactly once across normal completion and expiration.
private final class BackgroundTaskGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var task: BGAppRefreshTask?

    init(_ task: BGAppRefreshTask) {
        self.task = task
    }

    func complete(success: Bool) {
        let pending: BGAppRefreshTask? = lock.withLock {
            let existing = task
            task = nil
            return existing
        }
        pending?.setTaskCompleted(success: success)
    }

    deinit {
        complete(success: false)
    }
}

private enum HealthQueryFailure: Error, Sendable {
    case databaseInaccessible
    case queryFailed(metric: String, description: String)
}

@MainActor
@Observable
final class HealthSyncManager {
    nonisolated static let backgroundRefreshTaskIdentifier = "com.tarantsov.automation.mobile.healthsync"
    private static let stateDefaultsKey = "mobile.health.syncState.v1"
    private nonisolated static let observerSyncBudgetSeconds: Double = 20.0

    // MARK: - Observable UI State

    private(set) var lastExportDate: Date?
    private(set) var lastError: String?
    private(set) var isSyncing: Bool = false
    private(set) var pendingDayCount: Int = 0
    private(set) var authorizationRequested: Bool = false
    private(set) var hasPermanentError: Bool = false

    var isStale: Bool {
        HealthSyncPlanner.isStale(lastExportDate: lastExportDate, now: Date())
    }

    var statusSummaryLine: String {
        if isSyncing {
            return "Health sync · syncing…"
        }
        let timeString: String
        if let lastExportDate {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "HH:mm"
            timeString = formatter.string(from: lastExportDate)
        } else {
            timeString = "never"
        }
        if let lastError, !lastError.isEmpty {
            return "Health sync · last export \(timeString) · \(lastError)"
        }
        if lastExportDate == nil {
            return "Health sync · waiting for first export"
        }
        return "Health sync · last export \(timeString) · OK"
    }

    // MARK: - Private State

    private let healthStore: HKHealthStore
    private let defaults: UserDefaults
    private let cacheDirectoryURL: URL
    private var configGeneration: UInt64 = 0
    private var currentServerNamespace: String?
    private var skirosClient: SkirosAPIClient?
    private var syncState: HealthSyncState
    private var observerQueries: [HKObserverQuery] = []
    private var registeredObserverTypes: Set<String> = []
    private var enabledBackgroundDeliveryTypes: Set<String> = []
    private var bgTaskRegistered = false
    private var protectedDataObserver: NSObjectProtocol?
    private var activeSyncTask: Task<Bool, Never>?
    private var activeSyncTaskID: UUID?
    private var activeSyncConfigGeneration: UInt64?

    init(healthStore: HKHealthStore = HKHealthStore(), defaults: UserDefaults = .standard) {
        self.healthStore = healthStore
        self.defaults = defaults
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheDirectoryURL = appSupport.appendingPathComponent("HealthSyncCache", isDirectory: true)
        self.syncState = HealthSyncState()
        self.lastExportDate = nil
        self.pendingDayCount = 0
        installProtectedDataObserver()
    }

    // MARK: - All 21 HealthKit Read Types

    static var allReadTypes: Set<HKObjectType> {
        let quantityIDs: [HKQuantityTypeIdentifier] = [
            .stepCount,
            .activeEnergyBurned,
            .appleExerciseTime,
            .bodyMass,
            .restingHeartRate,
            .heartRateVariabilitySDNN,
            .heartRate,
            .appleStandTime,
            .appleSleepingWristTemperature,
            .oxygenSaturation,
            .appleSleepingBreathingDisturbances,
            .flightsClimbed,
            .timeInDaylight,
            .walkingAsymmetryPercentage,
            .walkingDoubleSupportPercentage,
            .walkingHeartRateAverage,
            .distanceWalkingRunning,
            .walkingSpeed,
            .walkingStepLength,
        ]

        var types = Set<HKObjectType>()
        for id in quantityIDs {
            if let qType = HKObjectType.quantityType(forIdentifier: id) {
                types.insert(qType)
            }
        }
        if let standHour = HKObjectType.categoryType(forIdentifier: .appleStandHour) {
            types.insert(standHour)
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            types.insert(sleep)
        }
        return types
    }

    private static var backgroundObservedTypes: [(HKSampleType, HKUpdateFrequency)] {
        var list: [(HKSampleType, HKUpdateFrequency)] = []
        let hourlyQuantities: [HKQuantityTypeIdentifier] = [
            .stepCount,
            .activeEnergyBurned,
            .heartRate,
            .restingHeartRate,
            .heartRateVariabilitySDNN,
        ]
        for id in hourlyQuantities {
            if let type = HKObjectType.quantityType(forIdentifier: id) {
                list.append((type, .hourly))
            }
        }
        if let bodyMass = HKObjectType.quantityType(forIdentifier: .bodyMass) {
            list.append((bodyMass, .immediate))
        }
        if let standHour = HKObjectType.categoryType(forIdentifier: .appleStandHour) {
            list.append((standHour, .hourly))
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            list.append((sleep, .immediate))
        }
        return list
    }

    // MARK: - Configuration & Lifecycle

    func configure(skirosBaseURL: String, bearerToken: String) {
        configGeneration &+= 1
        activeSyncTask?.cancel()
        let trimmedURL = skirosBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            skirosClient = nil
            currentServerNamespace = nil
            syncState = HealthSyncState()
            lastExportDate = nil
            pendingDayCount = 0
            hasPermanentError = false
            lastError = nil
            return
        }
        do {
            let client = try SkirosAPIClient(baseURLString: trimmedURL, bearerToken: trimmedToken)
            let namespace = HealthSyncPlanner.serverNamespace(for: client.baseURL)
            skirosClient = client
            if currentServerNamespace != namespace {
                currentServerNamespace = namespace
                let loaded = Self.loadState(from: defaults, namespace: namespace)
                syncState = loaded
                lastExportDate = loaded.lastExportDate
                pendingDayCount = loaded.pendingDays.count
            }
            hasPermanentError = false
            lastError = nil
        } catch {
            skirosClient = nil
            currentServerNamespace = nil
            syncState = HealthSyncState()
            lastExportDate = nil
            pendingDayCount = 0
            hasPermanentError = true
            lastError = error.localizedDescription
        }
    }

    var isConfigured: Bool {
        skirosClient != nil
    }

    /// Must be called immediately at app launch (independent of onboarding completion or T3 connection)
    /// so iOS background HealthKit & BGAppRefresh wakeups always find registered handlers.
    func startMonitoringAtLaunch() {
        registerBackgroundTaskIfNeeded()
        if HKHealthStore.isHealthDataAvailable() {
            Task { @MainActor [weak self] in
                await self?.startBackgroundDeliveryIfNeeded()
            }
        }
    }

    /// Requests read authorization for all 21 HealthKit metrics and ensures background observers are active.
    func requestAuthorization() async throws {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthQueryFailure.queryFailed(metric: "healthkit", description: "Health data unavailable on this device.")
        }
        try await healthStore.requestAuthorization(toShare: [], read: Self.allReadTypes)
        authorizationRequested = true
        await startBackgroundDeliveryIfNeeded()
    }

    /// Registers the `BGAppRefreshTask` handler once per launch on the main queue
    /// via a nonisolated helper so Swift 6 executor checks never trap on a background queue.
    func registerBackgroundTaskIfNeeded() {
        guard !bgTaskRegistered else { return }
        bgTaskRegistered = true
        Self.registerBackgroundRefreshHandler(manager: self)
    }

    private nonisolated static func registerBackgroundRefreshHandler(manager: HealthSyncManager) {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: HealthSyncManager.backgroundRefreshTaskIdentifier,
            using: .main
        ) { [weak manager] task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let guardBox = BackgroundTaskGuard(refreshTask)
            let work = Task { @MainActor [weak manager] in
                guard let manager else {
                    guardBox.complete(success: false)
                    return
                }
                manager.scheduleBackgroundRefresh()
                let succeeded = await manager.syncNow(reason: "bg_refresh")
                guardBox.complete(success: succeeded)
            }
            refreshTask.expirationHandler = {
                work.cancel()
                Task { @MainActor [weak manager] in
                    manager?.cancelActiveSync()
                }
                guardBox.complete(success: false)
            }
        }
    }

    func scheduleBackgroundRefresh() {
        guard !hasPermanentError else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundRefreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Cancels the currently owned sync pass directly (used on `BGAppRefreshTask` expiration).
    func cancelActiveSync() {
        activeSyncTask?.cancel()
    }

    /// Registers `HKObserverQuery` + `enableBackgroundDelivery` for key HealthKit sample types.
    /// Guarantees `completionHandler()` is called promptly on EVERY exit path, persists pending
    /// work before completing on errors, and queues follow-up passes for mid-sync wakeups.
    func startBackgroundDeliveryIfNeeded() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }

        for (sampleType, frequency) in Self.backgroundObservedTypes {
            let identifier = sampleType.identifier
            if !registeredObserverTypes.contains(identifier) {
                let query = Self.makeObserverQuery(sampleType: sampleType, manager: self)
                healthStore.execute(query)
                observerQueries.append(query)
                registeredObserverTypes.insert(identifier)
            }

            if !enabledBackgroundDeliveryTypes.contains(identifier) {
                do {
                    try await healthStore.enableBackgroundDelivery(for: sampleType, frequency: frequency)
                    enabledBackgroundDeliveryTypes.insert(identifier)
                } catch {
                    // Leave out of enabledBackgroundDeliveryTypes so subsequent launches or
                    // post-authorization calls cleanly retry background delivery registration.
                }
            }
        }
    }

    private nonisolated static func makeObserverQuery(
        sampleType: HKSampleType,
        manager: HealthSyncManager
    ) -> HKObserverQuery {
        HKObserverQuery(sampleType: sampleType, predicate: nil) { [weak manager] _, completionHandler, error in
            let completionGuard = ObserverCompletionGuard(completionHandler)
            let sampleIdentifier = sampleType.identifier
            let hadError = (error != nil)

            Task { @MainActor [weak manager] in
                guard let manager else {
                    completionGuard.complete()
                    return
                }

                // Always persist pending work immediately so locked-phone errors or background
                // termination never drop an observer wakeup.
                manager.enqueueObserverWakeupWork()

                if hadError {
                    manager.scheduleBackgroundRefresh()
                    completionGuard.complete()
                    return
                }

                // Guarantee completionHandler() fires within budgetSeconds even if an
                // underlying HealthKit query ignores Task cancellation.
                let timeoutTask = Task { @MainActor [weak manager] in
                    try? await Task.sleep(for: .seconds(HealthSyncManager.observerSyncBudgetSeconds))
                    guard !Task.isCancelled else { return }
                    manager?.cancelActiveSync()
                    completionGuard.complete()
                }
                defer {
                    timeoutTask.cancel()
                    completionGuard.complete()
                }

                _ = await manager.syncNow(reason: "hk_observer:\(sampleIdentifier)")
            }
        }
    }

    private func enqueueObserverWakeupWork() {
        let now = Date()
        let timeZone = TimeZone.current
        let today = HealthCalendarDay(date: now, timeZone: timeZone)
        let yesterday = today.addingDays(-1, in: timeZone)
        HealthSyncPlanner.recordPending(in: &syncState, day: today)
        HealthSyncPlanner.recordPending(in: &syncState, day: yesterday)
        syncState.needsFollowUpPass = true
        pendingDayCount = syncState.pendingDays.count
        saveState()
    }

    // MARK: - Sync Execution

    /// Runs a serialized single-flight sync across the rolling window plus durable backlog.
    /// If called while a pass is already running, persists `needsFollowUpPass = true` so the
    /// active loop runs one more pass immediately after finishing (preventing missed late updates).
    @discardableResult
    func syncNow(reason: String, allowRetryAfterPermanentError: Bool = false) async -> Bool {
        if allowRetryAfterPermanentError {
            hasPermanentError = false
        }
        if hasPermanentError {
            return false
        }
        while let existingTask = activeSyncTask {
            if activeSyncConfigGeneration == configGeneration {
                syncState.needsFollowUpPass = true
                saveState()
                return await existingTask.value
            }
            // Wait for the cancelled previous-server sync task to unwind cleanly before rechecking
            // ownership (prevents multiple concurrent observers from starting duplicate loops).
            _ = await existingTask.value
            if hasPermanentError {
                return false
            }
        }

        guard let client = skirosClient,
              let namespace = currentServerNamespace else {
            return false
        }
        let expectedGeneration = configGeneration
        let baseURL = client.baseURL
        let bearerToken = client.bearerToken
        let taskID = UUID()

        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            defer {
                if self.activeSyncTaskID == taskID {
                    self.activeSyncTask = nil
                    self.activeSyncTaskID = nil
                    self.activeSyncConfigGeneration = nil
                }
            }
            return await self.runSyncLoop(
                initialReason: reason,
                expectedGeneration: expectedGeneration,
                client: client,
                baseURL: baseURL,
                bearerToken: bearerToken,
                namespace: namespace
            )
        }
        activeSyncTask = task
        activeSyncTaskID = taskID
        activeSyncConfigGeneration = expectedGeneration
        return await task.value
    }

    private func runSyncLoop(
        initialReason: String,
        expectedGeneration: UInt64,
        client: SkirosAPIClient,
        baseURL: URL,
        bearerToken: String,
        namespace: String
    ) async -> Bool {
        var overallSuccess = true
        var currentReason = initialReason
        var passCount = 0
        let maxPassesPerInvocation = 4

        while passCount < maxPassesPerInvocation {
            if Task.isCancelled || hasPermanentError || configGeneration != expectedGeneration {
                overallSuccess = false
                break
            }
            syncState.needsFollowUpPass = false
            saveState(forNamespace: namespace)

            let passResult = await performSingleSyncPass(
                reason: currentReason,
                expectedGeneration: expectedGeneration,
                client: client,
                baseURL: baseURL,
                bearerToken: bearerToken,
                namespace: namespace
            )
            if !passResult.succeeded {
                overallSuccess = false
            }
            if passResult.hitLockedDatabase || passResult.hitPermanentError || Task.isCancelled || configGeneration != expectedGeneration {
                break
            }
            if syncState.needsFollowUpPass {
                passCount += 1
                currentReason = "follow_up"
                continue
            }
            break
        }
        return overallSuccess
    }

    private struct PassOutcome {
        let succeeded: Bool
        let hitLockedDatabase: Bool
        let hitPermanentError: Bool
    }

    private func performSingleSyncPass(
        reason: String,
        expectedGeneration: UInt64,
        client: SkirosAPIClient,
        baseURL: URL,
        bearerToken: String,
        namespace: String
    ) async -> PassOutcome {
        guard HKHealthStore.isHealthDataAvailable() else {
            return PassOutcome(succeeded: false, hitLockedDatabase: false, hitPermanentError: false)
        }
        guard configGeneration == expectedGeneration,
              client.baseURL == baseURL,
              client.bearerToken == bearerToken else {
            return PassOutcome(succeeded: false, hitLockedDatabase: false, hitPermanentError: false)
        }

        isSyncing = true
        defer {
            if configGeneration == expectedGeneration {
                isSyncing = false
                pendingDayCount = syncState.pendingDays.count
                saveState(forNamespace: namespace)
                scheduleBackgroundRefresh()
            } else if activeSyncConfigGeneration == expectedGeneration {
                isSyncing = false
            }
        }

        let now = Date()
        let timeZone = TimeZone.current
        let today = HealthCalendarDay(date: now, timeZone: timeZone)
        let plan = HealthSyncPlanner.planSyncPass(now: now, timeZone: timeZone, state: syncState)
        let backlogDaysInOrder = plan.backlogDays
        let backlogDaySet = Set(backlogDaysInOrder)
        var attemptedBacklogDays = Set<HealthCalendarDay>()

        // Persist planned days BEFORE starting queries so expiration or crash cannot lose work.
        for day in plan.days {
            HealthSyncPlanner.recordPending(in: &syncState, day: day)
        }
        if plan.hasMoreBacklog {
            syncState.needsFollowUpPass = true
        }
        pendingDayCount = syncState.pendingDays.count
        saveState(forNamespace: namespace)

        var allSucceeded = true
        var hitLockedDatabase = false
        var hitPermanentError = false
        var encounteredError: String?

        dayLoop: for day in plan.days {
            if Task.isCancelled || configGeneration != expectedGeneration {
                if configGeneration == expectedGeneration {
                    HealthSyncPlanner.recordPending(in: &syncState, day: day)
                    saveState(forNamespace: namespace)
                }
                allSucceeded = false
                break dayLoop
            }

            do {
                let priorRecord = syncState.uploadedDays[day.isoString]
                let input = try await queryHealthDay(
                    day: day,
                    timeZone: timeZone,
                    previousExportedAt: priorRecord?.exportedAt
                )
                guard configGeneration == expectedGeneration, !Task.isCancelled else {
                    allSucceeded = false
                    break
                }
                let rawDocument = HealthDayExporter.buildDocument(from: input)

                // Guard completely empty fresh reads BEFORE merging cached data so an empty
                // post-midnight read (e.g. locked DB / revoked permission) can NEVER promote
                // a midday cached snapshot to `dayComplete: true`.
                let mergedDocument: HealthDayDocument
                if rawDocument.isEmpty, priorRecord?.hadNonEmptyMetrics == true {
                    mergedDocument = rawDocument
                } else {
                    // Preserve any previously exported metrics if HealthKit returned zero rows
                    // for a subset due to partial read denial.
                    let cachedDocument = loadCachedDocument(for: day, namespace: namespace)
                    let (merged, _) = HealthDayExporter.mergePreservingPreviousMetrics(
                        incoming: rawDocument,
                        previousDocument: cachedDocument
                    )
                    mergedDocument = merged
                }

                let decision = HealthSyncPlanner.uploadDecision(
                    for: mergedDocument,
                    querySucceeded: input.querySucceeded,
                    previousRecord: priorRecord
                )

                switch decision {
                case .upload:
                    // Recheck generation immediately BEFORE every network upload.
                    guard configGeneration == expectedGeneration, !Task.isCancelled else {
                        allSucceeded = false
                        break dayLoop
                    }
                    let uploadResult = try await client.uploadHealthDay(day: day, payload: mergedDocument)
                    // Recheck generation immediately AFTER network upload BEFORE persisting any ACK/watermark.
                    guard configGeneration == expectedGeneration else {
                        allSucceeded = false
                        break dayLoop
                    }
                    switch uploadResult {
                    case .uploaded(_, let ackExportedAt, let ackDayComplete):
                        HealthSyncPlanner.recordSuccess(
                            in: &syncState,
                            day: day,
                            exportedAt: ackExportedAt,
                            dayComplete: ackDayComplete,
                            populatedMetrics: mergedDocument.populatedMetricNames,
                            now: now,
                            timeZone: timeZone
                        )
                        saveCachedDocument(mergedDocument, for: day, namespace: namespace)
                        pruneCachedDocuments(keeping: Set(syncState.uploadedDays.keys), namespace: namespace)
                        lastExportDate = syncState.lastExportDate

                    case .alreadyNewerOnServer(_, _, _, let serverExportedAt, let serverDayComplete):
                        HealthSyncPlanner.reconcileServerConflict(
                            in: &syncState,
                            day: day,
                            serverExportedAt: serverExportedAt,
                            serverDayComplete: serverDayComplete,
                            localWantedDayComplete: mergedDocument.dayComplete,
                            now: now,
                            timeZone: timeZone
                        )
                        lastExportDate = syncState.lastExportDate
                    }
                    if backlogDaySet.contains(day) {
                        attemptedBacklogDays.insert(day)
                        if let cursor = backlogDaysInOrder.last(where: { attemptedBacklogDays.contains($0) }) {
                            HealthSyncPlanner.recordBacklogAttempt(in: &syncState, day: cursor)
                        }
                    }
                    // Checkpoint durable state immediately after EACH day.
                    pendingDayCount = syncState.pendingDays.count
                    saveState(forNamespace: namespace)

                case .skipEmptyOverwriteProtection:
                    guard configGeneration == expectedGeneration else {
                        allSucceeded = false
                        break dayLoop
                    }
                    // Keep unverified past days pending so they are not silently dropped;
                    // clear only if already complete on server or still today.
                    if priorRecord?.dayComplete == true {
                        syncState.pendingDays.remove(day)
                    } else if day < today {
                        HealthSyncPlanner.recordPending(in: &syncState, day: day)
                    } else {
                        syncState.pendingDays.remove(day)
                    }
                    if backlogDaySet.contains(day) {
                        attemptedBacklogDays.insert(day)
                        if let cursor = backlogDaysInOrder.last(where: { attemptedBacklogDays.contains($0) }) {
                            HealthSyncPlanner.recordBacklogAttempt(in: &syncState, day: cursor)
                        }
                    }
                    pendingDayCount = syncState.pendingDays.count
                    saveState(forNamespace: namespace)

                case .skipPartialMetricDropProtection(let missingMetrics):
                    guard configGeneration == expectedGeneration else {
                        allSucceeded = false
                        break dayLoop
                    }
                    // Do not clobber previously exported metrics; surface clearly without dropping.
                    encounteredError = "Preserved prior export (missing: \(missingMetrics.joined(separator: ", ")))"
                    syncState.pendingDays.remove(day)
                    if backlogDaySet.contains(day) {
                        attemptedBacklogDays.insert(day)
                        if let cursor = backlogDaysInOrder.last(where: { attemptedBacklogDays.contains($0) }) {
                            HealthSyncPlanner.recordBacklogAttempt(in: &syncState, day: cursor)
                        }
                    }
                    pendingDayCount = syncState.pendingDays.count
                    saveState(forNamespace: namespace)

                case .skipDayCompleteDowngrade:
                    guard configGeneration == expectedGeneration else {
                        allSucceeded = false
                        break dayLoop
                    }
                    syncState.pendingDays.remove(day)
                    if backlogDaySet.contains(day) {
                        attemptedBacklogDays.insert(day)
                        if let cursor = backlogDaysInOrder.last(where: { attemptedBacklogDays.contains($0) }) {
                            HealthSyncPlanner.recordBacklogAttempt(in: &syncState, day: cursor)
                        }
                    }
                    pendingDayCount = syncState.pendingDays.count
                    saveState(forNamespace: namespace)

                case .skipQueryFailed:
                    guard configGeneration == expectedGeneration else {
                        allSucceeded = false
                        break dayLoop
                    }
                    HealthSyncPlanner.recordPending(in: &syncState, day: day)
                    if backlogDaySet.contains(day) {
                        attemptedBacklogDays.insert(day)
                        if let cursor = backlogDaysInOrder.last(where: { attemptedBacklogDays.contains($0) }) {
                            HealthSyncPlanner.recordBacklogAttempt(in: &syncState, day: cursor)
                        }
                    }
                    pendingDayCount = syncState.pendingDays.count
                    saveState(forNamespace: namespace)
                    allSucceeded = false
                }
            } catch HealthQueryFailure.databaseInaccessible {
                guard configGeneration == expectedGeneration else {
                    allSucceeded = false
                    break
                }
                // Device is locked: keep remaining days pending and wait for unlock notification.
                for remainingDay in plan.days where remainingDay >= day {
                    HealthSyncPlanner.recordPending(in: &syncState, day: remainingDay)
                }
                pendingDayCount = syncState.pendingDays.count
                saveState(forNamespace: namespace)
                hitLockedDatabase = true
                allSucceeded = false
                break
            } catch let apiError as SkirosAPIError where apiError.isPermanentClientError {
                guard configGeneration == expectedGeneration else {
                    allSucceeded = false
                    break
                }
                // Permanent auth/config/validation error (401/403/422): surface cleanly & halt hot-retries.
                hasPermanentError = true
                hitPermanentError = true
                encounteredError = apiError.localizedDescription
                syncState.needsFollowUpPass = false
                saveState(forNamespace: namespace)
                allSucceeded = false
                break
            } catch {
                guard configGeneration == expectedGeneration else {
                    allSucceeded = false
                    break
                }
                HealthSyncPlanner.recordPending(in: &syncState, day: day)
                if backlogDaySet.contains(day) {
                    attemptedBacklogDays.insert(day)
                    if let cursor = backlogDaysInOrder.last(where: { attemptedBacklogDays.contains($0) }) {
                        HealthSyncPlanner.recordBacklogAttempt(in: &syncState, day: cursor)
                    }
                }
                pendingDayCount = syncState.pendingDays.count
                saveState(forNamespace: namespace)
                encounteredError = error.localizedDescription
                allSucceeded = false
            }
        }

        if configGeneration == expectedGeneration {
            if allSucceeded {
                lastError = nil
            } else if let encounteredError {
                lastError = encounteredError
            }
        }

        return PassOutcome(
            succeeded: allSucceeded,
            hitLockedDatabase: hitLockedDatabase,
            hitPermanentError: hitPermanentError
        )
    }

    // MARK: - Protected Data Unlock Observer

    private func installProtectedDataObserver() {
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.syncState.pendingDays.isEmpty, !self.hasPermanentError else { return }
                _ = await self.syncNow(reason: "protected_data_unlocked")
            }
        }
    }

    // MARK: - HealthKit Queries (All 21 Metrics)

    private func queryHealthDay(
        day: HealthCalendarDay,
        timeZone: TimeZone,
        previousExportedAt: Date?
    ) async throws -> HealthDayInput {
        let dayStart = day.startOfDay(in: timeZone)
        let nextDayStart = day.startOfNextDay(in: timeZone)

        // Capture `batchStartedAt` BEFORE executing any HealthKit queries so `queriedThrough`
        // represents the earliest verified query time across all metrics in this batch.
        let batchStartedAt = Date()

        var scalarSamples: [HealthMetricName: [HealthScalarSample]] = [:]

        // 1. Cumulative minute-bucket metrics via HKStatisticsCollectionQuery
        // Uses default overlapping predicate (options: []) so samples crossing midnight are properly prorated.
        let cumulativeSpecs: [(HealthMetricName, HKQuantityTypeIdentifier, HKUnit)] = [
            (.stepCount, .stepCount, .count()),
            (.activeEnergy, .activeEnergyBurned, .kilocalorie()),
            (.appleExerciseTime, .appleExerciseTime, .minute()),
            (.appleStandTime, .appleStandTime, .minute()),
            (.flightsClimbed, .flightsClimbed, .count()),
            (.timeInDaylight, .timeInDaylight, .minute()),
            (.walkingRunningDistance, .distanceWalkingRunning, .mile()),
        ]
        for (metric, identifier, unit) in cumulativeSpecs {
            let rows = try await queryCumulativeMinuteSums(
                identifier: identifier,
                unit: unit,
                dayStart: dayStart,
                nextDayStart: nextDayStart
            )
            if !rows.isEmpty {
                scalarSamples[metric] = rows
            }
        }

        // 2. Hour-aligned `.stood` category samples for `apple_stand_hour` (DST-safe epoch bucketing)
        let standHours = try await queryStoodHours(dayStart: dayStart, nextDayStart: nextDayStart, timeZone: timeZone)
        if !standHours.isEmpty {
            scalarSamples[.appleStandHour] = standHours
        }

        // 3. Discrete quantity samples (percent metrics pass 0..1 fraction; exporter scales x100)
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        let mphUnit = HKUnit.mile().unitDivided(by: .hour())
        let discreteSpecs: [(HealthMetricName, HKQuantityTypeIdentifier, HKUnit)] = [
            (.weightBodyMass, .bodyMass, .pound()),
            (.restingHeartRate, .restingHeartRate, bpmUnit),
            (.heartRateVariability, .heartRateVariabilitySDNN, .secondUnit(with: .milli)),
            (.appleSleepingWristTemperature, .appleSleepingWristTemperature, .degreeFahrenheit()),
            (.bloodOxygenSaturation, .oxygenSaturation, .percent()),
            (.breathingDisturbances, .appleSleepingBreathingDisturbances, .count()),
            (.walkingAsymmetryPercentage, .walkingAsymmetryPercentage, .percent()),
            (.walkingDoubleSupportPercentage, .walkingDoubleSupportPercentage, .percent()),
            (.walkingHeartRateAverage, .walkingHeartRateAverage, bpmUnit),
            (.walkingSpeed, .walkingSpeed, mphUnit),
            (.walkingStepLength, .walkingStepLength, .inch()),
        ]
        for (metric, identifier, unit) in discreteSpecs {
            let rows = try await queryQuantitySamples(
                identifier: identifier,
                unit: unit,
                start: dayStart,
                end: nextDayStart
            )
            if !rows.isEmpty {
                scalarSamples[metric] = rows
            }
        }

        // 4. Heart rate via HKStatisticsCollectionQuery (.discreteMin/.discreteAverage/.discreteMax)
        // so condensed workout HKQuantitySeriesSample series are accurately expanded into 1-min buckets.
        let heartRateBuckets = try await queryHeartRateMinuteBuckets(
            dayStart: dayStart,
            nextDayStart: nextDayStart
        )

        // 5. Cross-midnight sleep analysis (extended window catches prior-evening start & next-night continuation)
        let sleepWindowStart = dayStart.addingTimeInterval(-12 * 3600)
        let sleepWindowEnd = nextDayStart.addingTimeInterval(18 * 3600)
        let sleepIntervals = try await querySleepIntervals(start: sleepWindowStart, end: sleepWindowEnd)

        let exportedAt = HealthSyncPlanner.nextMonotonicExportedAt(
            now: max(Date(), batchStartedAt),
            previousExportedAt: previousExportedAt
        )

        return HealthDayInput(
            day: day,
            timeZone: timeZone,
            exportedAt: exportedAt,
            queriedThrough: batchStartedAt,
            querySucceeded: true,
            scalarSamples: scalarSamples,
            heartRateSamples: [],
            heartRateBuckets: heartRateBuckets,
            sleepIntervals: sleepIntervals
        )
    }

    private func queryCumulativeMinuteSums(
        identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        dayStart: Date,
        nextDayStart: Date
    ) async throws -> [HealthScalarSample] {
        guard let quantityType = HKObjectType.quantityType(forIdentifier: identifier) else {
            return []
        }
        // Overlapping options ([]) ensure samples starting just before midnight are properly prorated.
        let predicate = HKQuery.predicateForSamples(withStart: dayStart, end: nextDayStart, options: [])
        let interval = DateComponents(minute: 1)
        let queryEnd = nextDayStart.addingTimeInterval(-1)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: quantityType,
                quantitySamplePredicate: predicate,
                options: [.cumulativeSum, .separateBySource],
                anchorDate: dayStart,
                intervalComponents: interval
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    if Self.isDatabaseInaccessible(error) {
                        continuation.resume(throwing: HealthQueryFailure.databaseInaccessible)
                        return
                    }
                    if Self.isNoDataError(error) {
                        continuation.resume(returning: [])
                        return
                    }
                    continuation.resume(
                        throwing: HealthQueryFailure.queryFailed(
                            metric: identifier.rawValue,
                            description: error.localizedDescription
                        )
                    )
                    return
                }
                guard let collection else {
                    continuation.resume(returning: [])
                    return
                }
                var results: [HealthScalarSample] = []
                collection.enumerateStatistics(from: dayStart, to: queryEnd) { statistics, _ in
                    guard let sum = statistics.sumQuantity() else { return }
                    let value = sum.doubleValue(for: unit)
                    guard value.isFinite, value > 0 else { return }
                    let sourceNames = (statistics.sources ?? [])
                        .map(\.name)
                        .filter { !$0.isEmpty }
                        .sorted()
                    let source = sourceNames.isEmpty ? nil : sourceNames.joined(separator: " | ")
                    results.append(HealthScalarSample(date: statistics.startDate, value: value, source: source))
                }
                continuation.resume(returning: results)
            }
            self.healthStore.execute(query)
        }
    }

    private func queryHeartRateMinuteBuckets(
        dayStart: Date,
        nextDayStart: Date
    ) async throws -> [HealthHeartRateBucket] {
        guard let hrType = HKObjectType.quantityType(forIdentifier: .heartRate) else {
            return []
        }
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        let predicate = HKQuery.predicateForSamples(withStart: dayStart, end: nextDayStart, options: [])
        let interval = DateComponents(minute: 1)
        let queryEnd = nextDayStart.addingTimeInterval(-1)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: hrType,
                quantitySamplePredicate: predicate,
                options: [.discreteMin, .discreteAverage, .discreteMax, .separateBySource],
                anchorDate: dayStart,
                intervalComponents: interval
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    if Self.isDatabaseInaccessible(error) {
                        continuation.resume(throwing: HealthQueryFailure.databaseInaccessible)
                        return
                    }
                    if Self.isNoDataError(error) {
                        continuation.resume(returning: [])
                        return
                    }
                    continuation.resume(
                        throwing: HealthQueryFailure.queryFailed(
                            metric: "heart_rate",
                            description: error.localizedDescription
                        )
                    )
                    return
                }
                guard let collection else {
                    continuation.resume(returning: [])
                    return
                }
                var buckets: [HealthHeartRateBucket] = []
                collection.enumerateStatistics(from: dayStart, to: queryEnd) { statistics, _ in
                    guard let minQty = statistics.minimumQuantity(),
                          let avgQty = statistics.averageQuantity(),
                          let maxQty = statistics.maximumQuantity()
                    else { return }
                    let minBPM = minQty.doubleValue(for: bpmUnit)
                    let avgBPM = avgQty.doubleValue(for: bpmUnit)
                    let maxBPM = maxQty.doubleValue(for: bpmUnit)
                    guard minBPM.isFinite, avgBPM.isFinite, maxBPM.isFinite,
                          minBPM > 0, avgBPM > 0, maxBPM > 0
                    else { return }
                    let sourceNames = (statistics.sources ?? [])
                        .map(\.name)
                        .filter { !$0.isEmpty }
                        .sorted()
                    let source = sourceNames.isEmpty ? nil : sourceNames.joined(separator: " | ")
                    buckets.append(
                        HealthHeartRateBucket(
                            minuteStart: statistics.startDate,
                            minBPM: minBPM,
                            avgBPM: avgBPM,
                            maxBPM: maxBPM,
                            source: source
                        )
                    )
                }
                continuation.resume(returning: buckets)
            }
            self.healthStore.execute(query)
        }
    }

    private func queryStoodHours(
        dayStart: Date,
        nextDayStart: Date,
        timeZone: TimeZone
    ) async throws -> [HealthScalarSample] {
        guard let standType = HKObjectType.categoryType(forIdentifier: .appleStandHour) else {
            return []
        }
        let predicate = HKQuery.predicateForSamples(withStart: dayStart, end: nextDayStart, options: .strictStartDate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: standType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [sort]
            ) { _, samples, error in
                if let error {
                    if Self.isDatabaseInaccessible(error) {
                        continuation.resume(throwing: HealthQueryFailure.databaseInaccessible)
                        return
                    }
                    if Self.isNoDataError(error) {
                        continuation.resume(returning: [])
                        return
                    }
                    continuation.resume(
                        throwing: HealthQueryFailure.queryFailed(
                            metric: "apple_stand_hour",
                            description: error.localizedDescription
                        )
                    )
                    return
                }
                let rawStood: [HealthScalarSample] = (samples ?? []).compactMap { sample in
                    guard let cat = sample as? HKCategorySample,
                          cat.value == HKCategoryValueAppleStandHour.stood.rawValue
                    else { return nil }
                    return HealthScalarSample(
                        date: cat.startDate,
                        value: 1,
                        source: cat.sourceRevision.source.name
                    )
                }
                continuation.resume(returning: HealthDayExporter.bucketStoodHours(rawStood, timeZone: timeZone))
            }
            self.healthStore.execute(query)
        }
    }

    private func queryQuantitySamples(
        identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        start: Date,
        end: Date
    ) async throws -> [HealthScalarSample] {
        guard let quantityType = HKObjectType.quantityType(forIdentifier: identifier) else {
            return []
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: quantityType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [sort]
            ) { _, samples, error in
                if let error {
                    if Self.isDatabaseInaccessible(error) {
                        continuation.resume(throwing: HealthQueryFailure.databaseInaccessible)
                        return
                    }
                    if Self.isNoDataError(error) {
                        continuation.resume(returning: [])
                        return
                    }
                    continuation.resume(
                        throwing: HealthQueryFailure.queryFailed(
                            metric: identifier.rawValue,
                            description: error.localizedDescription
                        )
                    )
                    return
                }
                let rows: [HealthScalarSample] = (samples ?? []).compactMap { sample in
                    guard let qSample = sample as? HKQuantitySample else { return nil }
                    let value = qSample.quantity.doubleValue(for: unit)
                    guard value.isFinite else { return nil }
                    return HealthScalarSample(
                        date: qSample.startDate,
                        value: value,
                        source: qSample.sourceRevision.source.name
                    )
                }
                continuation.resume(returning: rows)
            }
            self.healthStore.execute(query)
        }
    }

    private func querySleepIntervals(start: Date, end: Date) async throws -> [HealthSleepInterval] {
        guard let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else {
            return []
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: sleepType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [sort]
            ) { _, samples, error in
                if let error {
                    if Self.isDatabaseInaccessible(error) {
                        continuation.resume(throwing: HealthQueryFailure.databaseInaccessible)
                        return
                    }
                    if Self.isNoDataError(error) {
                        continuation.resume(returning: [])
                        return
                    }
                    continuation.resume(
                        throwing: HealthQueryFailure.queryFailed(
                            metric: "sleep_analysis",
                            description: error.localizedDescription
                        )
                    )
                    return
                }
                let intervals: [HealthSleepInterval] = (samples ?? []).compactMap { sample in
                    guard let cat = sample as? HKCategorySample,
                          let stage = Self.mapSleepStage(cat.value)
                    else { return nil }
                    let sourceName = cat.sourceRevision.source.name
                    let priority = Self.sleepSourcePriority(for: cat)
                    return HealthSleepInterval(
                        start: cat.startDate,
                        end: cat.endDate,
                        stage: stage,
                        source: sourceName,
                        sourcePriority: priority
                    )
                }
                continuation.resume(returning: intervals)
            }
            self.healthStore.execute(query)
        }
    }

    private nonisolated static func mapSleepStage(_ rawValue: Int) -> HealthSleepStage? {
        guard let hkValue = HKCategoryValueSleepAnalysis(rawValue: rawValue) else {
            return nil
        }
        switch hkValue {
        case .inBed: return .inBed
        case .awake: return .awake
        case .asleepUnspecified: return .asleepUnspecified
        case .asleepCore: return .asleepCore
        case .asleepDeep: return .asleepDeep
        case .asleepREM: return .asleepREM
        @unknown default: return .asleepUnspecified
        }
    }

    private nonisolated static func sleepSourcePriority(for sample: HKCategorySample) -> Int {
        if let productType = sample.sourceRevision.productType?.lowercased() {
            if productType.hasPrefix("watch") { return 100 }
            if productType.hasPrefix("iphone") { return 50 }
        }
        return HealthSleepInterval.defaultPriority(forSource: sample.sourceRevision.source.name)
    }

    private nonisolated static func isDatabaseInaccessible(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == HKErrorDomain && nsError.code == HKError.Code.errorDatabaseInaccessible.rawValue
    }

    private nonisolated static func isNoDataError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == HKErrorDomain && nsError.code == HKError.Code.errorNoData.rawValue
    }

    // MARK: - Durable State & Per-Day Document Cache (Namespaced by Normalized Server URL)

    private static func stateKey(forNamespace namespace: String) -> String {
        "\(stateDefaultsKey).\(namespace)"
    }

    private static func loadState(from defaults: UserDefaults, namespace: String) -> HealthSyncState {
        guard let data = defaults.data(forKey: stateKey(forNamespace: namespace)),
              let decoded = try? JSONDecoder().decode(HealthSyncState.self, from: data)
        else {
            return HealthSyncState()
        }
        return decoded
    }

    private func saveState(forNamespace namespace: String? = nil) {
        guard let targetNamespace = namespace ?? currentServerNamespace else { return }
        guard let data = try? JSONEncoder().encode(syncState) else { return }
        defaults.set(data, forKey: Self.stateKey(forNamespace: targetNamespace))
    }

    private func serverCacheDirectory(forNamespace namespace: String) -> URL {
        cacheDirectoryURL.appendingPathComponent(namespace, isDirectory: true)
    }

    private func cachedDocumentURL(for day: HealthCalendarDay, namespace: String) -> URL {
        serverCacheDirectory(forNamespace: namespace).appendingPathComponent("\(day.isoString).json")
    }

    private func loadCachedDocument(for day: HealthCalendarDay, namespace: String) -> HealthDayDocument? {
        let url = cachedDocumentURL(for: day, namespace: namespace)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HealthDayDocument.self, from: data)
    }

    private func saveCachedDocument(_ document: HealthDayDocument, for day: HealthCalendarDay, namespace: String) {
        let fm = FileManager.default
        let dir = serverCacheDirectory(forNamespace: namespace)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? HealthDayExporter.encodeJSON(document) else { return }
        try? data.write(to: cachedDocumentURL(for: day, namespace: namespace), options: .atomic)
    }

    private func pruneCachedDocuments(keeping activeDayKeys: Set<String>, namespace: String) {
        let fm = FileManager.default
        let dir = serverCacheDirectory(forNamespace: namespace)
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for url in urls where url.pathExtension == "json" {
            let key = url.deletingPathExtension().lastPathComponent
            if !activeDayKeys.contains(key) {
                try? fm.removeItem(at: url)
            }
        }
    }
}
#endif
