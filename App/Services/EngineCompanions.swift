import AppKit
import JSONSchema
import MCP

/// iMCP's own tools for things that an engine can do and the app can do without the helper.
///
/// They go with the Notes service and follow the same switches as any other tool.
/// `reminders_show`, which used to be one, is part of the Reminders service (`RemindersShow`).
enum EngineCompanions {
    /// The tools that a client on another device can't use, each with what it does on this Mac.
    /// What's on the clipboard can be a file on this Mac, which the client could then read from the note,
    /// and showing a reminder opens an app on this Mac's screen.
    static let localOnlyReasons: [String: String] = [
        "notes_attach_clipboard": "reads this Mac's clipboard",
        RemindersShow.name: "opens the Reminders app on this Mac",
    ]

    static var localOnly: Set<String> { Set(localOnlyReasons.keys) }

    static func localOnlyReason(_ tool: String) -> String {
        localOnlyReasons[tool] ?? "acts on this Mac itself"
    }

    /// Attaches what is on the clipboard to a note, through iMCP's own attachment tool.
    /// - Parameters:
    ///   - read: Reads the file or image on the clipboard.
    ///   - isAttachmentOff: Whether the person switched off the tool that attaches files.
    ///   - attach: Calls that tool.
    static func clipboardAttachment(
        read: @escaping @Sendable () async throws -> ClipboardFile,
        isAttachmentOff: @escaping @Sendable () -> Bool,
        attach: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        Tool(
            name: "notes_attach_clipboard",
            description:
                "Attach the one file, image, or PDF that is on this Mac's clipboard to the end of a note. Ask the person to copy it first. It reads the clipboard only for this call, and the result names what was attached. Needs Allow tools that make changes.",
            inputSchema: .object(
                properties: [
                    "id": .string(
                        description:
                            "The note's UUID, or its id as the Notes app reports it, starting with x-coredata://"
                    ),
                    "filename": .string(description: "A name for the attachment, with its extension"),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Attach Clipboard to Note",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            guard case .string(let id) = arguments["id"], !id.isEmpty else {
                throw EngineError("id is required.")
            }
            guard !isAttachmentOff() else {
                throw EngineError(
                    "Attaching the clipboard is unavailable while notes_add_attachment is switched off."
                )
            }
            let file = try await read()
            var name = file.name
            if case .string(let given) = arguments["filename"], !given.isEmpty { name = given }
            return try await attach([
                "id": .string(id),
                "base64": .string(file.data.base64EncodedString()),
                "filename": .string(name),
            ])
        }
    }
}

/// A file or image taken from the clipboard.
struct ClipboardFile: Equatable, Sendable {
    static let maximumBytes = 25 * 1024 * 1024

    var name: String
    var data: Data

    /// The one file on the pasteboard, or its PDF or image.
    ///
    /// A copied file comes first, because Finder also puts the file's icon on the pasteboard.
    static func read(from pasteboard: NSPasteboard) throws -> ClipboardFile {
        let urls =
            pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL] ?? []
        if urls.count > 1 { throw EngineError("The clipboard holds several files. Ask the person to copy one.") }
        if let url = urls.first {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else {
                throw EngineError("iMCP+ can't read the item on the clipboard as a file.")
            }
            guard (values?.fileSize ?? 0) <= maximumBytes else { throw tooLarge }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
            return try checked(name: url.lastPathComponent, data: data)
        }
        let types: [(NSPasteboard.PasteboardType, String)] = [
            (.pdf, "pdf"),
            (.png, "png"),
            (NSPasteboard.PasteboardType("public.jpeg"), "jpg"),
            (NSPasteboard.PasteboardType("public.heic"), "heic"),
            (NSPasteboard.PasteboardType("com.compuserve.gif"), "gif"),
        ]
        for (type, suffix) in types {
            if let data = pasteboard.data(forType: type) {
                return try checked(name: "Clipboard.\(suffix)", data: data)
            }
        }
        // Screenshots and copied pictures may offer only TIFF, which is large, so keep them as PNG.
        if let tiff = pasteboard.data(forType: .tiff) {
            guard tiff.count <= maximumBytes * 4 else { throw tooLarge }
            if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                return try checked(name: "Clipboard.png", data: png)
            }
        }
        throw EngineError("The clipboard holds no file, image, or PDF.")
    }

    private static var tooLarge: EngineError {
        EngineError("An attachment can have at most \(maximumBytes / 1024 / 1024) MB.")
    }

    private static func checked(name: String, data: Data) throws -> ClipboardFile {
        guard !data.isEmpty else { throw EngineError("The item on the clipboard is empty.") }
        guard data.count <= maximumBytes else { throw tooLarge }
        return ClipboardFile(name: name, data: data)
    }
}
