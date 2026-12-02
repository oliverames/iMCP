import AppKit
import Foundation
import MCP
import OSLog

private let log = Logger.service("shortcuts")

// Creating a shortcut. There is no public way to add one to the Shortcuts library without the person,
// so iMCP builds the shortcut file, signs it with `/usr/bin/shortcuts sign`, and opens it in Shortcuts.
// Shortcuts then shows its own "Add Shortcut" sheet, and nothing is added until the person confirms it.
// iMCP never writes Shortcuts' database.
//
// This file holds the logic that needs neither the Shortcuts app nor the signing tool,
// so that tests can cover it: checking a request, building the shortcut's property list,
// and the steps of the import around two replaceable calls.

/// A request that the shortcut tools refuse, and the reason.
enum ShortcutsCreateError: LocalizedError, CustomStringConvertible, Equatable {
    case invalid(String)
    case signingFailed(String)
    case couldNotOpen(String)

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .invalid(let message):
            return "Invalid argument: \(message)"
        case .signingFailed(let message):
            return "Signing the shortcut failed: \(message)"
        case .couldNotOpen(let message):
            return "Shortcuts could not open the shortcut: \(message)"
        }
    }
}

/// One step of a shortcut: an action's identifier and its parameters, as Shortcuts stores them.
struct ShortcutAction: Equatable {
    var identifier: String
    var parameters: [String: Value]
}

enum ShortcutsCreate {
    static let toolName = "shortcuts_create"
    static let maximumActions = 100
    static let maximumNameLength = 100
    /// How deeply a parameter value can nest.
    static let maximumDepth = 8

    /// The colors that Shortcuts offers for a shortcut's icon, as the numbers its files store.
    static let colors: [String: Int64] = [
        "red": 4_282_601_983,
        "dark orange": 4_251_333_119,
        "orange": 4_271_458_815,
        "yellow": 4_274_264_319,
        "green": 4_292_093_695,
        "teal": 431_817_727,
        "light blue": 1_440_408_063,
        "blue": 463_140_863,
        "dark blue": 946_986_751,
        "violet": 2_071_128_575,
        "purple": 3_679_049_983,
        "pink": 3_980_825_855,
        "taupe": 255,
        "gray": 3_031_607_807,
    ]

    // MARK: - Checking a request

    /// Checks the name: one to ``maximumNameLength`` characters, no line breaks or other control characters.
    static func validatedName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ShortcutsCreateError.invalid("name can't be empty") }
        guard name.count <= maximumNameLength else {
            throw ShortcutsCreateError.invalid("name can have at most \(maximumNameLength) characters")
        }
        guard !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw ShortcutsCreateError.invalid("name can't contain control characters or line breaks")
        }
        return name
    }

    /// Checks an optional color name, such as "blue" or "dark orange", and returns the number Shortcuts stores.
    static func validatedColor(_ color: String?) throws -> Int64? {
        guard let color else { return nil }
        let key = color.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let number = colors[key] else {
            throw ShortcutsCreateError.invalid("color must be one of: \(colors.keys.sorted().joined(separator: ", "))")
        }
        return number
    }

    /// Checks an optional glyph number. Shortcuts files store the icon as a number.
    static func validatedGlyph(_ glyph: Int?) throws -> Int? {
        guard let glyph else { return nil }
        guard (0 ... 65_535).contains(glyph) else {
            throw ShortcutsCreateError.invalid("glyph must be a whole number from 0 to 65535")
        }
        return glyph
    }

    /// An action identifier is a reverse-DNS name such as `is.workflow.actions.gettext`.
    static func isValidIdentifier(_ identifier: String) -> Bool {
        identifier.range(
            of: #"^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z0-9_-]+)+$"#,
            options: .regularExpression
        ) != nil && identifier.count <= 200
    }

    /// Checks the list of actions: one to ``maximumActions`` objects with an `identifier`
    /// and optional `parameters`, whose values are text, numbers, true or false, lists, or objects.
    static func validatedActions(from value: Value?) throws -> [ShortcutAction] {
        guard let value, !value.isNull else { throw ShortcutsCreateError.invalid("actions is required") }
        guard let items = value.arrayValue else {
            throw ShortcutsCreateError.invalid("actions must be an array of objects with an identifier")
        }
        guard !items.isEmpty else { throw ShortcutsCreateError.invalid("actions can't be empty") }
        guard items.count <= maximumActions else {
            throw ShortcutsCreateError.invalid("actions can have at most \(maximumActions) steps")
        }
        return try items.enumerated().map { index, item in
            let position = "actions[\(index)]"
            guard let object = item.objectValue else {
                throw ShortcutsCreateError.invalid("\(position) must be an object with an identifier")
            }
            guard let identifier = object["identifier"]?.stringValue, isValidIdentifier(identifier) else {
                throw ShortcutsCreateError.invalid(
                    "\(position).identifier must be an action identifier such as is.workflow.actions.gettext"
                )
            }
            var parameters: [String: Value] = [:]
            if let raw = object["parameters"], !raw.isNull {
                guard let given = raw.objectValue else {
                    throw ShortcutsCreateError.invalid("\(position).parameters must be an object")
                }
                for (key, parameter) in given {
                    try checkParameter(parameter, path: "\(position).parameters.\(key)", depth: 1)
                }
                parameters = given
            }
            return ShortcutAction(identifier: identifier, parameters: parameters)
        }
    }

    private static func checkParameter(_ value: Value, path: String, depth: Int) throws {
        guard depth <= maximumDepth else {
            throw ShortcutsCreateError.invalid("\(path) nests more than \(maximumDepth) levels deep")
        }
        switch value {
        case .null:
            throw ShortcutsCreateError.invalid("\(path) can't be null; leave the parameter out")
        case .data:
            throw ShortcutsCreateError.invalid("\(path) can't be binary data")
        case .array(let items):
            for (index, item) in items.enumerated() {
                try checkParameter(item, path: "\(path)[\(index)]", depth: depth + 1)
            }
        case .object(let object):
            for (key, item) in object {
                try checkParameter(item, path: "\(path).\(key)", depth: depth + 1)
            }
        default:
            break
        }
    }

    // MARK: - Building the file

    /// The shortcut's property list, as Shortcuts reads a `.shortcut` file before it is signed.
    static func workflow(actions: [ShortcutAction], color: Int64?, glyph: Int?) -> [String: Any] {
        var icon: [String: Any] = [:]
        if let color { icon["WFWorkflowIconStartColor"] = color }
        if let glyph { icon["WFWorkflowIconGlyphNumber"] = glyph }
        return [
            // Shortcuts expects the client version as text and the minimum version as a number.
            "WFWorkflowClientVersion": "1200",
            "WFWorkflowMinimumClientVersion": 900,
            "WFWorkflowMinimumClientVersionString": "900",
            "WFWorkflowIcon": icon,
            "WFWorkflowImportQuestions": [Any](),
            "WFWorkflowInputContentItemClasses": [Any](),
            "WFWorkflowTypes": [Any](),
            "WFWorkflowActions": actions.map { action in
                [
                    "WFWorkflowActionIdentifier": action.identifier,
                    "WFWorkflowActionParameters": action.parameters.mapValues(plistObject),
                ] as [String: Any]
            },
        ]
    }

    /// The property-list form of a value. Whole numbers stay whole.
    static func plistObject(_ value: Value) -> Any {
        switch value {
        case .null: return ""
        case .bool(let flag): return flag
        case .int(let number): return number
        case .double(let number): return number
        case .string(let text): return text
        case .data(_, let data): return data
        case .array(let items): return items.map(plistObject)
        case .object(let object): return object.mapValues(plistObject)
        }
    }

    /// The binary property list that `shortcuts sign` reads.
    static func serialized(_ workflow: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: workflow, format: .binary, options: 0)
    }

    /// The name as a file name. Shortcuts names the imported shortcut after the file,
    /// so only the characters that a file name can't hold are changed.
    static func fileName(for name: String) -> String {
        let cleaned = String(name.map { "/:".contains($0) ? "-" : $0 })
        return cleaned.hasPrefix(".") ? "_" + cleaned.dropFirst() : cleaned
    }
}

/// The two calls that the import needs from macOS, which tests replace.
protocol ShortcutsImportSteps: Sendable {
    /// Signs the file at `input` so that anyone can import it, and writes the result to `output`.
    func sign(input: URL, output: URL) async throws
    /// Opens the signed file in the Shortcuts app, which shows its "Add Shortcut" sheet.
    func open(_ signedFile: URL) async throws
}

/// Builds, signs, and opens a shortcut, then reports that the person has to confirm it.
struct ShortcutsImporter: Sendable {
    var steps: any ShortcutsImportSteps
    /// The folder that holds the files, one folder for each shortcut so that its file has its own name.
    var directory: URL
    /// How long a signed file stays before the next import removes it.
    var keepFor: TimeInterval = 3600

    func importShortcut(name: String, actions: [ShortcutAction], color: Int64?, glyph: Int?) async throws -> Value {
        let fileManager = FileManager.default
        removeOldFiles()

        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        // `shortcuts sign` accepts only a file whose name ends in .shortcut.
        let unsigned = folder.appendingPathComponent("unsigned.shortcut")
        let signed = folder.appendingPathComponent(ShortcutsCreate.fileName(for: name) + ".shortcut")

        let data = try ShortcutsCreate.serialized(
            ShortcutsCreate.workflow(actions: actions, color: color, glyph: glyph)
        )
        try data.write(to: unsigned, options: .atomic)
        defer { try? fileManager.removeItem(at: unsigned) }

        do {
            try await steps.sign(input: unsigned, output: signed)
        } catch {
            try? fileManager.removeItem(at: folder)
            throw error
        }
        do {
            try await steps.open(signed)
        } catch {
            try? fileManager.removeItem(at: folder)
            throw error
        }

        log.info("Opened shortcut for import with \(actions.count) actions")
        return .object([
            "status": .string("awaiting_confirmation"),
            "name": .string(name),
            "actionCount": .int(actions.count),
            "message": .string(
                "Shortcuts is showing its Add Shortcut sheet. The shortcut is not in the library until the person clicks Add Shortcut there."
            ),
        ])
    }

    /// Removes the folders of earlier imports that are older than ``keepFor``.
    private func removeOldFiles() {
        let fileManager = FileManager.default
        guard
            let items = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey]
            )
        else { return }
        for item in items {
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, Date().timeIntervalSince(modified) > keepFor {
                try? fileManager.removeItem(at: item)
            }
        }
    }
}

/// The real calls: `/usr/bin/shortcuts sign` and the Shortcuts app.
struct SystemShortcutsImportSteps: ShortcutsImportSteps {
    static let shortcutsPath = "/usr/bin/shortcuts"
    static let shortcutsBundleID = "com.apple.shortcuts"

    func sign(input: URL, output: URL) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.shortcutsPath)
        process.arguments = ["sign", "--mode", "anyone", "--input", input.path, "--output", output.path]
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = FileHandle.nullDevice
        let errorHandle = errorPipe.fileHandleForReading
        defer { errorHandle.closeFile() }

        do {
            try process.run()
        } catch {
            throw ShortcutsCreateError.signingFailed(error.localizedDescription)
        }
        // Reading to the end waits for the tool to close its output, which it does when it exits.
        let errorData = (try? errorHandle.readToEnd()) ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: output.path) else {
            let message = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ShortcutsCreateError.signingFailed(
                message?.isEmpty == false ? message! : "exit status \(process.terminationStatus)"
            )
        }
    }

    func open(_ signedFile: URL) async throws {
        guard
            let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.shortcutsBundleID)
        else {
            throw ShortcutsCreateError.couldNotOpen("the Shortcuts app was not found")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            try await NSWorkspace.shared.open([signedFile], withApplicationAt: app, configuration: configuration)
        } catch {
            throw ShortcutsCreateError.couldNotOpen(error.localizedDescription)
        }
    }
}

/// Reading what `shortcuts list` prints.
enum ShortcutsListParsing {
    /// Splits lines such as `Favorites (1FE3CB9E-0EB9-4FF9-B783-F76312C35386)` into a name and an identifier.
    /// A line without a trailing identifier keeps the whole line as its name.
    static func entries(from output: String) -> [(name: String, identifier: String?)] {
        output.split(separator: "\n").compactMap { line in
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            if let range = text.range(
                of: #" \(([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\)$"#,
                options: .regularExpression
            ) {
                let identifier = text[range].dropFirst(2).dropLast()
                return (String(text[..<range.lowerBound]), String(identifier))
            }
            return (text, nil)
        }
    }
}
