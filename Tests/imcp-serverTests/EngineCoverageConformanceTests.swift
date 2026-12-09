import Foundation
import MCP
import XCTest

/// Coverage conformance for the engines#10 native rebuild (oliverames/imcp-engines#10):
/// the assembled Notes and Mail manifests in `engines/dist` must not drift from the
/// native tools that replace them. Each test reads `dist/<engine>/engine.json` at test
/// time, so an engines change that adds, renames, covers, or retires a tool fails here
/// until the pins below are updated in the same breath.
///
/// Manifests come from `IMCP_ENGINES_DIR`, the variable `Scripts/build-helper.sh`
/// already honours for the same directory. Without it, a sibling `engines/dist` is
/// looked for walking up from this file (the main checkout sits beside `../engines`);
/// with neither, the tests skip, as the suite does for other absent local resources.
/// The sibling fallback is the path that runs today: a shell `IMCP_ENGINES_DIR` does
/// not reach the test runner under `xcodebuild test` (verified by pointing it at a
/// mutated copy, which the tests ignored), while the environment variable still
/// applies wherever a runner does pass it through.
final class EngineCoverageConformanceTests: XCTestCase {
    // MARK: - Pins

    /// Engine tools with no `covered` or `retired` entry yet, keyed by engine id.
    /// Each value names the blocker. An entry leaves this list only when the manifest
    /// covers or retires it, and a new uncovered tool fails the classification test
    /// until it is pinned here with its blocker.
    private let remainingBlockersByEngine: [String: [String: String]] = [
        "notes": [
            // The read-only variant of `notes_run`. The escape-hatch audit (engines#10,
            // wave 2) left read/run commands with no native equivalent: drawing and
            // paper `--svg` decode, `sync-nudge`/`sync-push`, export `--template`
            // rendering, live speech transcription, `--unguarded` variants, and
            // folderless locked drafts.
            "notes_read_command":
                "escape hatch; read commands with no native equivalent remain (drawing/paper --svg, sync-nudge/sync-push, export --template rendering, live transcription, --unguarded variants, folderless locked drafts)",
            // The general escape hatch. Dropped last, when every read/run command has a
            // native tool or a recorded decision (engines#10).
            "notes_run": "escape hatch, dropped last; read/run commands with no native equivalent remain",
        ],
        "mail": [
            // The Envelope index records no account name, type, or special-mailbox
            // settings, so the native list (derived from mailboxes) cannot match the
            // engine's accounts.
            "mail_accounts":
                "Envelope index has no account name/type/roles for exact parity with the engine account rows",
            // A native body reader exists (`mail_messages_body`); the engine body
            // result and guards have not been claimed under the coverage bar.
            "mail_body": "native mail_messages_body exists but carries no covered entry; engine body parity unverified",
            // What no other Mail tool does: build/drop the body index, show a message
            // in Mail, permissions, template delete. Tier E drops it last.
            "mail_cli": "command-line escape hatch (index/open/permissions/template delete), dropped last",
            // The native drafts view is a mailbox-role heuristic, not the engine's
            // drafts listing.
            "mail_drafts": "native drafts view is a mailbox-role heuristic; exact engine parity pending",
            // A native headers reader exists (`mail_messages_headers`); no covered
            // entry claims it yet.
            "mail_headers":
                "native mail_messages_headers exists but carries no covered entry; engine header parity unverified",
            // The native inbox view is a mailbox-role heuristic (Tier A), not the
            // engine's inbox listing.
            "mail_inbox": "native inbox view is a mailbox-role heuristic; exact engine parity pending",
            // No covered entry maps the engine's message-info result onto a native tool.
            "mail_info": "no covered entry yet; engine message-info shape unverified against native reads",
            // A native links reader exists (`mail_messages_links`); no covered entry
            // claims it yet.
            "mail_links":
                "native mail_messages_links exists but carries no covered entry; engine link parity unverified",
            // A native mailbox list exists (`mail_mailboxes_list`); the engine rows
            // (roles and counts) are not claimed under the coverage bar.
            "mail_mailboxes":
                "native mail_mailboxes_list exists but carries no covered entry; engine mailbox parity unverified",
            // The native Tier D toggle shares this name but the manifest carries no
            // covered entry for it yet (see the name-collision pin below).
            "mail_rule_set_enabled":
                "native toggle exists under the same name; engines manifest claim pending, also pinned as a name collision",
            // The escape hatch, dropped last after `mail_cli` (Tier E).
            "mail_run": "escape hatch, dropped last",
            // The native search views map recent/unread exactly and inbox/drafts by
            // heuristic; the engine's fields and facets are not mapped.
            "mail_search": "engine search fields/facets unmapped; native views are exact only for recent/unread",
            // A native message reader exists (`mail_messages_read`); the engine show
            // shape has not been claimed under the coverage bar.
            "mail_show": "native mail_messages_read exists but carries no covered entry; engine show parity unverified",
        ],
    ]

    /// Covered tool names that are not in the offered list (former names, `needsApp`,
    /// variants, command line), pinned exactly so a new one fails loudly.
    /// `notes_show`: the payload catalog now offers that tool as `notes_read_blocks`
    /// (`formerNames` maps `notesctl_show` to it), yet the manifest still carries a
    /// covered entry for the old name, by the same native tool (`notes_read`) as
    /// `notes_read_blocks`. Remove this pin when engines drops the stale entry; the
    /// exact-equality check below fails until then.
    private let legacyCoveredAliasesByEngine: [String: Set<String>] = [
        "notes": ["notes_show"],
        "mail": [],
    ]

    /// Native tool names that equal an offered engine tool name without that engine
    /// tool being covered by the native tool, pinned exactly so a new collision fails
    /// loudly. `mail_rule_set_enabled`: the native Tier D rule toggle was given the
    /// engine tool's name, but the manifest has no covered entry for it yet. Remove
    /// this pin when engines covers it (the expected fix); the exact-equality check
    /// below fails until then.
    private let pinnedNameCollisionsByEngine: [String: Set<String>] = [
        "notes": [],
        "mail": ["mail_rule_set_enabled"],
    ]

    // MARK: - Manifest loading

    /// The assembled engine descriptions, from `IMCP_ENGINES_DIR` or a sibling `engines/dist`.
    private func specs() throws -> [EngineSpec] {
        let environment = ProcessInfo.processInfo.environment
        let explicit = (environment["IMCP_ENGINES_DIR"] ?? "").isEmpty == false
        let directory: URL
        if let dir = environment["IMCP_ENGINES_DIR"], !dir.isEmpty {
            directory = URL(fileURLWithPath: dir)
        } else {
            var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            var found: URL?
            for _ in 0 ..< 5 {
                dir = dir.deletingLastPathComponent()
                let candidate = dir.appendingPathComponent("engines/dist", isDirectory: true)
                if FileManager.default.fileExists(
                    atPath: candidate.appendingPathComponent("notes/engine.json").path
                ) {
                    found = candidate
                    break
                }
            }
            guard let found else {
                throw XCTSkip(
                    "IMCP_ENGINES_DIR is not set and no sibling engines/dist was found walking up from this file"
                )
            }
            directory = found
        }
        return try ["notes", "mail"].map { id in
            let url = directory.appendingPathComponent("\(id)/engine.json")
            guard FileManager.default.fileExists(atPath: url.path) else {
                if explicit {
                    XCTFail("IMCP_ENGINES_DIR (\(directory.path)) has no \(id)/engine.json at \(url.path)")
                }
                throw XCTSkip("no assembled \(id) engine manifest at \(url.path)")
            }
            let spec = try JSONDecoder().decode(EngineSpec.self, from: Data(contentsOf: url))
            XCTAssertEqual(spec.id, id, url.path)
            return spec
        }
    }

    /// The engine tool names iMCP offers, as `EngineTests` computes them for the
    /// Reminders fixture: the current names behind `formerNames`, the `needsApp`
    /// keys, each variant's public names, and the command-line names.
    private func offeredNames(in spec: EngineSpec) -> Set<String> {
        var names = Set((spec.formerNames ?? [:]).values)
        names.formUnion((spec.needsApp ?? [:]).keys)
        for variant in spec.variants ?? [] {
            for tool in variant.tools {
                names.insert(tool.publicName ?? spec.publicName(tool.name))
            }
        }
        if let commandLine = spec.commandLine { names.insert(commandLine.name) }
        if let readOnly = spec.readOnlyCommandLine { names.insert(readOnly.name) }
        return names
    }

    // MARK: - Native tools

    /// A scripting runner that sends nothing anywhere; the tests only read definitions.
    private struct InertMailScriptRunner: MailScriptRunning {
        func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
            throw EngineError("inert test runner")
        }
    }

    /// The native tools each service defines, private Notes tools included.
    /// Definitions only: whether a private tool answers while its setting is off is
    /// gated in the tool itself and covered by `NotesPrivateTests`.
    /// In the test bundle the engine catalog is bundled empty, so a service's tools
    /// are its native ones, as `MailTests` already reads them.
    private func nativeTools() -> [String: [Tool]] {
        [
            EngineCatalog.notesEngine: NotesService().tools,
            EngineCatalog.mailEngine: MailService(
                mailDirectoryURL: FileManager.default.temporaryDirectory,
                scriptRunner: InertMailScriptRunner()
            ).tools,
        ]
    }

    /// Tools by name for one service, failing on a duplicate definition.
    private func nativeToolsByName(_ tools: [Tool], engine: String) -> [String: Tool] {
        var byName: [String: Tool] = [:]
        for tool in tools {
            if byName[tool.name] != nil {
                XCTFail("\(engine) service defines \(tool.name) twice")
            } else {
                byName[tool.name] = tool
            }
        }
        return byName
    }

    // MARK: - Covered entries name real engine and native tools

    func testEveryCoveredEntryNamesARealEngineToolAndRealNativeTools() throws {
        let allSpecs = try specs()
        let native = nativeTools()
        var problems: [String] = []
        for spec in allSpecs {
            let covered = spec.covered ?? []
            let retired = Set((spec.retired ?? []).map(\.tool))
            let offered = offeredNames(in: spec)
            let nativeNames = Set((native[spec.id] ?? []).map(\.name))
            let legacy = legacyCoveredAliasesByEngine[spec.id] ?? []

            var seen: Set<String> = []
            for entry in covered {
                if !seen.insert(entry.tool).inserted {
                    problems.append("\(spec.id): covered lists \(entry.tool) twice")
                }
                if !entry.tool.hasPrefix(spec.prefix) {
                    problems.append("\(spec.id): covered tool \(entry.tool) lacks the \(spec.prefix) prefix")
                }
                if !offered.contains(entry.tool), !legacy.contains(entry.tool) {
                    problems.append(
                        "\(spec.id): covered tool \(entry.tool) is not an offered engine tool "
                            + "(former names, needsApp, variants, command line)"
                    )
                }
                if entry.by.isEmpty {
                    problems.append("\(spec.id): covered tool \(entry.tool) has an empty by list")
                }
                if Set(entry.by).count != entry.by.count {
                    problems.append("\(spec.id): covered tool \(entry.tool) repeats a tool in its by list")
                }
                for tool in entry.by where !nativeNames.contains(tool) {
                    problems.append("\(spec.id): \(entry.tool) is covered by \(tool), which the service does not offer")
                }
                if retired.contains(entry.tool) {
                    problems.append("\(spec.id): \(entry.tool) is both covered and retired")
                }
            }
            let outsideOffered = Set(covered.map(\.tool)).subtracting(offered)
            if outsideOffered != legacy {
                problems.append(
                    "\(spec.id): covered tools outside the offered list are \(outsideOffered.sorted()), "
                        + "pinned as \(legacy.sorted())"
                )
            }
            if Set((spec.retired ?? []).map(\.tool)).count != (spec.retired ?? []).count {
                problems.append("\(spec.id): retired lists a tool twice")
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    // MARK: - The whole engine surface is classified exactly once

    func testEveryEngineToolIsCoveredRetiredOrPinnedRemaining() throws {
        var problems: [String] = []
        for spec in try specs() {
            let covered = Set((spec.covered ?? []).map(\.tool))
            let retired = Set((spec.retired ?? []).map(\.tool))
            // The offered names, plus any covered or retired name the offered lists
            // have already dropped, so a stale entry still has to be classified.
            let surface = offeredNames(in: spec).union(covered).union(retired)
            let remaining = surface.subtracting(covered).subtracting(retired)
            let pinned = remainingBlockersByEngine[spec.id] ?? [:]
            if !covered.isDisjoint(with: retired) {
                problems.append(
                    "\(spec.id): \(covered.intersection(retired).sorted()) are both covered and retired"
                )
            }
            if remaining != Set(pinned.keys) {
                let unpinned = remaining.subtracting(pinned.keys).sorted()
                let stale = Set(pinned.keys).subtracting(remaining).sorted()
                problems.append(
                    "\(spec.id): unclassified engine tools \(unpinned); "
                        + "pinned remaining tools no longer remaining \(stale) "
                        + "(blockers on file: \(pinned.keys.sorted()). "
                        + "Cover or retire the tool in engines, or pin it here with its blocker.)"
                )
            }
            for (tool, blocker) in pinned where blocker.isEmpty {
                problems.append("\(spec.id): pinned remaining tool \(tool) names no blocker")
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    // MARK: - Schema sanity for the native tools that cover

    func testEveryCoveringNativeToolHasAClosedObjectSchema() throws {
        let native = nativeTools()
        var problems: [String] = []
        for spec in try specs() {
            let byName = nativeToolsByName(native[spec.id] ?? [], engine: spec.id)
            let referenced = Set((spec.covered ?? []).flatMap(\.by))
            for name in referenced.sorted() {
                guard let tool = byName[name] else {
                    // Reported by the covered-entry test; don't pile on here.
                    continue
                }
                guard let schema = (try? Value(tool.inputSchema))?.objectValue else {
                    problems.append("\(name): input schema is not an object")
                    continue
                }
                if schema["type"]?.stringValue != "object" {
                    problems.append(
                        "\(name): input schema root type is \(schema["type"] ?? .null), not object (iMCP#14)"
                    )
                }
                if schema["additionalProperties"]?.boolValue != false {
                    problems.append("\(name): input schema does not close additionalProperties")
                }
                let required = schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
                if let requiredValue = schema["required"], requiredValue.arrayValue == nil {
                    problems.append("\(name): input schema required is not a list of strings")
                }
                let properties: Set<String> =
                    Set(schema["properties"]?.objectValue?.keys ?? Dictionary<String, Value>().keys)
                let undeclared = Set(required).subtracting(properties).sorted()
                if !undeclared.isEmpty {
                    problems.append(
                        "\(name): required \(undeclared) not among declared properties \(properties.sorted())"
                    )
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    // MARK: - No silent name collisions with uncovered engine tools

    func testNoNativeToolNameEqualsAnUncoveredEngineToolName() throws {
        let native = nativeTools()
        var problems: [String] = []
        for spec in try specs() {
            let coveredBy: [String: [String]] = Dictionary(
                (spec.covered ?? []).map { ($0.tool, $0.by) },
                uniquingKeysWith: { first, _ in first }
            )
            let nativeNames = Set((native[spec.id] ?? []).map(\.name))
            // A same-name tool is allowed only when the engine tool is covered by
            // that very native tool (the mail_draft_create pattern from Tier D).
            let offenders = nativeNames.intersection(offeredNames(in: spec)).filter { name in
                coveredBy[name]?.contains(name) != true
            }
            let pinned = pinnedNameCollisionsByEngine[spec.id] ?? []
            if offenders != pinned {
                problems.append(
                    "\(spec.id): native names colliding with uncovered engine tools are "
                        + "\(offenders.sorted()), pinned as \(pinned.sorted()). "
                        + "Rename the native tool, or cover the engine tool by it in engines and drop the pin."
                )
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }
}
