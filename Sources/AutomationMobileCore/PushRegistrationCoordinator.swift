import Foundation

// MARK: - Injectable Client & Persistence Seams

public protocol PushRegistrationClient: Sendable {
    func registerDevice(
        baseURLString: String,
        bearerToken: String,
        installationID: String,
        request: DeviceRegistrationRequest
    ) async throws -> DeviceRegistrationResult
}

public struct SkirosPushRegistrationClient: PushRegistrationClient {
    private let http: (any HTTPTransport)?
    private let allowInsecureHTTPForTesting: Bool

    public init(
        http: (any HTTPTransport)? = nil,
        allowInsecureHTTPForTesting: Bool = false
    ) {
        self.http = http
        self.allowInsecureHTTPForTesting = allowInsecureHTTPForTesting
    }

    public func registerDevice(
        baseURLString: String,
        bearerToken: String,
        installationID: String,
        request: DeviceRegistrationRequest
    ) async throws -> DeviceRegistrationResult {
        let client = try SkirosAPIClient(
            baseURLString: baseURLString,
            bearerToken: bearerToken,
            http: http,
            allowInsecureHTTPForTesting: allowInsecureHTTPForTesting
        )
        return try await client.registerDevice(installationID: installationID, request: request)
    }
}

public struct PersistedPushRegistration: Codable, Sendable, Equatable {
    public var lastUploadedToken: String?
    public var lastUploadedEnvironment: APNsEnvironment?
    public var lastUploadedBaseURL: String?
    public var lastRegisteredAt: String?

    public init(
        lastUploadedToken: String? = nil,
        lastUploadedEnvironment: APNsEnvironment? = nil,
        lastUploadedBaseURL: String? = nil,
        lastRegisteredAt: String? = nil
    ) {
        self.lastUploadedToken = lastUploadedToken
        self.lastUploadedEnvironment = lastUploadedEnvironment
        self.lastUploadedBaseURL = lastUploadedBaseURL
        self.lastRegisteredAt = lastRegisteredAt
    }
}

public protocol PushRegistrationPersistence: Sendable {
    func load() -> PersistedPushRegistration
    func save(_ state: PersistedPushRegistration)
}

public final class InMemoryPushRegistrationPersistence: PushRegistrationPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: PersistedPushRegistration

    public init(initial: PersistedPushRegistration = PersistedPushRegistration()) {
        self.stored = initial
    }

    public func load() -> PersistedPushRegistration {
        lock.withLock { stored }
    }

    public func save(_ state: PersistedPushRegistration) {
        lock.withLock { stored = state }
    }
}

// MARK: - Registration State & Fingerprints

/// Identifies a unique registration target + credentials + APNs token tuple.
/// Permanent client errors (`401`/`403`/`422`) are scoped strictly to this fingerprint
/// so rotating the APNs token OR changing server URL / bearer token / environment automatically clears the block.
public struct PushRegistrationFingerprint: Sendable, Equatable, Hashable {
    public let baseURL: String
    public let bearerToken: String
    public let deviceToken: String
    public let apnsEnvironment: APNsEnvironment

    public init(
        baseURL: String,
        bearerToken: String,
        deviceToken: String,
        apnsEnvironment: APNsEnvironment
    ) {
        self.baseURL = baseURL
        self.bearerToken = bearerToken
        self.deviceToken = deviceToken
        self.apnsEnvironment = apnsEnvironment
    }
}

public struct PushDeviceMetadata: Sendable, Equatable {
    public let bundleId: String
    public let deviceName: String
    public let appVersion: String

    public init(
        bundleId: String = "com.tarantsov.automation.mobile",
        deviceName: String = "iPhone",
        appVersion: String = "0.1.0"
    ) {
        self.bundleId = bundleId
        self.deviceName = deviceName
        self.appVersion = appVersion
    }
}

public struct PushRegistrationState: Sendable, Equatable {
    public let installationID: String
    public let apnsEnvironment: APNsEnvironment
    public let currentDeviceToken: String?
    public let lastUploadedToken: String?
    public let lastUploadedEnvironment: APNsEnvironment?
    public let lastUploadedBaseURL: String?
    public let lastRegisteredAt: String?
    public let apnsRegistrationError: String?
    public let skirosUploadError: String?
    public let hasPermanentUploadError: Bool
    public let isRegistering: Bool
    public let isConfigured: Bool
    public let scheduledRetryCount: Int

    public var combinedError: String? {
        skirosUploadError ?? apnsRegistrationError
    }

    public var statusSummaryLine: String {
        if !isConfigured {
            return "Push · not configured"
        }
        if let err = combinedError {
            return "Push · error (\(err))"
        }
        if let uploaded = lastUploadedToken, !uploaded.isEmpty {
            return "Push · \(apnsEnvironment.rawValue) · registered"
        }
        return "Push · \(apnsEnvironment.rawValue) · waiting for token"
    }
}

// MARK: - PushRegistrationCoordinator

/// Pure-Swift concurrency-safe state machine for APNs token registration against Automation Server.
///
/// Guarantees:
/// 1. Captures an immutable snapshot `(configGeneration, fingerprint, metadata)` before awaiting network I/O
///    and discards any stale response/error if config, token, or environment changed while in flight.
/// 2. Tracks APNs registration errors separately from Skiros upload errors so repeated APNs callbacks never
///    erase pending transient upload errors.
/// 3. Scopes permanent errors (`401`/`403`/`422`) to the rejected `PushRegistrationFingerprint`, so rotating
///    the token or updating config automatically resumes uploads.
/// 4. Implements bounded transient retry backoff (`[2s, 10s, 30s]` by default), cancelled immediately on
///    config/token changes or `stop()`.
/// 5. Handles `409 stale_registration` without persisting the rejected token, bumping `updatedAt` past
///    `serverUpdatedAt` (`max(now, serverUpdatedAt + 1s)`) and retrying once.
public actor PushRegistrationCoordinator {
    public static let defaultRetryBackoffSeconds: [TimeInterval] = [2.0, 10.0, 30.0]

    private struct UploadSnapshot: Sendable {
        let generation: UInt64
        let fingerprint: PushRegistrationFingerprint
        let metadata: PushDeviceMetadata
    }

    private let installationID: String
    private let client: any PushRegistrationClient
    private let clock: any VoiceClock
    private let persistence: any PushRegistrationPersistence
    private let retryBackoffSchedule: [TimeInterval]

    private var metadata: PushDeviceMetadata
    private var apnsEnvironment: APNsEnvironment
    private var skirosBaseURLString: String = ""
    private var bearerToken: String = ""
    private var currentDeviceToken: String?

    private var lastUploadedToken: String?
    private var lastUploadedEnvironment: APNsEnvironment?
    private var lastUploadedBaseURL: String?
    private var lastRegisteredAt: String?

    private var apnsRegistrationError: String?
    private var skirosUploadError: String?
    private var permanentlyRejectedFingerprint: PushRegistrationFingerprint?
    private var lastUploadedAppVersion: String?
    private var lastUploadedBearerToken: String?

    private var configGeneration: UInt64 = 0
    private var inFlightGeneration: UInt64?
    private var inFlightTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var transientRetryAttempt: Int = 0
    private var monotonicUpdatedAtFloor: Date?
    private var isStopped: Bool = false

    private var stateContinuations: [UUID: AsyncStream<PushRegistrationState>.Continuation] = [:]

    public init(
        installationID: String,
        apnsEnvironment: APNsEnvironment,
        metadata: PushDeviceMetadata = PushDeviceMetadata(),
        client: any PushRegistrationClient = SkirosPushRegistrationClient(),
        clock: any VoiceClock = SystemVoiceClock(),
        persistence: any PushRegistrationPersistence = InMemoryPushRegistrationPersistence(),
        retryBackoffSchedule: [TimeInterval] = PushRegistrationCoordinator.defaultRetryBackoffSeconds
    ) {
        self.installationID = installationID
        self.apnsEnvironment = apnsEnvironment
        self.metadata = metadata
        self.client = client
        self.clock = clock
        self.persistence = persistence
        self.retryBackoffSchedule = retryBackoffSchedule

        let persisted = persistence.load()
        self.lastUploadedToken = persisted.lastUploadedToken
        self.lastUploadedEnvironment = persisted.lastUploadedEnvironment
        self.lastUploadedBaseURL = persisted.lastUploadedBaseURL
        self.lastRegisteredAt = persisted.lastRegisteredAt
    }

    public func makeStateStream() -> AsyncStream<PushRegistrationState> {
        let id = UUID()
        return AsyncStream { continuation in
            stateContinuations[id] = continuation
            continuation.yield(currentState())
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    public func currentState() -> PushRegistrationState {
        let currentFP = currentFingerprint()
        let isPermanentlyBlocked = (currentFP != nil && permanentlyRejectedFingerprint == currentFP)
        return PushRegistrationState(
            installationID: installationID,
            apnsEnvironment: apnsEnvironment,
            currentDeviceToken: currentDeviceToken,
            lastUploadedToken: lastUploadedToken,
            lastUploadedEnvironment: lastUploadedEnvironment,
            lastUploadedBaseURL: lastUploadedBaseURL,
            lastRegisteredAt: lastRegisteredAt,
            apnsRegistrationError: apnsRegistrationError,
            skirosUploadError: skirosUploadError,
            hasPermanentUploadError: isPermanentlyBlocked,
            isRegistering: inFlightGeneration != nil,
            isConfigured: !skirosBaseURLString.isEmpty && !bearerToken.isEmpty,
            scheduledRetryCount: transientRetryAttempt
        )
    }

    public func updateDeviceMetadata(_ newMetadata: PushDeviceMetadata) {
        self.metadata = newMetadata
    }

    /// Configures or updates the Automation Server URL and device Bearer token.
    /// Any in-flight upload for a previous configuration is invalidated so its late response
    /// can never mark the new server registered or block it with a stale error.
    public func configure(skirosBaseURL: String, bearerToken: String) async {
        isStopped = false
        let normalizedBase = skirosBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedToken = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let configChanged = (normalizedBase != skirosBaseURLString) || (normalizedToken != self.bearerToken)

        guard configChanged else { return }

        skirosBaseURLString = normalizedBase
        self.bearerToken = normalizedToken

        // Advance generation, cancel stale in-flight & retry tasks, and clear stale errors for the new target.
        configGeneration &+= 1
        cancelPendingWork()
        transientRetryAttempt = 0
        skirosUploadError = nil
        if let currentFP = currentFingerprint(), permanentlyRejectedFingerprint != currentFP {
            permanentlyRejectedFingerprint = nil
        }

        publishState()

        if currentFingerprint() != nil {
            await uploadIfNeeded(force: true)
        }
    }

    /// Records a newly delivered APNs device token and environment.
    /// Clears ONLY `apnsRegistrationError` — never erases a pending transient `skirosUploadError`
    /// for an unchanged token before an upload actually succeeds.
    public func didRegisterDeviceToken(_ tokenHex: String, environment: APNsEnvironment) async {
        isStopped = false
        let normalized = tokenHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }

        let tokenOrEnvChanged = (normalized != currentDeviceToken) || (environment != apnsEnvironment)
        currentDeviceToken = normalized
        apnsEnvironment = environment
        apnsRegistrationError = nil

        if tokenOrEnvChanged {
            configGeneration &+= 1
            cancelPendingWork()
            transientRetryAttempt = 0
            // Rotating the token or changing APNs environment creates a fresh fingerprint,
            // clearing any permanent error scoped to the old token/environment.
            if let currentFP = currentFingerprint(), permanentlyRejectedFingerprint != currentFP {
                permanentlyRejectedFingerprint = nil
                skirosUploadError = nil
            }
        }

        publishState()
        await uploadIfNeeded(force: false)
    }

    /// Records an OS-level APNs registration failure without touching Skiros upload state.
    public func didFailAPNsRegistration(errorMessage: String) {
        apnsRegistrationError = errorMessage
        publishState()
    }

    /// Called on foreground activation or explicit user refresh to reset transient retry budget
    /// and re-attempt any pending/failed upload (without bypassing a permanent block for the exact same fingerprint).
    public func retryIfNeededOnForeground(force: Bool = false) async {
        isStopped = false
        if force {
            permanentlyRejectedFingerprint = nil
        }
        transientRetryAttempt = 0
        cancelRetryTask()
        await uploadIfNeeded(force: force)
    }

    /// Stops all scheduled retries and invalidates any in-flight upload.
    public func stop() {
        isStopped = true
        configGeneration &+= 1
        cancelPendingWork()
        publishState()
    }

    /// Attempts an upload if configured, a token is available, and either the registration target/token
    /// changed or a previous upload failed transiently.
    public func uploadIfNeeded(force: Bool = false) async {
        guard !isStopped, let fingerprint = currentFingerprint() else { return }

        if !force, permanentlyRejectedFingerprint == fingerprint {
            return
        }

        // Respect an already-scheduled backoff timer when repeated identical callbacks arrive.
        if !force, retryTask != nil {
            return
        }

        // Reassert the first live APNs token each launch. The server may have deactivated it.
        let needsUpload = force
            || lastUploadedToken != fingerprint.deviceToken
            || lastUploadedEnvironment != fingerprint.apnsEnvironment
            || lastUploadedBaseURL != fingerprint.baseURL
            || lastUploadedAppVersion != metadata.appVersion
            || lastUploadedBearerToken != fingerprint.bearerToken
            || skirosUploadError != nil

        guard needsUpload else { return }

        let generation = configGeneration
        if inFlightGeneration == generation, let existing = inFlightTask {
            await existing.value
            return
        }

        cancelRetryTask()
        inFlightTask?.cancel()

        let snapshot = UploadSnapshot(
            generation: generation,
            fingerprint: fingerprint,
            metadata: metadata
        )
        inFlightGeneration = generation
        publishState()

        let task = Task { [weak self] in
            guard let self else { return }
            await self.performUpload(snapshot: snapshot)
        }
        inFlightTask = task
        await task.value
    }

    // MARK: - Upload Execution & Conflict Reconciliation

    private func performUpload(snapshot: UploadSnapshot) async {
        defer {
            if inFlightGeneration == snapshot.generation {
                inFlightGeneration = nil
                inFlightTask = nil
                publishState()
            }
        }

        let initialTimestamp = nextMonotonicTimestamp(minimum: nil)
        let firstOutcome = await sendSingleAttempt(snapshot: snapshot, updatedAt: initialTimestamp)

        // Discard any stale result if config/token/env changed while the request was in flight!
        guard isCurrent(snapshot) else {
            scheduleFollowUpIfCurrentChanged()
            return
        }

        switch firstOutcome {
        case .registered(let response):
            markRegistered(response: response, snapshot: snapshot)

        case .staleConflict(let serverUpdatedAt):
            // Finding 3: NEVER persist a 409 conflict as registered.
            // Bump monotonic timestamp past serverUpdatedAt and retry once.
            let bumpedTimestamp = nextMonotonicTimestamp(minimum: serverUpdatedAt.addingTimeInterval(1.0))
            let retryOutcome = await sendSingleAttempt(snapshot: snapshot, updatedAt: bumpedTimestamp)

            guard isCurrent(snapshot) else {
                scheduleFollowUpIfCurrentChanged()
                return
            }

            switch retryOutcome {
            case .registered(let response):
                markRegistered(response: response, snapshot: snapshot)
            case .staleConflict:
                // Bounded reconciliation: stop after the single monotonic timestamp retry (2 PUTs total).
                skirosUploadError = "Server rejected device registration as stale after timestamp retry."
                publishState()
            case .permanentError(let message):
                recordPermanentError(message: message, snapshot: snapshot)
            case .transientError(let message):
                recordTransientError(message: message, snapshot: snapshot)
            case .cancelled:
                break
            }

        case .permanentError(let message):
            recordPermanentError(message: message, snapshot: snapshot)

        case .transientError(let message):
            recordTransientError(message: message, snapshot: snapshot)

        case .cancelled:
            break
        }
    }

    private enum AttemptOutcome: Sendable {
        case registered(DeviceRegistrationResponse)
        case staleConflict(serverUpdatedAt: Date)
        case permanentError(String)
        case transientError(String)
        case cancelled
    }

    private func sendSingleAttempt(snapshot: UploadSnapshot, updatedAt: Date) async -> AttemptOutcome {
        let request = DeviceRegistrationRequest(
            deviceToken: snapshot.fingerprint.deviceToken,
            apnsEnvironment: snapshot.fingerprint.apnsEnvironment,
            bundleId: snapshot.metadata.bundleId,
            deviceName: snapshot.metadata.deviceName,
            appVersion: snapshot.metadata.appVersion,
            updatedAt: updatedAt
        )

        do {
            let result = try await client.registerDevice(
                baseURLString: snapshot.fingerprint.baseURL,
                bearerToken: snapshot.fingerprint.bearerToken,
                installationID: installationID,
                request: request
            )
            switch result {
            case .registered(let response):
                return .registered(response)
            case .staleConflict(_, _, _, let serverUpdatedAt):
                return .staleConflict(serverUpdatedAt: serverUpdatedAt)
            }
        } catch is CancellationError {
            return .cancelled
        } catch let apiError as SkirosAPIError {
            if apiError.isPermanentClientError {
                return .permanentError(apiError.localizedDescription)
            }
            return .transientError(apiError.localizedDescription)
        } catch {
            if Task.isCancelled {
                return .cancelled
            }
            return .transientError(error.localizedDescription)
        }
    }

    private func markRegistered(response: DeviceRegistrationResponse, snapshot: UploadSnapshot) {
        lastUploadedToken = snapshot.fingerprint.deviceToken
        lastUploadedEnvironment = response.apnsEnvironment
        lastUploadedBaseURL = snapshot.fingerprint.baseURL
        lastUploadedAppVersion = snapshot.metadata.appVersion
        lastUploadedBearerToken = snapshot.fingerprint.bearerToken
        lastRegisteredAt = response.registeredAt
        skirosUploadError = nil
        permanentlyRejectedFingerprint = nil
        transientRetryAttempt = 0
        cancelRetryTask()

        persistence.save(
            PersistedPushRegistration(
                lastUploadedToken: lastUploadedToken,
                lastUploadedEnvironment: lastUploadedEnvironment,
                lastUploadedBaseURL: lastUploadedBaseURL,
                lastRegisteredAt: lastRegisteredAt
            )
        )
        publishState()
    }

    private func recordPermanentError(message: String, snapshot: UploadSnapshot) {
        skirosUploadError = message
        permanentlyRejectedFingerprint = snapshot.fingerprint
        transientRetryAttempt = 0
        cancelRetryTask()
        publishState()
    }

    private func recordTransientError(message: String, snapshot: UploadSnapshot) {
        skirosUploadError = message
        publishState()
        scheduleTransientRetryIfAllowed(for: snapshot)
    }

    private func scheduleTransientRetryIfAllowed(for snapshot: UploadSnapshot) {
        guard isCurrent(snapshot),
              transientRetryAttempt < retryBackoffSchedule.count else {
            return
        }

        let delay = retryBackoffSchedule[transientRetryAttempt]
        transientRetryAttempt += 1
        let expectedGeneration = snapshot.generation
        let expectedFingerprint = snapshot.fingerprint
        publishState()

        cancelRetryTask()
        retryTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self.handleScheduledRetry(
                expectedGeneration: expectedGeneration,
                expectedFingerprint: expectedFingerprint
            )
        }
    }

    private func handleScheduledRetry(
        expectedGeneration: UInt64,
        expectedFingerprint: PushRegistrationFingerprint
    ) async {
        retryTask = nil
        guard configGeneration == expectedGeneration,
              currentFingerprint() == expectedFingerprint,
              permanentlyRejectedFingerprint != expectedFingerprint else {
            return
        }
        await uploadIfNeeded(force: false)
    }

    private func scheduleFollowUpIfCurrentChanged() {
        guard !isStopped, currentFingerprint() != nil, inFlightGeneration == nil else { return }
        let targetGeneration = configGeneration
        Task { [weak self] in
            guard let self else { return }
            await self.runFollowUpIfStillAt(generation: targetGeneration)
        }
    }

    private func runFollowUpIfStillAt(generation: UInt64) async {
        guard !isStopped, configGeneration == generation else { return }
        await uploadIfNeeded(force: false)
    }

    // MARK: - Helpers

    private func currentFingerprint() -> PushRegistrationFingerprint? {
        guard !skirosBaseURLString.isEmpty,
              !bearerToken.isEmpty,
              let token = currentDeviceToken,
              !token.isEmpty else {
            return nil
        }
        return PushRegistrationFingerprint(
            baseURL: skirosBaseURLString,
            bearerToken: bearerToken,
            deviceToken: token,
            apnsEnvironment: apnsEnvironment
        )
    }

    private func isCurrent(_ snapshot: UploadSnapshot) -> Bool {
        configGeneration == snapshot.generation && currentFingerprint() == snapshot.fingerprint
    }

    private func nextMonotonicTimestamp(minimum: Date?) -> Date {
        var candidate = clock.now
        if let floor = monotonicUpdatedAtFloor, floor > candidate {
            candidate = floor
        }
        if let minimum, minimum > candidate {
            candidate = minimum
        }
        monotonicUpdatedAtFloor = candidate
        return candidate
    }

    private func cancelPendingWork() {
        cancelRetryTask()
        inFlightTask?.cancel()
        inFlightTask = nil
        inFlightGeneration = nil
    }

    private func cancelRetryTask() {
        retryTask?.cancel()
        retryTask = nil
    }

    private func removeContinuation(id: UUID) {
        stateContinuations.removeValue(forKey: id)
    }

    private func publishState() {
        let state = currentState()
        for continuation in stateContinuations.values {
            continuation.yield(state)
        }
    }
}
