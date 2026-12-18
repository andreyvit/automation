import Contacts
import Foundation

/// Native `CNContactStore` MCP tool provider implementing all 8 `contacts_*` tools in-process.
final class MCPContactsProvider: MCPToolProvider, @unchecked Sendable {
    let scope: MCPToolScope = .appleContacts

    private let store = CNContactStore()
    private let queue = DispatchQueue(label: "Automation.MCP.Contacts", qos: .userInitiated)

    private struct LabeledItem: Codable {
        var label: String
        var value: String
    }

    private struct PostalAddressItem: Codable {
        var label: String
        var street: String
        var city: String
        var state: String
        var postalCode: String
        var country: String
    }

    private struct BirthdayItem: Codable {
        var year: Int?
        var month: Int
        var day: Int
    }

    private struct ContactOut: Codable {
        var id: String
        var fullName: String
        var givenName: String
        var middleName: String
        var familyName: String
        var nickname: String
        var organizationName: String
        var departmentName: String
        var jobTitle: String
        var phones: [LabeledItem]
        var emails: [LabeledItem]
        var urls: [LabeledItem]
        var addresses: [PostalAddressItem]
        var birthday: BirthdayItem?
    }

    private struct GroupOut: Codable {
        var id: String
        var name: String
        var memberCount: Int
    }

    private struct ListOut: Codable {
        var total: Int
        var offset: Int
        var contacts: [ContactOut]
    }

    private struct SearchOut: Codable {
        var total: Int
        var contacts: [ContactOut]
    }

    private static let fetchKeys: [CNKeyDescriptor] = [
        CNContactIdentifierKey as CNKeyDescriptor,
        CNContactGivenNameKey as CNKeyDescriptor,
        CNContactMiddleNameKey as CNKeyDescriptor,
        CNContactFamilyNameKey as CNKeyDescriptor,
        CNContactNicknameKey as CNKeyDescriptor,
        CNContactOrganizationNameKey as CNKeyDescriptor,
        CNContactDepartmentNameKey as CNKeyDescriptor,
        CNContactJobTitleKey as CNKeyDescriptor,
        CNContactPhoneNumbersKey as CNKeyDescriptor,
        CNContactEmailAddressesKey as CNKeyDescriptor,
        CNContactUrlAddressesKey as CNKeyDescriptor,
        CNContactPostalAddressesKey as CNKeyDescriptor,
        CNContactBirthdayKey as CNKeyDescriptor,
        CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
    ]

    let tools: [MCPToolDefinition] = {
        let labeledArraySchema: JSONValue = [
            "type": "array",
            "items": [
                "type": "object",
                "properties": [
                    "label": ["type": "string"],
                    "value": ["type": "string"],
                ],
                "required": ["label", "value"],
            ],
        ]
        let birthdaySchema: JSONValue = [
            "type": "object",
            "properties": [
                "year": ["type": "integer"],
                "month": ["type": "integer", "minimum": 1, "maximum": 12],
                "day": ["type": "integer", "minimum": 1, "maximum": 31],
            ],
            "required": ["month", "day"],
        ]
        let contactWriteProps: [String: JSONValue] = [
            "givenName": ["type": "string"],
            "middleName": ["type": "string"],
            "familyName": ["type": "string"],
            "nickname": ["type": "string"],
            "organizationName": ["type": "string"],
            "departmentName": ["type": "string"],
            "jobTitle": ["type": "string"],
            "phones": labeledArraySchema,
            "emails": labeledArraySchema,
            "urls": labeledArraySchema,
            "birthday": birthdaySchema,
        ]
        var updateProps = contactWriteProps
        updateProps["id"] = ["type": "string"]

        return [
            MCPToolDefinition(
                name: "contacts_search",
                description: "Search Apple Contacts natively via CNContactStore by name, email, phone, or organization.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "Search text (name, email, phone digits, or organization)"],
                        "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50],
                    ],
                    "required": ["query"],
                ],
                annotations: MCPToolAnnotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "contacts_list",
                description: "List Apple Contacts natively via CNContactStore with pagination.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "limit": ["type": "integer", "minimum": 1, "maximum": 500, "default": 100],
                        "offset": ["type": "integer", "minimum": 0, "default": 0],
                    ],
                ],
                annotations: MCPToolAnnotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "contacts_get",
                description: "Fetch full details of one Apple Contact by identifier.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string", "description": "CNContact identifier"],
                    ],
                    "required": ["id"],
                ],
                annotations: MCPToolAnnotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "contacts_groups",
                description: "List all Apple Contacts groups and member counts.",
                inputSchema: ["type": "object", "properties": [:]],
                annotations: MCPToolAnnotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "contacts_group_members",
                description: "List contacts belonging to a specific Apple Contacts group.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "groupId": ["type": "string", "description": "CNGroup identifier"],
                    ],
                    "required": ["groupId"],
                ],
                annotations: MCPToolAnnotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "contacts_create",
                description: "Create a new Apple Contact natively via CNContactStore.",
                inputSchema: [
                    "type": "object",
                    "properties": .object(contactWriteProps),
                ],
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "contacts_update",
                description: "Update an existing Apple Contact by identifier. Only provided fields are modified.",
                inputSchema: [
                    "type": "object",
                    "properties": .object(updateProps),
                    "required": ["id"],
                ],
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "contacts_delete",
                description: "Delete an Apple Contact by identifier.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string"],
                    ],
                    "required": ["id"],
                ],
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false)
            ),
        ]
    }()

    func callTool(name: String, arguments: [String: JSONValue]) async -> MCPToolResult {
        do {
            try await ensureAuthorized()
            let output: String = try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        let json = try self.execute(name: name, arguments: arguments)
                        continuation.resume(returning: json)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            return .text(output)
        } catch {
            return .error("Error: \(error.localizedDescription)")
        }
    }

    // MARK: - Authorization

    private func ensureAuthorized() async throws {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .authorized { return }
        if status == .denied || status == .restricted {
            throw NSError(domain: "MCPContactsProvider", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Contacts permission \(Self.statusDescription(status)). Grant Contacts access to Automation in System Settings -> Privacy & Security -> Contacts."
            ])
        }
        let granted = try await store.requestAccess(for: .contacts)
        guard granted else {
            throw NSError(domain: "MCPContactsProvider", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Contacts access not granted. Allow Automation in System Settings -> Privacy & Security -> Contacts."
            ])
        }
    }

    static func statusDescription(_ status: CNAuthorizationStatus) -> String {
        switch status {
        case .authorized: "authorized"
        case .notDetermined: "notDetermined"
        case .denied: "denied"
        case .restricted: "restricted"
        @unknown default: "unknown"
        }
    }

    // MARK: - Tool dispatch

    private func execute(name: String, arguments: [String: JSONValue]) throws -> String {
        switch name {
        case "contacts_search":
            guard let rawQuery = arguments["query"]?.stringValue else {
                throw error("Missing required field: query")
            }
            let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let limit = min(max(arguments["limit"]?.intValue ?? 50, 1), 200)
            let digits = query.filter(\.isNumber)
            let all = try fetchAllContacts()
            let matches = all.compactMap { contact -> ContactOut? in
                let out = toOut(contact)
                let haystack = [
                    out.fullName, out.givenName, out.middleName, out.familyName,
                    out.nickname, out.organizationName, out.departmentName, out.jobTitle,
                ].joined(separator: " ").lowercased()
                if haystack.contains(query) { return out }
                if out.emails.contains(where: { $0.value.lowercased().contains(query) }) { return out }
                if out.phones.contains(where: { p in
                    if p.value.lowercased().contains(query) { return true }
                    if digits.count >= 3 && p.value.filter(\.isNumber).contains(digits) { return true }
                    return false
                }) { return out }
                return nil
            }
            return try encodePretty(SearchOut(total: matches.count, contacts: Array(matches.prefix(limit))))

        case "contacts_list":
            let limit = min(max(arguments["limit"]?.intValue ?? 100, 1), 500)
            let offset = max(arguments["offset"]?.intValue ?? 0, 0)
            let all = try fetchAllContacts()
            let slice = all.dropFirst(offset).prefix(limit).map(toOut)
            return try encodePretty(ListOut(total: all.count, offset: offset, contacts: Array(slice)))

        case "contacts_get":
            guard let id = arguments["id"]?.stringValue, !id.isEmpty else {
                throw error("Missing required field: id")
            }
            let contact = try store.unifiedContact(withIdentifier: id, keysToFetch: Self.fetchKeys)
            return try encodePretty(toOut(contact))

        case "contacts_groups":
            let groups = try store.groups(matching: nil)
            let out: [GroupOut] = try groups.map { group in
                let members = try store.unifiedContacts(
                    matching: CNContact.predicateForContactsInGroup(withIdentifier: group.identifier),
                    keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor]
                )
                return GroupOut(id: group.identifier, name: group.name, memberCount: members.count)
            }
            return try encodePretty(["groups": out])

        case "contacts_group_members":
            guard let groupId = arguments["groupId"]?.stringValue, !groupId.isEmpty else {
                throw error("Missing required field: groupId")
            }
            let members = try store.unifiedContacts(
                matching: CNContact.predicateForContactsInGroup(withIdentifier: groupId),
                keysToFetch: Self.fetchKeys
            )
            return try encodePretty(["contacts": members.map(toOut)])

        case "contacts_create":
            let mutable = CNMutableContact()
            try applyFields(mutable, from: arguments)
            let save = CNSaveRequest()
            save.add(mutable, toContainerWithIdentifier: nil)
            try store.execute(save)
            let created = try store.unifiedContact(withIdentifier: mutable.identifier, keysToFetch: Self.fetchKeys)
            return try encodePretty(toOut(created))

        case "contacts_update":
            guard let id = arguments["id"]?.stringValue, !id.isEmpty else {
                throw error("Missing required field: id")
            }
            let existing = try store.unifiedContact(withIdentifier: id, keysToFetch: Self.fetchKeys)
            guard let mutable = existing.mutableCopy() as? CNMutableContact else {
                throw error("Failed to create mutable copy of contact")
            }
            try applyFields(mutable, from: arguments)
            let save = CNSaveRequest()
            save.update(mutable)
            try store.execute(save)
            let updated = try store.unifiedContact(withIdentifier: id, keysToFetch: Self.fetchKeys)
            return try encodePretty(toOut(updated))

        case "contacts_delete":
            guard let id = arguments["id"]?.stringValue, !id.isEmpty else {
                throw error("Missing required field: id")
            }
            let existing = try store.unifiedContact(withIdentifier: id, keysToFetch: Self.fetchKeys)
            guard let mutable = existing.mutableCopy() as? CNMutableContact else {
                throw error("Failed to create mutable copy of contact")
            }
            let save = CNSaveRequest()
            save.delete(mutable)
            try store.execute(save)
            return try encodePretty(["deleted": id])

        default:
            throw error("Unknown contacts tool: \(name)")
        }
    }

    private func fetchAllContacts() throws -> [CNContact] {
        var result: [CNContact] = []
        let request = CNContactFetchRequest(keysToFetch: Self.fetchKeys)
        request.sortOrder = .givenName
        try store.enumerateContacts(with: request) { contact, _ in
            result.append(contact)
        }
        return result
    }

    private func applyFields(_ contact: CNMutableContact, from args: [String: JSONValue]) throws {
        if let v = args["givenName"]?.stringValue { contact.givenName = v }
        if let v = args["middleName"]?.stringValue { contact.middleName = v }
        if let v = args["familyName"]?.stringValue { contact.familyName = v }
        if let v = args["nickname"]?.stringValue { contact.nickname = v }
        if let v = args["organizationName"]?.stringValue { contact.organizationName = v }
        if let v = args["departmentName"]?.stringValue { contact.departmentName = v }
        if let v = args["jobTitle"]?.stringValue { contact.jobTitle = v }

        if let phones = args["phones"]?.arrayValue {
            contact.phoneNumbers = try phones.map { item in
                let (label, value) = try parseLabeledItem(item, field: "phones")
                return CNLabeledValue(label: Self.rawLabel(label), value: CNPhoneNumber(stringValue: value))
            }
        }
        if let emails = args["emails"]?.arrayValue {
            contact.emailAddresses = try emails.map { item in
                let (label, value) = try parseLabeledItem(item, field: "emails")
                return CNLabeledValue(label: Self.rawLabel(label), value: value as NSString)
            }
        }
        if let urls = args["urls"]?.arrayValue {
            contact.urlAddresses = try urls.map { item in
                let (label, value) = try parseLabeledItem(item, field: "urls")
                return CNLabeledValue(label: Self.rawLabel(label), value: value as NSString)
            }
        }
        if let bday = args["birthday"]?.objectValue {
            guard let month = bday["month"]?.intValue, (1...12).contains(month),
                  let day = bday["day"]?.intValue, (1...31).contains(day)
            else {
                throw error("Invalid birthday: month (1-12) and day (1-31) are required")
            }
            var comps = DateComponents()
            comps.month = month
            comps.day = day
            if let year = bday["year"]?.intValue { comps.year = year }
            contact.birthday = comps
        }
    }

    private func parseLabeledItem(_ value: JSONValue, field: String) throws -> (String, String) {
        guard let obj = value.objectValue,
              let label = obj["label"]?.stringValue,
              let itemVal = obj["value"]?.stringValue
        else {
            throw error("Each entry in '\(field)' must be an object with string 'label' and 'value'")
        }
        return (label, itemVal)
    }

    private func toOut(_ contact: CNContact) -> ContactOut {
        let full = CNContactFormatter.string(from: contact, style: .fullName)
            ?? [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        let phones = contact.phoneNumbers.map { LabeledItem(label: Self.cleanLabel($0.label), value: $0.value.stringValue) }
        let emails = contact.emailAddresses.map { LabeledItem(label: Self.cleanLabel($0.label), value: $0.value as String) }
        let urls = contact.urlAddresses.map { LabeledItem(label: Self.cleanLabel($0.label), value: $0.value as String) }
        let addresses = contact.postalAddresses.map {
            PostalAddressItem(
                label: Self.cleanLabel($0.label),
                street: $0.value.street,
                city: $0.value.city,
                state: $0.value.state,
                postalCode: $0.value.postalCode,
                country: $0.value.country
            )
        }
        var birthday: BirthdayItem?
        if let b = contact.birthday, let month = b.month, let day = b.day,
           month != NSDateComponentUndefined, day != NSDateComponentUndefined {
            let year = (b.year != nil && b.year != NSDateComponentUndefined) ? b.year : nil
            birthday = BirthdayItem(year: year, month: month, day: day)
        }
        return ContactOut(
            id: contact.identifier,
            fullName: full,
            givenName: contact.givenName,
            middleName: contact.middleName,
            familyName: contact.familyName,
            nickname: contact.nickname,
            organizationName: contact.organizationName,
            departmentName: contact.departmentName,
            jobTitle: contact.jobTitle,
            phones: phones,
            emails: emails,
            urls: urls,
            addresses: addresses,
            birthday: birthday
        )
    }

    static func cleanLabel(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "other" }
        return CNLabeledValue<NSString>.localizedString(forLabel: raw)
    }

    static func rawLabel(_ input: String) -> String {
        switch input.lowercased() {
        case "home": CNLabelHome
        case "work": CNLabelWork
        case "mobile", "cell": CNLabelPhoneNumberMobile
        case "iphone": CNLabelPhoneNumberiPhone
        case "main": CNLabelPhoneNumberMain
        case "other": CNLabelOther
        case "homepage": CNLabelURLAddressHomePage
        default: input
        }
    }

    private func encodePretty<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private func error(_ message: String) -> NSError {
        NSError(domain: "MCPContactsProvider", code: 10, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
