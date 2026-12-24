import AutomationMobileCore
import Foundation
import Security

enum KeychainStoreError: Error, LocalizedError {
    case osStatus(OSStatus, operation: String)

    var errorDescription: String? {
        switch self {
        case .osStatus(let status, let operation):
            return "Keychain \(operation) failed (OSStatus \(status))."
        }
    }
}

struct PendingEnrolledServerCredentials: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let skirosBaseURL: String
    let skirosToken: String
    let installationID: String
    let enrolledAt: Date

    var description: String {
        "PendingEnrolledServerCredentials(host: \(skirosBaseURL), installationID: \(installationID), skirosToken: <redacted>)"
    }

    var debugDescription: String {
        description
    }
}

final class KeychainStore: T3AuthStore, Sendable {
    private static let service = "com.tarantsov.automation.mobile"
    private static let dpopKeyAccount = "t3.dpop.privateKey"
    private static let credentialsAccount = "t3.session.credentials"
    private static let setupBundleAccount = "mobile.setup.bundle"
    private static let installationIDAccount = "mobile.push.installationID"
    private static let pendingEnrollmentAccount = "mobile.enrollment.pending"

    init() {}

    // MARK: - T3AuthStore

    func loadKeyData() throws -> Data? {
        try readData(account: Self.dpopKeyAccount)
    }

    func saveKeyData(_ data: Data) throws {
        try writeData(data, account: Self.dpopKeyAccount)
    }

    func loadCredentials() throws -> T3SessionCredentials? {
        guard let data = try readData(account: Self.credentialsAccount) else {
            return nil
        }
        return try JSONDecoder().decode(T3SessionCredentials.self, from: data)
    }

    func saveCredentials(_ credentials: T3SessionCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        try writeData(data, account: Self.credentialsAccount)
    }

    func clearCredentials() throws {
        try deleteItem(account: Self.credentialsAccount)
    }

    // MARK: - SetupBundle

    func loadSetupBundle() throws -> SetupBundle? {
        guard let data = try readData(account: Self.setupBundleAccount) else {
            return nil
        }
        let bundle = try JSONDecoder().decode(SetupBundle.self, from: data)
        try bundle.validate()
        return bundle
    }

    func saveSetupBundle(_ bundle: SetupBundle) throws {
        let data = try JSONEncoder().encode(bundle)
        try writeData(data, account: Self.setupBundleAccount)
    }

    func clearSetupBundle() throws {
        try deleteItem(account: Self.setupBundleAccount)
    }

    // MARK: - Installation ID

    func loadInstallationID() throws -> String? {
        guard let data = try readData(account: Self.installationIDAccount) else {
            return nil
        }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func saveInstallationID(_ installationID: String) throws {
        try writeData(Data(installationID.utf8), account: Self.installationIDAccount)
    }

    // MARK: - Pending Enrolled Server Credentials

    func loadPendingEnrollment() throws -> PendingEnrolledServerCredentials? {
        guard let data = try readData(account: Self.pendingEnrollmentAccount) else {
            return nil
        }
        return try JSONDecoder().decode(PendingEnrolledServerCredentials.self, from: data)
    }

    func savePendingEnrollment(_ pending: PendingEnrolledServerCredentials) throws {
        let data = try JSONEncoder().encode(pending)
        try writeData(data, account: Self.pendingEnrollmentAccount)
    }

    func clearPendingEnrollment() throws {
        try deleteItem(account: Self.pendingEnrollmentAccount)
    }

    // MARK: - Low-Level Security Helpers

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
    }

    private func readData(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.osStatus(status, operation: "read(\(account))")
        }
        return item as? Data
    }

    private func writeData(_ data: Data, account: String) throws {
        let query = baseQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainStoreError.osStatus(updateStatus, operation: "update(\(account))")
        }

        var addQuery = query
        for (key, value) in attributes {
            addQuery[key] = value
        }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainStoreError.osStatus(addStatus, operation: "add(\(account))")
        }
    }

    private func deleteItem(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.osStatus(status, operation: "delete(\(account))")
        }
    }
}
