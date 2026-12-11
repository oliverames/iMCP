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
/// A stamp-only dist (the zero-engine assembly: `build-stamp.json` alone) also skips
/// cleanly — there are no manifests left to conform — instead of failing on the
/// missing `engine.json` files an explicit `IMCP_ENGINES_DIR` would otherwise report.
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
        // Notes is fully covered: the escape hatches retired last, once sync-push
        // `--verify-folder` (`notes_sync_push`), templated export
        // (`notes_export_to_downloads` from database records), sync-status alignment
        // (`notes_stats`), tombstoned trash rows (`notes_fetch`), and the paragraph-link
        // health check (`notes_paragraph_link_status`) landed, apart from the drops the
        // engines manifest records (presentation flags, write `--timeout`,
        // `reveal --separately`, compose `--require-non-system-paper`).
        "notes": [:],
        // Mail is fully covered: mailboxes parity and the misc run-command reads
        // landed last, and the escape hatches retired with them (Tier E).
        "mail": [:],
    ]

    /// Covered tool names that are not in the offered list (former names, `needsApp`,
    /// variants, command line), pinned exactly so a new one fails loudly. The stale
    /// `notes_show` entry was dropped from the manifest (the catalog offers that tool
    /// as `notes_read_blocks`), so no legacy aliases remain.
    private let legacyCoveredAliasesByEngine: [String: Set<String>] = [
        "notes": [],
        "mail": [],
    ]

    /// Native tool names that equal an offered engine tool name without that engine
    /// tool being covered by the native tool, pinned exactly so a new collision fails
    /// loudly. `mail_rule_set_enabled` is covered by the same-named native toggle in
    /// the manifest, so it is no longer a bare collision.
    private let pinnedNameCollisionsByEngine: [String: Set<String>] = [
        "notes": [],
        "mail": [],
    ]

    // MARK: - Manifest loading

    /// Where the assembled manifests live: `IMCP_ENGINES_DIR`, or a sibling
    /// `engines/dist` found walking up from this file. `explicit` says whether the
    /// environment variable named the directory, so a missing manifest there fails
    /// instead of skipping.
    private func manifestDirectory() throws -> (directory: URL, explicit: Bool) {
        let environment = ProcessInfo.processInfo.environment
        let explicit = (environment["IMCP_ENGINES_DIR"] ?? "").isEmpty == false
        if let dir = environment["IMCP_ENGINES_DIR"], !dir.isEmpty {
            return (URL(fileURLWithPath: dir), explicit)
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
            return (found, explicit)
        }
    }

    /// The manifest's `formerNames` map (former offered name to offered name), decoded here
    /// rather than by `EngineSpec`: iMCP no longer carries former names in its engine model,
    /// but the payload catalogs these tests read still key their tools by them.
    private struct FormerNamesPeek: Decodable {
        var formerNames: [String: String]?
    }

    /// The assembled engine descriptions, each with its manifest's `formerNames`, from
    /// `IMCP_ENGINES_DIR` or a sibling `engines/dist`.
    private func specs() throws -> [(spec: EngineSpec, formerNames: [String: String])] {
        let (directory, explicit) = try manifestDirectory()
        // Stamp-only dist: the assembly carries no engines, so there is nothing to conform.
        // Only an explicit directory can be stamp-only here (the sibling search above
        // requires a notes manifest), and it skips instead of failing on the absent files.
        let stamp = directory.appendingPathComponent("build-stamp.json")
        let anyManifest = ["notes", "mail"].contains {
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("\($0)/engine.json").path
            )
        }
        if FileManager.default.fileExists(atPath: stamp.path), !anyManifest {
            throw XCTSkip(
                "stamp-only engines dist at \(directory.path): no assembled engine manifests to conform"
            )
        }
        return try ["notes", "mail"].map { id in
            let url = directory.appendingPathComponent("\(id)/engine.json")
            guard FileManager.default.fileExists(atPath: url.path) else {
                if explicit {
                    XCTFail("IMCP_ENGINES_DIR (\(directory.path)) has no \(id)/engine.json at \(url.path)")
                }
                throw XCTSkip("no assembled \(id) engine manifest at \(url.path)")
            }
            let data = try Data(contentsOf: url)
            let spec = try JSONDecoder().decode(EngineSpec.self, from: data)
            XCTAssertEqual(spec.id, id, url.path)
            let formerNames = try? JSONDecoder().decode(FormerNamesPeek.self, from: data)
            return (spec, formerNames?.formerNames ?? [:])
        }
    }

    /// The engine tool names iMCP offers, as `EngineTests` computes them for the
    /// Reminders fixture: the current names behind `formerNames`, the `needsApp`
    /// keys, each variant's public names, and the command-line names.
    private func offeredNames(in spec: EngineSpec, formerNames: [String: String]) -> Set<String> {
        var names = Set(formerNames.values)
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
        for (spec, formerNames) in allSpecs {
            let covered = spec.covered ?? []
            let retired = Set((spec.retired ?? []).map(\.tool))
            let offered = offeredNames(in: spec, formerNames: formerNames)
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
        for (spec, formerNames) in try specs() {
            let covered = Set((spec.covered ?? []).map(\.tool))
            let retired = Set((spec.retired ?? []).map(\.tool))
            // The offered names, plus any covered or retired name the offered lists
            // have already dropped, so a stale entry still has to be classified.
            let surface = offeredNames(in: spec, formerNames: formerNames).union(covered).union(retired)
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
        for (spec, _) in try specs() {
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
        for (spec, formerNames) in try specs() {
            let coveredBy: [String: [String]] = Dictionary(
                (spec.covered ?? []).map { ($0.tool, $0.by) },
                uniquingKeysWith: { first, _ in first }
            )
            let nativeNames = Set((native[spec.id] ?? []).map(\.name))
            // A same-name tool is allowed only when the engine tool is covered by
            // that very native tool (the mail_draft_create pattern from Tier D).
            let offenders = nativeNames.intersection(offeredNames(in: spec, formerNames: formerNames)).filter { name in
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

    // MARK: - Argument parity between covered engine tools and their native replacements

    /// One engine tool's argument names, from its catalog schema.
    private struct EngineArguments {
        var properties: Set<String> = []
        var required: Set<String> = []
    }

    /// The snake_case <-> camelCase equivalence the parity test accepts, and nothing
    /// more: lowercase the name and drop underscores, so `scan_limit`, `scanLimit`
    /// and `scanlimit` are one argument. Different words are not aliases here:
    /// `id` for the engine's `note_id`/`note_uuid` is a rename, pinned in
    /// `argumentParityAllowlist` below with its reason, so a native tool that drops
    /// or renames an argument fails this test until the pin is reviewed.
    private func normalizedArgumentName(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "_", with: "")
    }

    /// Engine arguments a covered tool's native replacements deliberately do not
    /// accept under their engine names, keyed by engine, then tool, then argument,
    /// with the reason. The parity test compares the computed missing set against
    /// this table exactly, both ways: a new missing argument fails, and a pin whose
    /// argument the natives now accept fails as stale. Reasons name the evidence:
    /// the native tool's own description, the coverage comments above, or WORKLOG.
    private let argumentParityAllowlist: [String: [String: [String: String]]] = [
        "notes": [
            // Renamed to the native tools' required `id` (UUID or x-coredata id).
            "notes_attachment_identifiers": ["note_id": "notes_attachments takes the note as required id"],
            "notes_transcribe": ["note_id": "notes_stored_transcript takes the note as required id"],
            "notes_read_blocks": ["note_id": "notes_read takes the note as required id"],
            "notes_move_reviewed": [
                "note_id": "notes_move takes the note as required id",
                "private": "native move has no private-path switch; its guarded path is the only move",
            ],
            "notes_add_tags": ["note_uuid": "notes_native_tags add takes the note as id"],
            "notes_remove_tags": ["note_uuid": "notes_native_tags remove takes the note as id"],
            "notes_pin_by_uuid": ["note_uuid": "notes_pin takes the note as id, pinned true"],
            "notes_unpin": ["note_uuid": "notes_pin takes the note as id, pinned false"],
            "notes_preview_trash": ["note_uuid": "notes_delete dryRun takes the note as id"],
            "notes_trash": ["note_uuid": "notes_delete takes the note as id"],
            "notes_preview_attach_file": ["note_uuid": "notes_add_attachment takes the note as id"],
            // Engine-only switches with no native spelling.
            "notes_import_markdown": [
                "private": "notes_create_markdown always uses the native importer, no scripting fallback"
            ],
            "notes_mkfolder": ["private": "notes_create_folder always creates through the private path"],
            "notes_attach_file": [
                "note_uuid": "notes_add_attachment takes the note as id",
                "revision_before": "direct tool previews with dryRun; no revision token arg (see its description)",
            ],
            "notes_checklist_add": [
                "note_uuid": "notes_checklist add takes the note as id",
                "checked": "native add appends unchecked items; done applies to set, not add",
            ],
            "notes_check": [
                "note_uuid": "notes_checklist set takes the note as id",
                "match":
                    "native set chooses by index or exact text; contains-match lived only in the workspace dispatcher",
            ],
            "notes_uncheck": [
                "note_uuid": "notes_checklist set takes the note as id",
                "match":
                    "native set chooses by index or exact text; contains-match lived only in the workspace dispatcher",
            ],
            // The operation is the choice between the two batch tools, and the
            // preview's notes are read back as ids/items by the natives.
            "notes_preview_batch": [
                "operation": "move vs trash is the choice between notes_batch_move and notes_batch_delete",
                "notes":
                    "native previews take ids (and expectedContentHashes), not {identifier, folderIdentifier} notes",
            ],
            "notes_apply_batch": [
                "operation": "move vs trash is the choice between notes_batch_move and notes_batch_delete"
            ],
            // Reveal splits by kind into dedicated tools, each naming its own target.
            "notes_reveal": [
                "identifier": "each by-tool names its target directly (id, folder, account, attachmentId)",
                "kind":
                    "kind is the choice between notes_show, notes_show_folder, notes_show_account, notes_show_attachment",
                "note_id": "notes_show_attachment takes id plus attachmentId",
                "separately": "separate-window flag recorded as dropped in the manifest pins above",
            ],
            // Review-tool arguments live inside notes_edit edits items, per its description.
            "notes_preview_delete_table_row": [
                "table_attachment": "inside notes_edit edits: delete_row takes table or attachment",
                "key": "inside notes_edit edits: delete_row takes key and value cells",
                "value": "inside notes_edit edits: delete_row takes key and value cells",
            ],
            "notes_apply_delete_table_row": [
                "table_attachment": "inside notes_edit edits: delete_row takes table or attachment",
                "key": "inside notes_edit edits: delete_row takes key and value cells",
                "value": "inside notes_edit edits: delete_row takes key and value cells",
            ],
            "notes_preview_prune_table": [
                "orphan_attachment": "inside notes_edit edits: prune_table takes orphan_attachment",
                "visible_table": "inside notes_edit edits: prune_table takes visible_table",
            ],
            "notes_apply_prune_table": [
                "orphan_attachment": "inside notes_edit edits: prune_table takes orphan_attachment",
                "visible_table": "inside notes_edit edits: prune_table takes visible_table",
            ],
            "notes_preview_drawing": [
                "svg": "inside notes_edit edits: insert_drawing takes svg text",
                "drawing": "inside notes_edit edits: insert_drawing takes a drawing object",
                "allow_svg_loss": "inside notes_edit edits: insert_drawing takes allow_svg_loss",
                "svg_analysis_digest": "inside notes_edit edits: insert_drawing takes svg_analysis_digest",
            ],
            "notes_apply_drawing": [
                "svg": "inside notes_edit edits: insert_drawing takes svg text",
                "drawing": "inside notes_edit edits: insert_drawing takes a drawing object",
                "allow_svg_loss": "inside notes_edit edits: insert_drawing takes allow_svg_loss",
                "svg_analysis_digest": "inside notes_edit edits: insert_drawing takes svg_analysis_digest",
            ],
            // The engine discriminated union splits into dedicated flat tools.
            "notes_preview_change": [
                "kind":
                    "change kind is the choice between notes_edit, notes_table, notes_link, notes_checklist, notes_native_tags, notes_pin",
                "change": "each dedicated tool takes its kind's fields flat, not a nested change object",
            ],
            "notes_apply_change": [
                "kind":
                    "change kind is the choice between notes_edit, notes_table, notes_link, notes_checklist, notes_native_tags, notes_pin",
                "change": "each dedicated tool takes its kind's fields flat, not a nested change object",
            ],
            // Free argv has no native equivalent; dedicated tools replace it.
            "notes_cli": [
                "args":
                    "free argv replaced by notes_delete_folder, notes_create_smart_folder, notes_delete_smart_folder"
            ],
            "notes_read_command": ["args": "argv escape hatch replaced by the dedicated read tools in its by list"],
            "notes_run": [
                "args": "argv escape hatch replaced by the dedicated tools in its by list",
                "stdin": "argv escape hatch replaced by the dedicated tools in its by list",
            ],
        ],
        "mail": [
            "mail_reply_draft": [
                "to": "Mail sets reply recipients; the native reply takes no added-To addresses"
            ],
            "mail_cli": ["args": "free argv replaced by mail_template_delete, mail_messages_open, mail_status"],
            "mail_run": ["args": "argv escape hatch replaced by the dedicated tools in its by list"],
        ],
    ]

    /// Schemas the catalog parser cannot see as ToolSpec blocks, pinned by hand:
    /// the assembled engine builds the review tools in review_tools.py's `pair()`
    /// helper and the plugin tools in plugin.py's `_descriptor` table, and the
    /// command-line tools' schemas are synthesized by EngineHost from the manifest
    /// command line (`{args}`, required). Property sets below are those builders'
    /// inputs (review_tools.py `pair` adds note_uuid + folder_identifier to both
    /// sides and revision_before to the apply side). A tripwire in the parity test
    /// checks each curated tool and property name still appears in its source file
    /// when that file is present, so deleting or renaming one in the engine fails
    /// here instead of passing silently. Limitation: the tripwire is textual, so a
    /// rename that keeps the old word in prose elsewhere in the file can pass it;
    /// native-side drift (an argument removed or renamed in a by-tool) still fails
    /// against this table exactly like a parsed catalog schema.
    private let curatedArgumentsByEngine: [String: [String: EngineArguments]] = [
        "notes": [
            "notes_preview_change": EngineArguments(
                properties: ["note_uuid", "folder_identifier", "kind", "change"],
                required: ["note_uuid", "folder_identifier", "kind", "change"]
            ),
            "notes_apply_change": EngineArguments(
                properties: ["note_uuid", "folder_identifier", "kind", "change", "revision_before"],
                required: ["note_uuid", "folder_identifier", "kind", "change", "revision_before"]
            ),
            "notes_preview_drawing": EngineArguments(
                properties: [
                    "note_uuid", "folder_identifier", "svg", "drawing", "allow_svg_loss", "svg_analysis_digest",
                ],
                required: ["note_uuid", "folder_identifier"]
            ),
            "notes_apply_drawing": EngineArguments(
                properties: [
                    "note_uuid", "folder_identifier", "svg", "drawing", "allow_svg_loss", "svg_analysis_digest",
                    "revision_before",
                ],
                required: ["note_uuid", "folder_identifier", "revision_before"]
            ),
            "notes_preview_delete_table_row": EngineArguments(
                properties: ["note_uuid", "folder_identifier", "table_attachment", "key", "value"],
                required: ["note_uuid", "folder_identifier", "table_attachment", "key", "value"]
            ),
            "notes_apply_delete_table_row": EngineArguments(
                properties: ["note_uuid", "folder_identifier", "table_attachment", "key", "value", "revision_before"],
                required: ["note_uuid", "folder_identifier", "table_attachment", "key", "value", "revision_before"]
            ),
            "notes_preview_prune_table": EngineArguments(
                properties: ["note_uuid", "folder_identifier", "orphan_attachment", "visible_table"],
                required: ["note_uuid", "folder_identifier", "orphan_attachment", "visible_table"]
            ),
            "notes_apply_prune_table": EngineArguments(
                properties: [
                    "note_uuid", "folder_identifier", "orphan_attachment", "visible_table", "revision_before",
                ],
                required: ["note_uuid", "folder_identifier", "orphan_attachment", "visible_table", "revision_before"]
            ),
            "notes_preview_attach_file": EngineArguments(
                properties: ["note_uuid", "folder_identifier", "mac_path", "data_base64", "filename", "uti"],
                required: ["note_uuid", "folder_identifier"]
            ),
            "notes_reveal": EngineArguments(
                properties: ["identifier", "kind", "note_id", "separately"],
                required: ["identifier"]
            ),
            "notes_fetch_image": EngineArguments(
                properties: ["note_uuid", "attachment_identifier", "max_dimension", "original", "page", "max_bytes"],
                required: ["note_uuid", "attachment_identifier"]
            ),
            "notes_workspace_query": EngineArguments(
                properties: [
                    "operation", "view", "folderId", "tag", "query", "day", "field", "sort", "limit", "cursor",
                    "identifier", "identifiers", "size",
                ],
                required: ["operation"]
            ),
            "notes_export_notes": EngineArguments(
                properties: ["identifiers", "folderId", "format"],
                required: ["format"]
            ),
            "notes_save_to_downloads": EngineArguments(
                properties: ["identifier"],
                required: ["identifier"]
            ),
            "notes_saved_searches": EngineArguments(),
            "notes_save_search": EngineArguments(
                properties: ["id", "name", "query"],
                required: ["name", "query"]
            ),
            "notes_delete_search": EngineArguments(
                properties: ["id"],
                required: ["id"]
            ),
            "notes_workspace_mutate": EngineArguments(
                properties: ["operationId", "tool", "arguments"],
                required: ["operationId", "tool", "arguments"]
            ),
            "notes_cli": EngineArguments(properties: ["args"], required: ["args"]),
            "notes_read_command": EngineArguments(properties: ["args"]),
        ],
        "mail": [
            "mail_cli": EngineArguments(properties: ["args"], required: ["args"])
        ],
    ]

    // MARK: Argument parity: catalog.py parsing

    /// Index just past the string literal starting at `start` (which must sit on a
    /// quote), handling escapes and triple-quoted strings. The catalogs' module
    /// docstrings are triple-quoted; everything else is a plain quoted string.
    private func skipPythonString(_ chars: [Character], _ start: Int) -> Int {
        let quote = chars[start]
        var i = start + 1
        if i + 1 < chars.count, chars[i] == quote, chars[i + 1] == quote {
            while i + 2 < chars.count {
                if chars[i] == quote, chars[i + 1] == quote, chars[i + 2] == quote { return i + 3 }
                if chars[i] == "\\" { i += 2 } else { i += 1 }
            }
            return chars.count
        }
        while i < chars.count {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == quote { return i + 1 }
            if chars[i] == "\n" { return i }
            i += 1
        }
        return i
    }

    /// The string literal at `start` (on a quote), as its raw contents and end.
    private func pythonString(_ chars: [Character], _ start: Int) -> (value: String, end: Int)? {
        guard start < chars.count, chars[start] == "\"" || chars[start] == "'" else { return nil }
        let end = skipPythonString(chars, start)
        let contentEnd = max(start + 1, end - 1)
        return (String(chars[(start + 1) ..< contentEnd]), end)
    }

    /// The first index at or after `start` where `needle` occurs as characters.
    private func pythonIndex(of needle: String, in chars: [Character], from start: Int = 0) -> Int? {
        let needleChars = Array(needle)
        guard !needleChars.isEmpty, chars.count >= needleChars.count else { return nil }
        var i = max(start, 0)
        while i + needleChars.count <= chars.count {
            if Array(chars[i ..< i + needleChars.count]) == needleChars { return i }
            i += 1
        }
        return nil
    }

    /// Index of the delimiter matching the opener at `open`, skipping strings.
    private func pythonMatchingClose(_ chars: [Character], _ open: Int) -> Int? {
        let pairs: [Character: Character] = ["(": ")", "{": "}", "[": "]"]
        guard let firstClose = pairs[chars[open]] else { return nil }
        var stack: [Character] = [firstClose]
        var i = open + 1
        while i < chars.count {
            let c = chars[i]
            if c == "\"" || c == "'" {
                i = skipPythonString(chars, i)
                continue
            }
            if let close = pairs[c] {
                stack.append(close)
            } else if c == stack.last {
                stack.removeLast()
                if stack.isEmpty { return i }
            }
            i += 1
        }
        return nil
    }

    /// The top-level keys and `**spread` names of the dict literal whose `{` is at
    /// `open`. Bounded to the catalogs' shape: keys are quoted strings at the
    /// dict's own depth followed by a colon; spreads name a shared dict defined
    /// elsewhere in the same file.
    private func pythonDictKeys(_ chars: [Character], openingAt open: Int) -> (keys: Set<String>, spreads: [String]) {
        guard let close = pythonMatchingClose(chars, open) else { return ([], []) }
        var keys: Set<String> = []
        var spreads: [String] = []
        var depth = 0
        var i = open + 1
        while i < close {
            let c = chars[i]
            if c == "\"" || c == "'" {
                if let (value, end) = pythonString(chars, i) {
                    if depth == 0 {
                        var j = end
                        while j < close, chars[j] == " " || chars[j] == "\t" { j += 1 }
                        if j < close, chars[j] == ":" { keys.insert(value) }
                    }
                    i = end
                    continue
                }
            }
            switch c {
            case "{", "[", "(":
                depth += 1
            case "}", "]", ")":
                depth -= 1
            case "*":
                if depth == 0, i + 1 < close, chars[i + 1] == "*" {
                    var j = i + 2
                    var name = ""
                    while j < close, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" {
                        name.append(chars[j])
                        j += 1
                    }
                    if !name.isEmpty { spreads.append(name) }
                    i = j
                    continue
                }
            default:
                break
            }
            i += 1
        }
        return (keys, spreads)
    }

    /// Every string literal inside the bracket at `open` (a required list).
    private func pythonStringList(_ chars: [Character], openingAt open: Int) -> Set<String> {
        guard let close = pythonMatchingClose(chars, open) else { return [] }
        var values: Set<String> = []
        var i = open + 1
        while i < close {
            if chars[i] == "\"" || chars[i] == "'" {
                if let (value, end) = pythonString(chars, i) {
                    values.insert(value)
                    i = end
                    continue
                }
            }
            i += 1
        }
        return values
    }

    /// The arguments of the `object_schema(` call whose `(` is at `open`: its
    /// first dict literal's keys (spreads resolved through `expand`), plus its
    /// `required=[...]` list when present.
    private func pythonObjectSchema(
        _ chars: [Character],
        parenAt open: Int,
        expand: (String) -> Set<String>
    ) -> EngineArguments {
        var result = EngineArguments()
        guard let close = pythonMatchingClose(chars, open) else { return result }
        var i = open + 1
        while i < close {
            if chars[i] == "\"" || chars[i] == "'" {
                i = skipPythonString(chars, i)
                continue
            }
            if chars[i] == "{" {
                let (keys, spreads) = pythonDictKeys(chars, openingAt: i)
                result.properties = keys
                for spread in spreads { result.properties.formUnion(expand(spread)) }
                break
            }
            i += 1
        }
        // `required=[...]` sits after the properties dict, at the call's own depth.
        var j = open + 1
        while j < close {
            if chars[j] == "\"" || chars[j] == "'" {
                j = skipPythonString(chars, j)
                continue
            }
            if (chars[j].isLetter || chars[j] == "_") {
                var word = ""
                var k = j
                while k < close, chars[k].isLetter || chars[k].isNumber || chars[k] == "_" {
                    word.append(chars[k])
                    k += 1
                }
                if word == "required" {
                    var m = k
                    while m < close, chars[m] == " " || chars[m] == "\t" { m += 1 }
                    if m < close, chars[m] == "=" {
                        m += 1
                        while m < close, chars[m] == " " || chars[m] == "\t" { m += 1 }
                        if m < close, chars[m] == "[" {
                            result.required = pythonStringList(chars, openingAt: m)
                        }
                    }
                    break
                }
                j = k
                continue
            }
            j += 1
        }
        return result
    }

    /// Shared schema assignments (`_EMPTY = object_schema(...)` and friends) and
    /// shared property dicts (`FILE_SOURCE = {...}`), parsed from one catalog text.
    private func pythonSharedArguments(
        _ chars: [Character]
    ) -> (schemas: [String: EngineArguments], dicts: [String: Set<String>]) {
        var schemas: [String: EngineArguments] = [:]
        var dicts: [String: Set<String>] = [:]
        // Object-schema assignments, identified by the name before `= object_schema(`.
        var searchFrom = 0
        while let call = pythonIndex(of: "= object_schema(", in: chars, from: searchFrom) {
            var end = call
            var name = ""
            while end > 0, chars[end - 1] == " " || chars[end - 1] == "\t" { end -= 1 }
            var start = end
            while start > 0, chars[start - 1].isLetter || chars[start - 1].isNumber || chars[start - 1] == "_" {
                start -= 1
            }
            name = String(chars[start ..< end])
            if !name.isEmpty, name.hasPrefix("_") || name == "EMPTY" {
                // Spreads inside a shared schema resolve against dicts parsed below;
                // a second pass after `dicts` is filled keeps this simple.
                schemas[name] = pythonObjectSchema(chars, parenAt: call + 15) { _ in [] }
            }
            searchFrom = call + 1
        }
        for name in ["FILE_SOURCE", "CHECKLIST_TARGET"] {
            if let at = pythonIndex(of: "\(name) = {", in: chars),
                let brace = pythonIndex(of: "{", in: chars, from: at)
            {
                dicts[name] = pythonDictKeys(chars, openingAt: brace).keys
            }
        }
        // Second pass: spreads in shared schemas (only _GUARDED_NOTE spreads in
        // practice, and its properties come from a plain dict literal).
        for (name, _) in schemas {
            guard let call = pythonIndex(of: "\(name) = object_schema(", in: chars) else { continue }
            schemas[name] = pythonObjectSchema(chars, parenAt: call + "\(name) = object_schema".count) { spread in
                dicts[spread] ?? schemas[spread]?.properties ?? []
            }
        }
        return (schemas, dicts)
    }

    /// The base property names of Mail's `_list_schema` helper, for the tools that
    /// take their schema from it; `extra={...}` keys are added per tool and
    /// `threads=False` removes `threads`, mirroring the helper.
    private func pythonListSchemaBase(_ chars: [Character]) -> Set<String>? {
        guard let defAt = pythonIndex(of: "def _list_schema", in: chars),
            let propsAt = pythonIndex(of: "properties", in: chars, from: defAt),
            let brace = pythonIndex(of: "{", in: chars, from: propsAt)
        else { return nil }
        return pythonDictKeys(chars, openingAt: brace).keys
    }

    /// Every ToolSpec's arguments, keyed by the name as written in the catalog.
    /// Bounded by design: it understands the catalogs' current shapes
    /// (`object_schema` literals with shared spreads, bare shared-schema names,
    /// and Mail's `_list_schema` helper) and returns nothing for a shape it does
    /// not understand, which the caller reports as a missing schema rather than
    /// silently skipping the tool.
    private func pythonCatalogArguments(_ text: String) -> [String: EngineArguments] {
        let chars = Array(text)
        let (sharedSchemas, sharedDicts) = pythonSharedArguments(chars)
        let listBase = pythonListSchemaBase(chars)
        func expand(_ spread: String) -> Set<String> {
            sharedDicts[spread] ?? sharedSchemas[spread]?.properties ?? []
        }
        var blocks: [(name: String, range: Range<Int>)] = []
        var searchFrom = 0
        while let at = pythonIndex(of: "ToolSpec(", in: chars, from: searchFrom) {
            searchFrom = at + 1
            // The tool name: Mail writes `name="..."`; Notes passes it positionally.
            var name: String?
            if let namedAt = pythonIndex(of: "name=\"", in: chars, from: at + 9),
                namedAt < at + 200,
                let (value, _) = pythonString(chars, namedAt + 5)
            {
                name = value
            } else {
                // Positional first argument, possibly on the next line; the name
                // is the first string literal after `ToolSpec(`.
                var i = at + 9
                while i < chars.count, i < at + 200 {
                    if chars[i] == "\"" || chars[i] == "'" {
                        name = pythonString(chars, i)?.value
                        break
                    }
                    i += 1
                }
            }
            guard let name else { continue }
            blocks.append((name, at ..< chars.count))
        }
        var arguments: [String: EngineArguments] = [:]
        for (index, block) in blocks.enumerated() {
            let end = index + 1 < blocks.count ? blocks[index + 1].range.lowerBound : chars.count
            let slice = Array(chars[block.range.lowerBound ..< end])
            if let listAt = pythonIndex(of: "_list_schema(", in: slice), let base = listBase {
                var result = EngineArguments(properties: base)
                if let extraAt = pythonIndex(of: "extra=", in: slice),
                    let brace = pythonIndex(of: "{", in: slice, from: extraAt)
                {
                    result.properties.formUnion(pythonDictKeys(slice, openingAt: brace).keys)
                }
                if pythonIndex(of: "threads=False", in: slice, from: listAt) != nil {
                    result.properties.remove("threads")
                }
                arguments[block.name] = result
            } else if let call = pythonIndex(of: "object_schema(", in: slice) {
                arguments[block.name] = pythonObjectSchema(slice, parenAt: call + 13, expand: expand)
            } else if pythonIndex(of: "_EMPTY", in: slice) != nil {
                arguments[block.name] = EngineArguments()
            } else if pythonIndex(of: "_GUARDED_NOTE", in: slice) != nil {
                arguments[block.name] = sharedSchemas["_GUARDED_NOTE"] ?? EngineArguments()
            } else if pythonIndex(of: "_NOTE_ONLY", in: slice) != nil {
                arguments[block.name] = sharedSchemas["_NOTE_ONLY"] ?? EngineArguments()
            }
        }
        return arguments
    }

    /// The catalog text for one engine: the assembled dist catalog first (the
    /// engine iMCP actually runs; the setup renames tools there and adds
    /// review_tools.py), then the payload catalog beside it, whose tools carry
    /// their former names. Either may be absent in a bare layout. `fromDist`
    /// matters for two dist-only additions the payload catalogs cannot see
    /// (the attach revision_before and the reply `to`); see the parity test.
    private func catalogText(engine: String, distDirectory: URL) -> (text: String, fromDist: Bool)? {
        let distRelative =
            engine == "notes"
            ? "notes/notesctl/mcp/catalog.py"
            : "mail/lib/mailctl/mcp/catalog.py"
        let payloadRelative =
            engine == "notes"
            ? "notes-payload/notesctl/mcp/catalog.py"
            : "mail-payload/mailctl/mcp/catalog.py"
        let enginesDirectory = distDirectory.deletingLastPathComponent()
        let distURL = distDirectory.appendingPathComponent(distRelative)
        if FileManager.default.fileExists(atPath: distURL.path),
            let text = try? String(contentsOf: distURL, encoding: .utf8)
        {
            return (text, true)
        }
        let payloadURL = enginesDirectory.appendingPathComponent(payloadRelative)
        if FileManager.default.fileExists(atPath: payloadURL.path),
            let text = try? String(contentsOf: payloadURL, encoding: .utf8)
        {
            return (text, false)
        }
        return nil
    }

    /// A sibling source file's text when present (review_tools.py, plugin.py),
    /// searching the dist tree first, then the payload tree.
    private func siblingText(distRelative: String, payloadRelative: String, distDirectory: URL) -> String? {
        let enginesDirectory = distDirectory.deletingLastPathComponent()
        for url in [
            distDirectory.appendingPathComponent(distRelative),
            enginesDirectory.appendingPathComponent(payloadRelative),
        ] where FileManager.default.fileExists(atPath: url.path) {
            return try? String(contentsOf: url, encoding: .utf8)
        }
        return nil
    }

    // MARK: - Argument parity test

    /// Every covered engine tool's arguments must be accepted by at least one of
    /// its native replacements under snake/camel normalization, except the pinned
    /// allowlist above. A native tool that removes or renames an argument, or an
    /// engine that adds one no replacement takes, fails here with the full
    /// mismatch list. Engine schemas come from the assembled catalogs beside the
    /// manifests (payload catalogs as fallback); review, plugin, and command-line
    /// tools use the curated table with its textual tripwire.
    func testCoveredEngineToolArgumentsMatchTheirNativeReplacements() throws {
        let allSpecs = try specs()
        let (distDirectory, _) = try manifestDirectory()
        let native = nativeTools()

        var catalogs: [String: [String: EngineArguments]] = [:]
        var catalogTexts: [String: String] = [:]
        var catalogFromDist: [String: Bool] = [:]
        for (spec, formerNames) in allSpecs {
            guard let catalog = catalogText(engine: spec.id, distDirectory: distDirectory) else {
                throw XCTSkip("no \(spec.id) catalog.py beside the manifests at \(distDirectory.path)")
            }
            let text = catalog.text
            catalogTexts[spec.id] = text
            catalogFromDist[spec.id] = catalog.fromDist
            // Key by public name: dist catalogs already use them; payload
            // catalogs use former names, mapped back through the manifest.
            var byPublicName: [String: EngineArguments] = [:]
            for (catalogName, args) in pythonCatalogArguments(text) {
                byPublicName[formerNames[catalogName] ?? catalogName] = args
            }
            catalogs[spec.id] = byPublicName
        }

        let reviewText = siblingText(
            distRelative: "notes/notesctl/mcp/review_tools.py",
            payloadRelative: "notes-payload/notesctl/mcp/review_tools.py",
            distDirectory: distDirectory
        )
        let pluginText = siblingText(
            distRelative: "notes/notesctl/mcp/plugin.py",
            payloadRelative: "notes-payload/notesctl/mcp/plugin.py",
            distDirectory: distDirectory
        )

        var problems: [String] = []
        for (spec, _) in allSpecs {
            var engineSchemas = catalogs[spec.id] ?? [:]
            // The assembled notes_attach_file also takes revision_before
            // (review_tools.py replaces its schema); the payload catalog predates it.
            let fromDist = catalogFromDist[spec.id] ?? false
            if spec.id == "notes", fromDist, var attach = engineSchemas["notes_attach_file"] {
                attach.properties.insert("revision_before")
                engineSchemas["notes_attach_file"] = attach
            }
            for (tool, args) in curatedArgumentsByEngine[spec.id] ?? [:] {
                engineSchemas[tool] = args
            }
            // Tripwires for the curated tables: the builders' source files must
            // still name each tool and each of its pinned properties.
            let reviewTools: Set<String> = [
                "notes_preview_change", "notes_apply_change", "notes_preview_drawing", "notes_apply_drawing",
                "notes_preview_delete_table_row", "notes_apply_delete_table_row",
                "notes_preview_prune_table", "notes_apply_prune_table", "notes_preview_attach_file",
                "notes_reveal", "notes_fetch_image",
            ]
            let pluginTools: Set<String> = [
                "notes_workspace_query", "notes_export_notes", "notes_save_to_downloads",
                "notes_saved_searches", "notes_save_search", "notes_delete_search", "notes_workspace_mutate",
            ]
            for tool in (curatedArgumentsByEngine[spec.id] ?? [:]).keys.sorted() {
                guard let args = engineSchemas[tool] else { continue }
                let source: String? =
                    reviewTools.contains(tool) ? reviewText : (pluginTools.contains(tool) ? pluginText : nil)
                guard let source else { continue }  // source absent in this layout; table still checked below
                // Plugin descriptors carry unprefixed names (workspace_query),
                // save_attachment being the one whose public name differs outright.
                let sourceName =
                    tool == "notes_save_to_downloads"
                    ? "save_attachment"
                    : (pluginTools.contains(tool) ? String(tool.dropFirst("notes_".count)) : tool)
                if !source.contains("\"\(sourceName)\"") {
                    problems.append("\(spec.id) \(tool): curated table names a tool its source file no longer defines")
                }
                // notes_preview_attach_file reuses notes_attach_file's schema, whose
                // FILE_SOURCE keys (mac_path, data_base64) live in catalog.py, not
                // in review_tools.py, so its properties tripwire against both files.
                let propertySource =
                    tool == "notes_preview_attach_file"
                    ? source + (catalogTexts[spec.id] ?? "")
                    : source
                for property in args.properties.sorted() where !propertySource.contains("\"\(property)\"") {
                    problems.append(
                        "\(spec.id) \(tool): curated property \(property) no longer appears in its source file"
                    )
                }
            }
            if spec.id == "notes", spec.commandLine?.name != "notes_cli" {
                problems.append("notes: manifest command line is no longer notes_cli; update the curated table")
            }
            if spec.id == "mail", spec.commandLine?.name != "mail_cli" {
                problems.append("mail: manifest command line is no longer mail_cli; update the curated table")
            }

            let byName = nativeToolsByName(native[spec.id] ?? [], engine: spec.id)
            var allowed = argumentParityAllowlist[spec.id] ?? [:]
            if !fromDist {
                // Payload catalogs predate two assembled-engine additions, so
                // their pins cannot be missing there: attach revision_before
                // (notes) and reply `to` (mail).
                allowed["notes_attach_file"]?["revision_before"] = nil
                allowed["mail_reply_draft"]?["to"] = nil
            }
            let coveredTools = Set((spec.covered ?? []).map(\.tool))
            for tool in allowed.keys.sorted() where !coveredTools.contains(tool) {
                problems.append(
                    "\(spec.id) \(tool): argument-parity allowlist names a tool that is not covered; drop the pin"
                )
            }

            for entry in spec.covered ?? [] {
                guard let args = engineSchemas[entry.tool] else {
                    problems.append(
                        "\(spec.id) \(entry.tool): no engine argument schema in the catalog or curated table; "
                            + "add one (a new catalog shape must extend the parser, a new builder tool the curated table)"
                    )
                    continue
                }
                // Union across the by list. A by-tool the service does not offer
                // is reported by the covered-entry test above; don't pile on here.
                var nativeNormalized: Set<String> = []
                for name in entry.by {
                    guard let tool = byName[name],
                        let schema = (try? Value(tool.inputSchema))?.objectValue
                    else { continue }
                    nativeNormalized.formUnion(
                        (schema["properties"]?.objectValue?.keys ?? Dictionary<String, Value>().keys)
                            .map(normalizedArgumentName)
                    )
                }
                let missing = args.properties
                    .filter { !nativeNormalized.contains(normalizedArgumentName($0)) }
                    .sorted()
                let pinned = allowed[entry.tool] ?? [:]
                let unexpected = missing.filter { pinned[$0] == nil }
                if !unexpected.isEmpty {
                    let requiredMissing = unexpected.filter { args.required.contains($0) }
                    problems.append(
                        "\(spec.id) \(entry.tool): engine arguments not accepted by \(entry.by) "
                            + "under snake/camel normalization: \(unexpected)"
                            + (requiredMissing.isEmpty ? "" : " (required in the engine: \(requiredMissing))")
                            + "; allowlisted here: \(pinned.keys.sorted()); native union: "
                            + "\(nativeNormalized.sorted())"
                    )
                }
                for arg in pinned.keys.sorted() where !missing.contains(arg) {
                    problems.append(
                        "\(spec.id) \(entry.tool): allowlisted argument \(arg) is now accepted by \(entry.by); "
                            + "drop the stale pin (\"\(pinned[arg] ?? "")\")"
                    )
                }
            }
        }
        XCTAssertTrue(
            problems.isEmpty,
            "argument parity drift (full mismatch list):\n" + problems.joined(separator: "\n")
        )
    }

}
