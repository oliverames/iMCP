import Contacts
import Foundation
import JSONSchema
import OSLog
import Ontology
import OrderedCollections

private let log = Logger.service("contacts")

private let contactKeys =
    [
        CNContactTypeKey,
        CNContactGivenNameKey,
        CNContactFamilyNameKey,
        CNContactBirthdayKey,
        CNContactOrganizationNameKey,
        CNContactJobTitleKey,
        CNContactPhoneNumbersKey,
        CNContactEmailAddressesKey,
        CNContactInstantMessageAddressesKey,
        CNContactSocialProfilesKey,
        CNContactUrlAddressesKey,
        CNContactPostalAddressesKey,
        CNContactRelationsKey,
    ] as [CNKeyDescriptor]

private let contactProperties: OrderedDictionary<String, JSONSchema> = [
    "givenName": .string(),
    "familyName": .string(),
    "organizationName": .string(),
    "jobTitle": .string(),
    "phoneNumbers": .object(
        properties: [
            "mobile": .string(),
            "work": .string(),
            "home": .string(),
        ],
        additionalProperties: true
    ),
    "emailAddresses": .object(
        properties: [
            "work": .string(),
            "home": .string(),
        ],
        additionalProperties: true
    ),
    "postalAddresses": .object(
        properties: [
            "work": .object(
                properties: [
                    "street": .string(),
                    "city": .string(),
                    "state": .string(),
                    "postalCode": .string(),
                    "country": .string(),
                ]
            ),
            "home": .object(
                properties: [
                    "street": .string(),
                    "city": .string(),
                    "state": .string(),
                    "postalCode": .string(),
                    "country": .string(),
                ]
            ),
        ],
        additionalProperties: true
    ),
    "birthday": .object(
        properties: [
            "day": .integer(minimum: 1, maximum: 31),
            "month": .integer(minimum: 1, maximum: 12),
            "year": .integer(),
        ],
        required: ["day", "month"]
    ),
]

final class ContactsService: Service {
    private var contactStore: CNContactStore { Self.sharedContactStore }
    private static let sharedContactStore = CNContactStore()
    private let contactStoreQueue = DispatchQueue(label: "iMCP.contacts", qos: .utility)

    static let shared = ContactsService()

    private func runContactStore<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            contactStoreQueue.async {
                continuation.resume(with: Result { try operation() })
            }
        }
    }

    /// The filters of `contacts_search`, without a name or an email address that is blank.
    static func searchFilters(
        from arguments: [String: Value]
    ) throws -> (name: String?, phone: String?, email: String?) {
        let name = try arguments.string("name")?.trimmingCharacters(in: .whitespaces)
        let phone = try arguments.string("phone")
        let email = try arguments.string("email")?.trimmingCharacters(in: .whitespaces).lowercased()
        return (
            name: name?.isEmpty == true ? nil : name,
            phone: phone,
            email: email?.isEmpty == true ? nil : email
        )
    }

    var isActivated: Bool {
        get async {
            let status = CNContactStore.authorizationStatus(for: .contacts)
            #if os(iOS)
                return status == .authorized || status == .limited
            #else
                return status == .authorized
            #endif
        }
    }

    func activate() async throws {
        log.debug("Activating contacts service")
        let status = CNContactStore.authorizationStatus(for: .contacts)
        switch status {
        case .authorized:
            log.debug("Contacts access authorized")
            return
        case .limited:
            // iOS limited access: the store answers with the contacts the person picked.
            log.debug("Contacts access limited")
            return
        case .denied:
            log.error("Contacts access denied")
            throw NSError(
                domain: "ContactsService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Contacts access denied"]
            )
        case .restricted:
            log.error("Contacts access restricted")
            throw NSError(
                domain: "ContactsService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Contacts access restricted"]
            )
        case .notDetermined:
            log.debug("Requesting contacts access")
            let granted = try await contactStore.requestAccess(for: .contacts)
            guard granted else {
                log.error("Contacts access denied")
                throw NSError(
                    domain: "ContactsService",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Contacts access denied"]
                )
            }
        @unknown default:
            log.error("Unknown contacts authorization status")
            throw NSError(
                domain: "ContactsService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown contacts authorization status"]
            )
        }
    }

    var tools: [Tool] {
        Tool(
            name: "contacts_me",
            description:
                "Get contact information about the user, including name, phone number, email, birthday, relations, address, online presence, and occupation. Always run this tool when the user asks a question that requires personal information about themselves.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Who Am I?",
                readOnlyHint: true,
                openWorldHint: false
            ),
            meta: AppWidget.view.toolMeta(kind: "contacts")
        ) { _ async throws -> Person? in
            #if os(iOS)
                // iOS has no unified "My Card" lookup. Ask the person to set My Card in
                // Settings > Contacts; until then this tool has no answer on iOS.
                throw NSError(
                    domain: "ContactsError",
                    code: 3,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "My Card isn't available on iOS. Set My Card in Settings > Contacts, then try again."
                    ]
                )
            #else
                let contact = try await self.runContactStore {
                    try self.contactStore.unifiedMeContactWithKeys(toFetch: contactKeys)
                }
                return listedPerson(from: contact)
            #endif
        }

        Tool(
            name: "contacts_search",
            description:
                "Search contacts by name, phone number, and/or email",
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description: "Name to search for"
                    ),
                    "phone": .string(
                        description: "Phone number to search for"
                    ),
                    "email": .string(
                        description: "Email address to search for"
                    ),
                    "limit": .integer(
                        description: "Maximum number of contacts to return. Returns every match by default.",
                        minimum: 1
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Search Contacts",
                readOnlyHint: true,
                openWorldHint: false
            ),
            meta: AppWidget.view.toolMeta(kind: "contacts")
        ) { arguments in
            let filters = try Self.searchFilters(from: arguments)
            var predicates: [NSPredicate] = []

            if let name = filters.name {
                predicates.append(CNContact.predicateForContacts(matchingName: name))
            }

            if let phone = filters.phone {
                let phoneNumber = CNPhoneNumber(stringValue: phone)
                predicates.append(CNContact.predicateForContacts(matching: phoneNumber))
            }

            if let email = filters.email {
                predicates.append(CNContact.predicateForContacts(matchingEmailAddress: email))
            }

            guard !predicates.isEmpty else {
                throw NSError(
                    domain: "ContactsService",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "At least one valid search parameter is required"
                    ]
                )
            }

            let contacts = try await self.runContactStore { () -> [CNContact] in
                if predicates.count == 1 {
                    return try self.contactStore.unifiedContacts(
                        matching: predicates[0],
                        keysToFetch: contactKeys
                    )
                }
                var intersection: [CNContact]?
                for predicate in predicates {
                    let matched = try self.contactStore.unifiedContacts(
                        matching: predicate,
                        keysToFetch: contactKeys
                    )
                    if let current = intersection {
                        let ids = Set(matched.map(\.identifier))
                        intersection = current.filter { ids.contains($0.identifier) }
                    } else {
                        intersection = matched
                    }
                    if intersection?.isEmpty == true { break }
                }
                return intersection ?? []
            }

            let limit = arguments["limit"]?.intValue.map { max($0, 1) } ?? Int.max
            let people = contacts.compactMap { listedPerson(from: $0) }
            return JSONLDGraph(Array(people.prefix(limit)))
        }

        Tool(
            name: "contacts_list",
            description:
                "List contacts in a stable order. Returns every contact by default; use limit and offset to page through large address books.",
            inputSchema: .object(
                properties: [
                    "limit": .integer(
                        description: "Maximum number of contacts to return",
                        minimum: 1
                    ),
                    "offset": .integer(
                        description: "Number of contacts to skip, in the same stable order",
                        default: .int(0),
                        minimum: 0
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Contacts",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            var limit = Int.max
            if case .int(let value) = arguments["limit"], value > 0 {
                limit = value
            }
            var offset = 0
            if case .int(let value) = arguments["offset"], value > 0 {
                offset = value
            }

            let people = try await self.runContactStore { () -> [Person] in
                var results: [Person] = []
                var skipped = 0
                let request = CNContactFetchRequest(keysToFetch: contactKeys)
                request.unifyResults = true
                request.sortOrder = .userDefault
                try self.contactStore.enumerateContacts(with: request) { contact, stop in
                    // Filter before paging so skipped organizations do not shorten pages.
                    guard let person = listedPerson(from: contact) else { return }
                    if skipped < offset {
                        skipped += 1
                        return
                    }
                    results.append(person)
                    if results.count >= limit {
                        stop.pointee = true
                    }
                }
                return results
            }

            return JSONLDGraph(people)
        }

        Tool(
            name: "contacts_update",
            description:
                "Update an existing contact's information. Only provide values for properties that need to be changed; omit any properties that should remain unchanged. Reading or changing contact notes is not supported.",
            inputSchema: .object(
                properties: ([
                    "identifier": .string(
                        description: "Unique identifier of the contact to update"
                    )
                ] as OrderedDictionary).merging(
                    contactProperties,
                    uniquingKeysWith: { new, _ in new }
                ),
                required: ["identifier"]
            ),
            annotations: .init(
                title: "Update Contact",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard case let .string(identifier) = arguments["identifier"], !identifier.isEmpty else {
                throw NSError(
                    domain: "ContactsService",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Valid contact identifier required"]
                )
            }

            // Serialize the fetch, edit, and save together
            // so later updates use the latest contact.
            return try await self.runContactStore {
                // Preserve the stored identity and leave unfetched fields untouched.
                let request = CNContactFetchRequest(keysToFetch: contactKeys)
                request.predicate = CNContact.predicateForContacts(withIdentifiers: [identifier])
                request.mutableObjects = true
                request.unifyResults = true

                var contact: CNMutableContact?
                try self.contactStore.enumerateContacts(with: request) { fetchedContact, stop in
                    contact = fetchedContact as? CNMutableContact
                    stop.pointee = true
                }

                guard let updatedContact = contact else {
                    throw NSError(
                        domain: "ContactsService",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Contact not found with identifier: \(identifier)"
                        ]
                    )
                }

                updatedContact.populate(from: arguments)

                let saveRequest = CNSaveRequest()
                saveRequest.update(updatedContact)

                try self.contactStore.execute(saveRequest)
                return listedPerson(from: updatedContact)
            }
        }

        Tool(
            name: "contacts_create",
            description:
                "Create a new contact with the specified information.",
            inputSchema: .object(
                properties: contactProperties,
                required: ["givenName"]
            ),
            annotations: .init(
                title: "Create Contact",
                readOnlyHint: false,
                openWorldHint: false
            )
        ) { arguments in
            return try await self.runContactStore {
                let newContact = CNMutableContact()
                newContact.populate(from: arguments)

                if newContact.givenName.isEmpty {
                    throw NSError(
                        domain: "ContactsService",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Given name is required"]
                    )
                }

                let saveRequest = CNSaveRequest()
                saveRequest.add(newContact, toContainerWithIdentifier: nil)

                try self.contactStore.execute(saveRequest)
                return Person(newContact)
            }
        }
    }
}

/// Includes people marked as companies in Contacts.
/// Excludes organization cards without a given or family name.
private func listedPerson(from contact: CNContact) -> Person? {
    if let person = Person(contact) {
        return person
    }
    guard contact.contactType == .organization,
        !contact.givenName.isEmpty || !contact.familyName.isEmpty,
        let copy = contact.mutableCopy() as? CNMutableContact
    else { return nil }

    copy.contactType = .person
    return Person(copy)
}
