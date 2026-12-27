import Foundation
import Darwin

struct VoiceError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum Voiceprint {
    static let schemaVersion = 1
    static let modelVersion = "community1-7eab74f3"
    static let preprocessingVersion = "fbank-tile-16k-v1"
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Automation")

    static func unit(_ vector: [Float]) throws -> [Float] {
        let norm = sqrt(vector.reduce(Float.zero) { $0 + $1 * $1 })
        guard vector.count == 256, norm.isFinite, norm > 0 else { throw VoiceError("Invalid voice vector.") }
        return vector.map { $0 / norm }
    }

    static func centroid(_ vectors: [[Float]]) throws -> [Float] {
        var sum = [Float](repeating: 0, count: 256)
        for vector in vectors {
            let normalized = try unit(vector)
            for i in sum.indices { sum[i] += normalized[i] }
        }
        return try unit(sum)
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(Float.zero) { $0 + $1.0 * $1.1 }
    }
}

struct VoiceSession: Codable, Equatable, Sendable {
    var recordingId: String
    var recordedAt: Date?
    var modelVersion = Voiceprint.modelVersion
    var preprocessingVersion = Voiceprint.preprocessingVersion
    var centroid: [Float]
    var cleanTurnCount: Int
    var cleanSeconds: Double
    var sourceTurnIndices: [Int]
    var sourceRemoteNumbers: [Int]
    var enrolledAt = Date()

    var usesCurrentVersions: Bool {
        modelVersion == Voiceprint.modelVersion && preprocessingVersion == Voiceprint.preprocessingVersion
    }
}

struct VoicePerson: Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var createdAt = Date()
    var updatedAt = Date()
    var sessions: [VoiceSession] = []
}

struct VoiceprintLibrary: Codable, Equatable, Sendable {
    var schemaVersion = Voiceprint.schemaVersion
    var people: [VoicePerson] = []

    func profiles(excludingRecordingId id: String) throws -> [String: [Float]] {
        var result: [String: [Float]] = [:]
        for person in people {
            let sessions = person.sessions.filter {
                $0.recordingId != id && $0.usesCurrentVersions
            }
            if !sessions.isEmpty { result[person.name] = try Voiceprint.centroid(sessions.map(\.centroid)) }
        }
        return result
    }

    static func trimmedName(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw VoiceError("Missing person name.") }
        return name
    }

    mutating func upsert(name: String, session: VoiceSession) throws {
        let name = try Self.trimmedName(name)
        let i = people.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame } ?? people.count
        if i == people.count { people.append(VoicePerson(name: name)) }
        people[i].sessions.removeAll {
            $0.recordingId == session.recordingId && $0.modelVersion == session.modelVersion &&
                $0.preprocessingVersion == session.preprocessingVersion
        }
        people[i].sessions.append(session)
        people[i].updatedAt = Date()
    }

    mutating func delete(_ key: String, recording: String?, allVersions: Bool = false) throws {
        let key = try Self.trimmedName(key)
        guard !allVersions || recording != nil else { throw VoiceError("--all-versions requires --recording.") }
        guard let i = people.firstIndex(where: {
            $0.id == UUID(uuidString: key) || $0.name.caseInsensitiveCompare(key) == .orderedSame
        }) else { throw VoiceError("Unknown person.") }
        if let recording {
            let count = people[i].sessions.count
            people[i].sessions.removeAll {
                $0.recordingId == recording && (allVersions || $0.usesCurrentVersions)
            }
            guard people[i].sessions.count < count else { throw VoiceError("Unknown recording or version.") }
            people[i].updatedAt = Date()
            if !people[i].sessions.isEmpty { return }
        }
        people.remove(at: i)
    }
}

struct VoiceprintStore: Sendable {
    var url = Voiceprint.root.appendingPathComponent("Voices/voices.json")

    private func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    // realpath needs an existing file. Resolve the longest existing prefix before creating anything.
    static func resolvedPath(_ url: URL) throws -> URL {
        var prefix = url.absoluteURL.standardized
        var tail: [String] = []
        while true {
            if let path = realpath(prefix.path, nil) {
                defer { free(path) }
                return tail.reversed().reduce(URL(fileURLWithPath: String(cString: path))) {
                    $0.appendingPathComponent($1)
                }
            }
            guard errno == ENOENT, prefix.path != "/" else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            tail.append(prefix.lastPathComponent)
            prefix.deleteLastPathComponent()
        }
    }

    func validateLocation() throws {
        let paths = [url.absoluteURL.standardized, try Self.resolvedPath(url)].map { $0.path.lowercased() }
        for root in [MeetingPaths.recordingsRoot, MeetingPaths.meRoot] {
            for base in [root.absoluteURL.standardized, try Self.resolvedPath(root)] {
                let excluded = base.path.lowercased()
                if paths.contains(where: { $0 == excluded || $0.hasPrefix(excluded + "/") }) {
                    throw VoiceError("Voice library must be outside MeetingRecordings and LifeBase.")
                }
            }
        }
    }

    private func directory(create: Bool) throws -> Int32? {
        try validateLocation()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open("/", flags)
        guard fd >= 0 else { throw failure() }
        // Walk from the root so even intermediate mkdir operations never follow a symlink.
        for component in url.pathComponents.dropFirst().dropLast() {
            var next = openat(fd, component, flags)
            if next < 0 && errno == ENOENT {
                if !create { close(fd); return nil }
                if mkdirat(fd, component, 0o700) == 0 || errno == EEXIST {
                    next = openat(fd, component, flags)
                }
            }
            guard next >= 0 else {
                let error = failure()
                close(fd)
                throw error
            }
            close(fd)
            fd = next
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            close(fd)
            throw VoiceError("Voice directory must be private (0700) and owned by you.")
        }
        return fd
    }

    private func read(in dir: Int32) throws -> (library: VoiceprintLibrary, data: Data) {
        let fd = openat(dir, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return (VoiceprintLibrary(), Data()) }
            throw failure()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600 else {
            throw VoiceError("Voice library must be a private regular file (0600) owned by you.")
        }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        var library = try MeetingStorage.decoder().decode(VoiceprintLibrary.self, from: data)
        guard library.schemaVersion == Voiceprint.schemaVersion else { throw VoiceError("Unknown voice schema.") }
        for i in library.people.indices {
            library.people[i].name = try VoiceprintLibrary.trimmedName(library.people[i].name)
        }
        return (library, data)
    }

    func snapshot() throws -> (library: VoiceprintLibrary, data: Data) {
        guard let dir = try directory(create: false) else { return (VoiceprintLibrary(), Data()) }
        defer { close(dir) }
        return try read(in: dir)
    }

    // Serialize read-modify-rename across CLI processes on the stable directory descriptor.
    func update(_ change: (inout VoiceprintLibrary) throws -> Void) throws {
        guard let dir = try directory(create: true) else { throw VoiceError("Missing voice directory.") }
        defer { close(dir) }
        guard flock(dir, LOCK_EX) == 0 else { throw failure() }
        var library = try read(in: dir).library
        try change(&library)
        let data = try MeetingStorage.encoder().encode(library)
        let tmp = ".voices-\(UUID().uuidString)"
        let fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure() }
        defer { close(fd); unlinkat(dir, tmp, 0) }
        guard fchmod(fd, 0o600) == 0 else { throw failure() }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard renameat(dir, tmp, dir, url.lastPathComponent) == 0 else { throw failure() }
    }
}
