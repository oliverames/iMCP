import Foundation
import JSONSchema
import MCP

/// Runs the script that changes the Notes app.
///
/// The Notes service uses the Notes app through `NSAppleScript`;
/// tests use a stand-in that sends nothing.
protocol NotesScriptRunning: Sendable {
    /// Runs `subroutine` of the script `source`, and returns the strings of the list that it returns.
    func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String]
}

/// Runs the script in the Notes app, which asks the person to allow it the first time.
struct AppleNotesScriptRunner: NotesScriptRunning {
    /// The strings of a list reply. An item that has no text, such as `missing value`, is an empty string,
    /// so that the items that follow it keep their places (a handler's fields are read by position).
    static func strings(of result: NSAppleEventDescriptor) -> [String] {
        guard result.descriptorType == typeAEList else { return [] }
        return (0 ..< result.numberOfItems).map { result.atIndex($0 + 1)?.stringValue ?? "" }
    }

    func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
        do {
            let result = try await NSAppleScript.execute(source, calling: subroutine, in: "com.apple.Notes")
            return Self.strings(of: result)
        } catch let error as NSAppleScript.ExecutionError {
            if error.number == Int(errAEEventNotPermitted) {
                throw NotesWriteError.automationDenied
            }
            // The script raises 4007 when a note changed after it was read.
            if error.number == 4007 {
                throw NotesWriteError.stale
            }
            throw NotesWriteError.scriptFailed(error.message)
        }
    }
}

/// The tools that create notes and folders.
///
/// They only add to the Notes app: nothing they do changes or removes what is already there.
/// The Notes service's "Allow tools that make changes" setting decides whether clients are offered them (see `NotesService.writesEnabledByDefault`).
enum NotesWriteTools {
    /// The Notes-only setting that "Allow tools that make changes" replaced. `ServiceWrites.migrateLegacySettings` moves it.
    static let settingKey = ServiceWrites.legacyNotesKey

    static let toolNames: Set<String> = ["notes_create", "notes_create_folder"]

    /// The `linkify` argument that the tools which write text through scripting share.
    static let linkifyValue: JSONSchema = .boolean(
        description:
            "Make web and mail addresses in the text into links that open when tapped (default true). Notes links an address by itself only while someone types it. A bare domain such as example.com is not linked. Pass false to keep the addresses as plain text",
        default: true
    )

    static var isEnabledInSettings: Bool {
        writesEnabled(in: .standard)
    }

    /// Whether "Allow tools that make changes" is on for Notes in `defaults`.
    static func writesEnabled(in defaults: UserDefaults) -> Bool {
        ServiceWrites.isEnabled(serviceID: ServiceWrites.notesServiceID, defaultValue: false, defaults: defaults)
    }

    /// Turns "Allow tools that make changes" for Notes on or off in `defaults`. Used by tests and the DEBUG self-test.
    static func setWritesEnabled(_ isEnabled: Bool, in defaults: UserDefaults) {
        ServiceWrites.setEnabled(isEnabled, serviceID: ServiceWrites.notesServiceID, defaults: defaults)
    }

    /// Throws unless `isEnabled`, so that a tool changes nothing while the setting is off.
    static func requireEnabled(_ isEnabled: Bool) throws {
        guard isEnabled else { throw NotesWriteError.writesDisabled }
    }

    /// The tools. They run only while the service's "Allow tools that make changes" setting is on, which `Service.call` checks.
    static func tools(
        runner: any NotesScriptRunning,
        mapper: any NotesIDMapping
    ) -> [Tool] {
        [
            Tool(
                name: "notes_create",
                description:
                    "Create a note in the Notes app. The title becomes the note's first line, and the body follows it. The note goes in the account's default folder unless a folder is given. Creating a note never changes existing notes. The result's identifier is the note's UUID (when the Notes database can be read) and scriptIdentifier is the Notes app's id; every Notes tool accepts either. Notes keeps less than Markdown can say: a link becomes its text followed by its address, which is made a tappable link unless linkify is false, a checklist becomes bullets that start with ☐ or ☑, and a numbered list becomes lines that start with their numbers. With macPath or dataBase64, the file is attached to the new note before it reports back, and the result carries attachmentIdentifier with sha256 and size; if attaching fails the note still exists and the result carries attachmentError instead of failing. Allowed only while \"Allow tools that make changes\" is on in iMCP+'s Notes settings.",
                inputSchema: .object(
                    properties: [
                        "title": .string(
                            description:
                                "The note's title, on one line, up to \(NotesWriteInput.maximumTitleLength) characters"
                        ),
                        "body": .string(
                            description:
                                "The note's contents, written in the given format, up to \(NotesWriteInput.maximumBodyLength) characters. Leave it out for a note with only a title"
                        ),
                        "format": .string(
                            description:
                                "How the body is written: plaintext shows it as written, and markdown converts it",
                            default: .string(NotesContentFormat.plaintext.rawValue),
                            enum: NotesContentFormat.allCases.map { .string($0.rawValue) }
                        ),
                        "folder": .string(
                            description:
                                "The folder for the note, written as Parent/Child for a folder inside another. Folder names can't contain \"/\". Leave it out for the account's default folder"
                        ),
                        "account": .string(
                            description:
                                "The name of the account that holds the folder, such as iCloud. Leave it out for the default account"
                        ),
                        "createMissingFolders": .boolean(
                            description:
                                "Create the folders of the path that don't exist. Without this, a folder that doesn't exist is an error",
                            default: false
                        ),
                        "linkify": NotesWriteTools.linkifyValue,
                        "macPath": .string(
                            description:
                                "Attach this file to the new note: its absolute path, inside the attachments folder (\(NotesAttachmentFolder.defaultURL.path)). Give macPath or dataBase64, not both"
                        ),
                        "mac_path": .string(
                            description: "The same path as macPath, under the spelling the Notes engine took."
                        ),
                        "dataBase64": .string(
                            description: "Attach this file instead: its contents, base64 encoded, with filename"
                        ),
                        "data_base64": .string(
                            description: "The same contents as dataBase64, under the spelling the Notes engine took."
                        ),
                        "filename": .string(
                            description: "The attached file's name, with its extension, for dataBase64 contents"
                        ),
                        "uti": .string(
                            description:
                                "Accepted for compatibility with the Notes engine's attach tools; Notes infers the type from the file itself"
                        ),
                    ],
                    required: ["title"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Create Note",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                let request = try NotesNoteRequest(
                    title: try requiredString("title", in: arguments),
                    body: try string("body", in: arguments) ?? "",
                    format: try format(in: arguments),
                    folder: try string("folder", in: arguments),
                    account: try string("account", in: arguments),
                    createMissingFolders: try bool("createMissingFolders", in: arguments) ?? false,
                    linkify: try bool("linkify", in: arguments) ?? true
                )
                let resolved = try await request.resolvingFolder(runner: runner)
                let result = try await runner.run(NotesScripts.source, calling: NotesScripts.createNote(resolved))
                guard result.count >= 4 else {
                    throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
                }
                var object: [String: Value] = [
                    "@context": "https://schema.org",
                    "@type": "NoteDigitalDocument",
                    "scriptIdentifier": .string(result[0]),
                    "name": .string(result[1]),
                    "folder": .string(result[2]),
                    "account": .string(result[3]),
                ]
                // The database can lag behind Notes by a moment, so the lookup waits a little.
                let uuids = await mapper.uuids(forResultIDs: [result[0]], awaitingNew: true)
                object.merge(NotesIdentifiers.fields(result[0], uuids: uuids)) { $1 }
                if object["identifier"] == nil {
                    object["description"] = .string(Self.unresolvedNote)
                }
                // Attach before reporting back, as the engine's create-with-attachment does in one
                // save: the note exists from here on, so a failed attach is reported on it, not thrown.
                let givenAttachPath = try aliasedString(["macPath", "mac_path"], in: arguments)
                let encodedAttach = try aliasedString(["dataBase64", "data_base64"], in: arguments)
                if givenAttachPath != nil || encodedAttach != nil {
                    _ = try string("uti", in: arguments)
                    var cleanup: URL?
                    do {
                        let attachPath: String
                        if let givenAttachPath {
                            guard encodedAttach == nil else {
                                throw NotesWriteError.invalid("Give macPath or dataBase64, not both")
                            }
                            let absolute = try NotesOrganizeInput.validatedPath(givenAttachPath, called: "path")
                            attachPath = try NotesAttachmentFolder.resolveExisting(
                                absolute,
                                in: NotesAttachmentFolder.defaultURL
                            )
                        } else if let encodedAttach {
                            let staged = try NotesAttachmentStaging.stage(
                                base64: encodedAttach,
                                filename: try requiredString("filename", in: arguments)
                            )
                            attachPath = staged.path
                            cleanup = staged.deletingLastPathComponent()
                        } else {
                            attachPath = ""
                        }
                        let digest = try NotesAttachmentStaging.digest(of: URL(fileURLWithPath: attachPath))
                        let fields = try await runner.run(
                            NotesOrganizeScripts.source,
                            calling: NotesOrganizeScripts.addAttachment(id: result[0], path: attachPath)
                        )
                        object["attachmentIdentifier"] = .string(fields.first ?? "")
                        if let name = fields.dropFirst().first {
                            object["attachmentName"] = .string(name)
                        }
                        object["sha256"] = .string(digest.sha256)
                        object["size"] = .int(digest.bytes)
                    } catch {
                        object["attachmentError"] = .string(error.localizedDescription)
                    }
                    cleanup.map { try? FileManager.default.removeItem(at: $0) }
                }
                NoteCard.show(
                    title: result[1],
                    html: request.bodyHTML,
                    folder: result[2],
                    account: result[3],
                    status: "Created"
                )
                return Value.object(object)
            },

            Tool(
                name: "notes_create_folder",
                description:
                    "Create a folder in the Notes app, at the top level of an account or inside a folder that exists. It is an error if the parent already has a folder with that name. The result's identifier is the folder's UUID (when the Notes database can be read) and scriptIdentifier is the Notes app's id. Allowed only while \"Allow tools that make changes\" is on in iMCP+'s Notes settings.",
                inputSchema: .object(
                    properties: [
                        "name": .string(
                            description:
                                "The new folder's name, up to \(NotesFolderPath.maximumNameLength) characters, without \"/\""
                        ),
                        "parent": .string(
                            description:
                                "The folder that holds the new one, written as Parent/Child for a folder inside another, or as its @id or x-coredata:// id from notes_folders. It must exist. Leave it out for the top level of the account"
                        ),
                        "account": .string(
                            description:
                                "The name of the account that holds the folder, such as iCloud. Leave it out for the default account"
                        ),
                    ],
                    required: ["name"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Create Note Folder",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                let parentText = try string("parent", in: arguments)
                let accountText = try string("account", in: arguments)
                var parentValue = parentText
                // A parent named by its identifier (as the Notes engine's notes_mkfolder takes it)
                // is turned into its real path through the account's folder tree, which the
                // create-folder script walks.
                if let parentText,
                    let target = try? NotesOrganizeInput.moveTarget(parentText),
                    case .folder(let reference) = target
                {
                    parentValue = try await NotesFolderResolver.components(
                        forReference: reference,
                        account: accountText,
                        runner: runner,
                        mapper: mapper
                    ).joined(separator: "/")
                }
                let request = try NotesFolderRequest(
                    name: try requiredString("name", in: arguments),
                    parent: parentValue,
                    account: accountText
                )
                let resolved = try await request.resolvingParent(runner: runner)
                let result = try await runner.run(NotesScripts.source, calling: NotesScripts.createFolder(resolved))
                guard result.count >= 3 else {
                    throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
                }
                var object: [String: Value] = [
                    "@context": "https://schema.org",
                    "@type": "Collection",
                    "scriptIdentifier": .string(result[0]),
                    "name": .string(result[1]),
                    "account": .string(result[2]),
                ]
                let uuids = await mapper.uuids(forResultIDs: [result[0]], awaitingNew: true)
                object.merge(NotesIdentifiers.fields(result[0], uuids: uuids)) { $1 }
                if object["identifier"] == nil {
                    object["description"] = .string(Self.unresolvedFolder)
                }
                return Value.object(object)
            },
        ]
    }

    private static let unresolvedNote =
        "The note was created. Its UUID could not be found in the Notes database yet, so only scriptIdentifier is given; the tools take it too, and notes_fetch finds the UUID later."
    private static let unresolvedFolder =
        "The folder was created. Its UUID could not be found in the Notes database yet, so only scriptIdentifier is given; notes_folders finds the UUID later."

    // MARK: - Arguments

    private static func string(_ name: String, in arguments: [String: Value]) throws -> String? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let string = value.stringValue else {
            throw NotesWriteError.invalid("\(name) must be a string")
        }
        return string
    }

    private static func requiredString(_ name: String, in arguments: [String: Value]) throws -> String {
        guard let string = try string(name, in: arguments) else {
            throw NotesWriteError.invalid("\(name) is required")
        }
        return string
    }

    private static func bool(_ name: String, in arguments: [String: Value]) throws -> Bool? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let bool = value.boolValue else {
            throw NotesWriteError.invalid("\(name) must be true or false")
        }
        return bool
    }

    /// A string under any of its spellings: both given and disagreeing refuses,
    /// so a path can't silently win over the base64 beside it (or the reverse).
    private static func aliasedString(_ names: [String], in arguments: [String: Value]) throws -> String? {
        var agreed: String?
        for name in names {
            guard let value = try string(name, in: arguments) else { continue }
            if let agreed, agreed != value {
                throw NotesWriteError.invalid("Pass \(names.joined(separator: " or ")), not both.")
            }
            agreed = value
        }
        return agreed
    }

    private static func format(in arguments: [String: Value]) throws -> NotesContentFormat {
        guard let name = try string("format", in: arguments) else { return .plaintext }
        guard let format = NotesContentFormat(rawValue: name) else {
            let choices = NotesContentFormat.allCases.map(\.rawValue).joined(separator: ", ")
            throw NotesWriteError.invalid("format must be one of: \(choices)")
        }
        return format
    }
}
