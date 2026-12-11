import Foundation
import JSONSchema
import MCP

/// The engines' tools, prompts, and resources, as iMCP offers them
/// under the Notes and Reminders services.
///
/// The engines run inside iMCP Helper, so the app learns what they offer from the helper
/// and keeps the answer, which lets it list their tools as soon as it starts.
/// A build without engines offers nothing from here.
/// "Allow tools that make changes" and the per-tool switches apply to these tools as to any other,
/// and a client gets an engine's prompts and resources only while it may call the engine's tools.
final class EngineCatalog: @unchecked Sendable {
    typealias Transport = @Sendable (EngineRequest) async throws -> EngineResponse
    /// Answers a call of an engine's tool in the app, or returns `nil` to let the engine run it.
    typealias Interceptor = @Sendable (_ tool: String, _ arguments: [String: Value]) async throws -> EngineResult?
    /// For each engine whose service is on, the names of its tools that a client may call now.
    typealias Access = [String: Set<String>]

    static let shared: EngineCatalog = {
        let specs = bundledSpecs(in: Bundle.main.bundleURL)
        return EngineCatalog(bundled: Set(specs.map(\.id)), specs: specs, defaults: .standard, launcher: .shared)
    }()

    static let notesEngine = "notes"
    static let remindersEngine = "reminders"

    private let bundled: Set<String>
    private let specs: [EngineSpec]
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cache: [String: [EngineTool]] = [:]
    private var surfaces: [String: EngineSurface] = [:]
    /// The tools made from `cache`, since iMCP reads a service's tools several times for each call.
    private var built: [String: [Tool]] = [:]
    /// iMCP's own tools that go with an engine's, for what the app does without the helper.
    private var companions: [String: [Tool]] = [:]
    /// For each engine, what answers some of its calls in the app (see ``setInterceptor(_:for:)``).
    private var interceptors: [String: Interceptor] = [:]
    private var transport: Transport?
    /// Opens the app that an engine's change goes through, or `nil` to open nothing.
    private let launcher: AppLauncher?

    init(
        bundled: Set<String>,
        specs: [EngineSpec] = [],
        defaults: UserDefaults,
        launcher: AppLauncher? = nil,
        transport: Transport? = nil
    ) {
        self.bundled = bundled
        self.specs = specs
        self.defaults = defaults
        self.launcher = launcher
        self.transport = transport
        for engine in bundled {
            if let data = defaults.data(forKey: Self.cacheKey(engine)),
                let tools = try? JSONDecoder().decode([EngineTool].self, from: data)
            {
                // A list saved under names that the engine no longer uses would offer tools whose switches
                // moved to the new names, so it waits for the helper's list, with what went with it.
                if tools.contains(where: { ToolNameMigration.renames[$0.name] != nil }) { continue }
                cache[engine] = tools
            }
            if let data = defaults.data(forKey: Self.surfaceKey(engine)),
                let surface = try? JSONDecoder().decode(EngineSurface.self, from: data)
            {
                surfaces[engine] = surface
            }
        }
    }

    /// The engines that the helper inside the app at `bundleURL` carries.
    static func bundledSpecs(in bundleURL: URL) -> [EngineSpec] {
        let manifest = bundleURL.appendingPathComponent(
            "Contents/Helpers/iMCP Helper.app/Contents/Resources/Engines/manifest.json"
        )
        guard let data = try? Data(contentsOf: manifest),
            let decoded = try? JSONDecoder().decode(EngineManifest.self, from: data)
        else { return [] }
        return decoded.engines
    }

    /// Sets how requests reach the helper.
    func connect(_ transport: @escaping Transport) {
        lock.withLock { self.transport = transport }
    }

    func isBundled(_ engine: String) -> Bool { bundled.contains(engine) }

    /// The app that an engine sends Apple events to when it changes something.
    ///
    /// The engines run in iMCP Helper and open the app themselves when it isn't running,
    /// in view of the person, or refuse to work without it (Mail).
    /// iMCP holds the app open through ``AppLauncher`` for each call that can change something
    /// and that the engine's description (`needsApp`) doesn't mark as working without the app,
    /// so it opens hidden and closes afterwards. Calls that only read don't open it.
    static func app(for engine: String) -> String? {
        switch engine {
        case notesEngine: "com.apple.Notes"
        case remindersEngine: "com.apple.reminders"
        case mailEngine: "com.apple.mail"
        default: nil
        }
    }

    /// The `_meta` key the engine puts its widget's result hints under, when its description names one.
    func widgetMetaKey(for engine: String) -> String? {
        specs.first(where: { $0.id == engine })?.widgetMetaKey
    }

    /// Whether a call of the engine's tool holds the app open through ``AppLauncher``.
    ///
    /// A change holds it unless the engine's description says the tool works without the app.
    /// A read holds it only for the Notes engine, which can send Apple events to Notes when it reads
    /// (an engine opens an app that isn't running in view of the person, and holding it opens Notes hidden),
    /// and then only when the description doesn't mark the tool as working without the app.
    func holdsApp(for tool: String, engine: String, readOnly: Bool) -> Bool {
        guard let spec = specs.first(where: { $0.id == engine }) else {
            return !readOnly || Self.holdsAppForReads(engine)
        }
        if readOnly { return Self.holdsAppForReads(engine) && spec.needsApp?[tool] != false }
        return spec.holdsApp(for: tool, readOnly: false)
    }

    /// Whether the engine's reads can open its app, so a read is held too unless marked as not needing it.
    static func holdsAppForReads(_ engine: String) -> Bool { engine == notesEngine }

    /// Has the app answer some calls of an engine's tools itself, for what the engine can't do in the app's name.
    ///
    /// The interceptor sees each call after the tool's switches have allowed it, inside the same hold on the engine's
    /// app, and returns the result in the engine's shape, or `nil` to let the engine run the call.
    func setInterceptor(_ interceptor: Interceptor?, for engine: String) {
        lock.withLock { interceptors[engine] = interceptor }
    }

    /// Why iMCP can't run this engine tool for one of its own tools now, or `nil` when it can: the engine must be
    /// bundled, iMCP connected to iMCP Helper, and the tool among those the engine listed.
    /// A call can still fail if the helper stopped since.
    func callUnavailableReason(_ tool: String, engine: String) -> String? {
        guard bundled.contains(engine) else { return "this copy of iMCP+ has no \(engine) engine" }
        return lock.withLock {
            guard transport != nil else { return "iMCP+ isn't connected to iMCP+ Helper" }
            guard (cache[engine] ?? []).contains(where: { $0.name == tool }) else {
                return "iMCP+ Helper hasn't listed the engine's \(tool) tool (is iMCP+ Helper running?)"
            }
            return nil
        }
    }

    /// Runs an engine's tool for one of iMCP's own tools, which has its own checks: without the interceptors,
    /// the hold on the engine's app, or a client's switches. Returns the engine's result, even one that reports
    /// an error, and throws when the helper can't be reached.
    func callTool(_ tool: String, engine: String, arguments: [String: Value]) async throws -> EngineResult {
        let response = try await send(EngineRequest(operation: .call, engine: engine, tool: tool, arguments: arguments))
        guard let result = response.result else { throw EngineError("The engine returned no result.") }
        return result
    }

    /// Adds iMCP's own tools to the service that has this engine, with or without the engine.
    func setCompanions(_ tools: [Tool], for engine: String) {
        lock.withLock { companions[engine] = tools }
    }

    // MARK: - Tools

    /// iMCP's own companion tools, then the engine's tools that iMCP knows about.
    func tools(for engine: String) -> [Tool] {
        lock.withLock {
            let own = companions[engine] ?? []
            if let tools = built[engine] { return own + tools }
            let tools = (cache[engine] ?? []).map { tool(for: $0, engine: engine) }
            built[engine] = tools
            return own + tools
        }
    }

    /// iMCP's own companion tools for an engine's service, without any engine tools.
    /// A service appends these instead of ``tools(for:)`` once its engine is gone:
    /// with no engine bundled they are all that chunk ever held (see `notes_attach_clipboard`).
    func companionTools(for engine: String) -> [Tool] {
        lock.withLock { companions[engine] ?? [] }
    }

    /// The names of the engine's own tools.
    func toolNames(for engine: String) -> Set<String> {
        lock.withLock { Set((cache[engine] ?? []).map(\.name)) }
    }

    /// The engine tools to leave out of a list for a client that is offered `ownTools`,
    /// because those cover them completely.
    ///
    /// This follows what the client is offered, so a tool that the access token or the service's changes switch
    /// takes away covers nothing. A tool that the person switched off in Settings is different:
    /// the person chose that, so the engine tool it replaced is hidden and refused too
    /// (see ``switchedOffCoverage(disabled:)``).
    /// Pass only tools that can really answer a call,
    /// which for the private Reminders tools means `RemindersPrivate.coveringTools`.
    func coveredTools(by ownTools: Set<String>) -> Set<String> {
        let coverage = lock.withLock { surfaces.values.flatMap(\.covered) }
        return Set(coverage.filter { !$0.by.isEmpty && ownTools.isSuperset(of: $0.by) }.map(\.tool))
    }

    /// For each engine tool whose replacement the person switched off, the switched-off replacements.
    ///
    /// Switching off iMCP's own tool is the person's decision about that job, so the engine tool that does
    /// the same job doesn't come back through the side door: it is hidden, a call is refused, and so is a relayed change.
    /// - Parameter disabled: The tools switched off in Settings that count as replacements,
    ///   which for the private Reminders tools means `RemindersPrivate.coveringTools`.
    func switchedOffCoverage(disabled: Set<String>) -> [String: [String]] {
        guard !disabled.isEmpty else { return [:] }
        let coverage = lock.withLock {
            surfaces.values.flatMap(\.covered) + specs.flatMap { $0.covered ?? [] }
        }
        var found: [String: [String]] = [:]
        for entry in coverage where !entry.by.isEmpty {
            let off = entry.by.filter { disabled.contains($0) }
            if !off.isEmpty { found[entry.tool] = off }
        }
        return found
    }

    /// Why a call to this tool is refused because the person switched off the tool that replaces it, or `nil`.
    func switchedOffRefusal(for tool: String, disabled: Set<String>) -> String? {
        guard let off = switchedOffCoverage(disabled: disabled)[tool] else { return nil }
        let names = off.sorted().joined(separator: " and ")
        return
            "\(tool) is off because \(names), which replaces it, is switched off in iMCP+ Settings. "
            + "Switch \(names) on to use it."
    }

    /// The coverage that the engines declare, whether or not the client is offered what covers it.
    func declaredCoverage() -> [EngineCoverage] {
        lock.withLock { surfaces.values.flatMap(\.covered) }
    }

    /// The retired engine tools, each with the tools that replace it.
    /// The Reminders engine's tools, retired with the engine in M8. Kept so a client still
    /// holding an old tool list is told what replaces each one instead of a bare unknown-tool error.
    static let retiredRemindersTools: [String: [String]] = [
        "reminders_lists_numbered": ["reminders_lists"],
        "reminders_get_list": ["reminders_lists_get"],
        "reminders_create_list": ["reminders_lists_create"],
        "reminders_update_list": ["reminders_lists_update"],
        "reminders_today_numbered": ["reminders_today"],
        "reminders_upcoming_numbered": ["reminders_upcoming"],
        "reminders_overdue_numbered": ["reminders_overdue"],
        "reminders_flagged_numbered": ["reminders_flagged"],
        "reminders_search_numbered": ["reminders_search"],
        "reminders_show_list": ["reminders_fetch"],
        "reminders_create_reminder": ["reminders_create"],
        "reminders_update_reminder": ["reminders_update"],
        "reminders_set_completion": ["reminders_complete"],
        "reminders_set_flagged": ["reminders_flag"],
        "reminders_delete_reminder": ["reminders_delete"],
        "reminders_get_reminder": ["reminders_get"],
        "reminders_recently_deleted_numbered": ["reminders_recently_deleted"],
        "reminders_restore_reminder": ["reminders_restore"],
        "reminders_workspace_detail": ["reminders_get"],
        "reminders_workspace_query": ["reminders_smart_list_items"],
        "reminders_preview_smart_filter": ["reminders_smart_filter_preview"],
        "reminders_export_file": ["reminders_export"],
        "reminders_export_attachment": ["reminders_attachments"],
        "reminders_workspace_attach_image": ["reminders_attachment_add"],
        "reminders_geocode_address": ["reminders_resolve_location"],
        "reminders_doctor": ["reminders_status"],
        "reminders_read": ["reminders_fetch", "reminders_lists_get"],
        "reminders_run": [
            "reminders_fetch", "reminders_lists_get", "reminders_groups", "reminders_sections",
            "reminders_smart_lists", "reminders_templates",
        ],
        "reminders_workspace_mutate": [
            "reminders_create", "reminders_update", "reminders_complete", "reminders_flag",
            "reminders_delete", "reminders_restore", "reminders_lists_create", "reminders_lists_update",
            "reminders_attachment_add", "reminders_move",
        ],
    ]

    /// The Notes engine's covered tools, each naming the native tools that replace it.
    /// Regenerated from the Notes manifest's `covered` list (engines drop-final, 55 tools).
    /// Activated in `retirementRefusal(for:)` ahead of the Reminders map: a call to one of
    /// these tools is refused with its replacements, as the Reminders engine's tools have
    /// been since M8. The escape hatches retire last, with the by-lists the engines
    /// manifest declares: every read/run command now has a native equivalent (sync-push
    /// `--verify-folder` in `notes_sync_push`, templated export in
    /// `notes_export_to_downloads`, sync-status in `notes_stats`, tombstoned trash rows
    /// in `notes_fetch`, and the Link Service health check in
    /// `notes_paragraph_link_status`), apart from the recorded drops the manifest names
    /// (presentation flags, write-command `--timeout`, `reveal --separately`, and
    /// compose `--require-non-system-paper`).
    static let retiredNotesTools: [String: [String]] = [
        "notes_account_identifiers": ["notes_accounts"],
        "notes_doctor": ["notes_status"],
        "notes_capabilities": ["notes_status"],
        "notes_folder_identifiers": ["notes_folders", "notes_smart_folders"],
        "notes_detected_tags": ["notes_tags"],
        "notes_recent": ["notes_recent_changes"],
        "notes_search": ["notes_fetch"],
        "notes_attachment_identifiers": ["notes_attachments"],
        "notes_open_link": ["notes_deep_link"],
        "notes_links": ["notes_list_links"],
        "notes_decode_tables": ["notes_list_tables"],
        "notes_transcribe": ["notes_stored_transcript"],
        "notes_create_from_blocks": ["notes_create_markdown"],
        "notes_import_markdown": ["notes_create_markdown"],
        "notes_move_reviewed": ["notes_move"],
        "notes_mkfolder": ["notes_create_folder"],
        "notes_add_tags": ["notes_native_tags"],
        "notes_remove_tags": ["notes_native_tags"],
        "notes_checklist_add": ["notes_checklist"],
        "notes_check": ["notes_checklist"],
        "notes_uncheck": ["notes_checklist"],
        "notes_pin_by_uuid": ["notes_pin"],
        "notes_unpin": ["notes_pin"],
        "notes_preview_trash": ["notes_delete"],
        "notes_trash": ["notes_delete"],
        "notes_preview_batch": ["notes_batch_delete", "notes_batch_move"],
        "notes_apply_batch": ["notes_batch_delete", "notes_batch_move"],
        "notes_attach_file": ["notes_add_attachment"],
        "notes_preview_attach_file": ["notes_add_attachment"],
        "notes_create_with_attachment": ["notes_create"],
        "notes_reveal": ["notes_show", "notes_show_folder", "notes_show_account", "notes_show_attachment"],
        "notes_fetch_image": ["notes_attachment_image"],
        "notes_read_blocks": ["notes_read"],
        "notes_preview_add_content": ["notes_append_rich"],
        "notes_add_content": ["notes_append_rich"],
        "notes_saved_searches": ["notes_list_saved_searches"],
        "notes_save_search": ["notes_save_saved_search"],
        "notes_delete_search": ["notes_delete_saved_search"],
        "notes_preview_edit": ["notes_edit"],
        "notes_apply_edit": ["notes_edit"],
        "notes_preview_delete_table_row": ["notes_edit"],
        "notes_apply_delete_table_row": ["notes_edit"],
        "notes_apply_change": [
            "notes_edit", "notes_table", "notes_link", "notes_checklist", "notes_native_tags", "notes_pin",
        ],
        "notes_preview_change": [
            "notes_edit", "notes_table", "notes_link", "notes_checklist", "notes_native_tags", "notes_pin",
        ],
        "notes_save_to_downloads": ["notes_save_attachment"],
        "notes_cli": ["notes_create_smart_folder", "notes_delete_smart_folder"],
        "notes_preview_drawing": ["notes_edit"],
        "notes_apply_drawing": ["notes_edit"],
        "notes_preview_prune_table": ["notes_edit"],
        "notes_apply_prune_table": ["notes_edit"],
        "notes_workspace_query": ["notes_query_workspace"],
        "notes_export_notes": ["notes_export_to_downloads"],
        "notes_workspace_mutate": ["notes_mutate_workspace"],
        "notes_read_command": [
            "notes_accounts", "notes_folder_tree", "notes_smart_folders", "notes_folders", "notes_tags",
            "notes_stats", "notes_selected", "notes_default_location", "notes_status", "notes_list_tables",
            "notes_fetch", "notes_recent_changes", "notes_list_recent", "notes_read", "notes_attachments",
            "notes_list_links", "notes_attachment_bytes", "notes_list_drawings", "notes_deep_link",
            "notes_export_to_downloads",
        ],
        "notes_run": [
            "notes_accounts", "notes_folder_tree", "notes_smart_folders", "notes_folders", "notes_tags",
            "notes_stats", "notes_selected", "notes_default_location", "notes_status", "notes_list_tables",
            "notes_fetch", "notes_recent_changes", "notes_list_recent", "notes_read", "notes_attachments",
            "notes_list_links", "notes_attachment_bytes", "notes_list_drawings", "notes_deep_link",
            "notes_export_to_downloads", "notes_paragraph_link_status", "notes_stored_transcript",
            "notes_transcribe_audio", "notes_show", "notes_show_folder", "notes_show_account",
            "notes_show_attachment", "notes_edit", "notes_query_workspace", "notes_list_templates",
            "notes_template", "notes_delete_template", "notes_validate_template", "notes_save_template",
            "notes_paragraph_links", "notes_paragraph_link", "notes_create", "notes_create_markdown",
            "notes_append", "notes_append_rich", "notes_move", "notes_create_folder", "notes_sync_nudge",
            "notes_sync_push", "notes_native_tags", "notes_pin", "notes_checklist", "notes_link",
            "notes_rename_folder", "notes_table", "notes_batch_delete", "notes_batch_move",
        ],
    ]

    /// The Mail engine's own tools, each naming the native tools that replace it.
    /// From the Mail manifest's `covered` list (engines at 615f1b4), minus the
    /// thirteen whose native replacement kept the engine's own name
    /// (`mail_draft_create`, `mail_thread`, and the like): those names are
    /// offered natively now, so refusing them as retired would refuse the
    /// native tools themselves. 28 entries remain.
    /// Activated in `retirementRefusal(for:)` ahead of the Reminders map: a call to one of
    /// these tools is refused with its replacements, as the Reminders engine's tools have
    /// been since M8. The escape hatches (`mail_run`, `mail_cli`) are here too: every
    /// command they could reach has a native tool above or a recorded deliberate drop
    /// (`mail_status` names the body index and attachments --save; its permissions
    /// entries name the prompting forms it never raises).
    static let retiredMailTools: [String: [String]] = [
        "mail_doctor": ["mail_status"],
        "mail_capabilities": ["mail_status"],
        "mail_recent": ["mail_messages_search"],
        "mail_unread": ["mail_messages_search"],
        "mail_rules": ["mail_rules_list"],
        "mail_signatures": ["mail_signatures_list"],
        "mail_smart_mailboxes": ["mail_smart_mailboxes_list"],
        "mail_archive": ["mail_messages_archive"],
        "mail_move": ["mail_messages_move"],
        "mail_flag": ["mail_messages_flag"],
        "mail_mark_read": ["mail_messages_mark_read"],
        "mail_mailbox_create": ["mail_mailboxes_create"],
        "mail_templates": ["mail_templates_list"],
        "mail_flagged": ["mail_messages_flagged"],
        "mail_urgent": ["mail_messages_urgent"],
        "mail_follow_up": ["mail_messages_follow_up"],
        "mail_attachments": ["mail_messages_attachments"],
        "mail_stats": ["mail_store_stats"],
        "mail_remind_me": ["mail_remind_me_list"],
        "mail_unsubscribe_info": ["mail_messages_unsubscribe_info"],
        "mail_accounts": ["mail_accounts_list"],
        "mail_body": ["mail_messages_body"],
        "mail_headers": ["mail_messages_headers"],
        "mail_links": ["mail_messages_links"],
        "mail_search": ["mail_messages_search"],
        "mail_mailboxes": ["mail_mailboxes_list"],
        "mail_cli": ["mail_template_delete", "mail_messages_open", "mail_status"],
        "mail_run": [
            "mail_accounts_list",
            "mail_attachment_fetch",
            "mail_businesses_list",
            "mail_categories",
            "mail_drafts",
            "mail_flags_list",
            "mail_inbox",
            "mail_info",
            "mail_mailboxes_list",
            "mail_messages_attachments",
            "mail_messages_body",
            "mail_messages_events",
            "mail_messages_flagged",
            "mail_messages_follow_up",
            "mail_messages_headers",
            "mail_messages_high_impact",
            "mail_messages_in_mailbox",
            "mail_messages_links",
            "mail_messages_search",
            "mail_messages_send_later",
            "mail_messages_unsubscribe_info",
            "mail_messages_urgent",
            "mail_remind_me_list",
            "mail_rules_list",
            "mail_senders_list",
            "mail_show",
            "mail_signatures_list",
            "mail_smart_mailboxes_list",
            "mail_status",
            "mail_index_schema",
            "mail_store_stats",
            "mail_summaries",
            "mail_thread",
            "mail_vips_list",
        ],
    ]

    private func retirements() -> [String: [String]] {
        lock.withLock {
            // The bundled descriptions count too, so a surface saved by an earlier build changes nothing.
            Dictionary(
                (surfaces.values.flatMap(\.retired) + specs.flatMap { $0.retired ?? [] })
                    .map { ($0.tool, $0.replacement) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    /// The retired engine tools. They are never listed.
    func retiredTools() -> Set<String> { Set(retirements().keys) }

    /// What the engines declare as retired.
    func declaredRetirements() -> [EngineRetirement] {
        lock.withLock { surfaces.values.flatMap(\.retired) }
    }

    /// The Reminders engine's own tools while a reminder list is hidden from iMCP, and none otherwise.
    ///
    /// The engine reads and writes Reminders itself and knows nothing of the lists that the person chose to share,
    /// so while any list is hidden, every tool of the engine is withheld, covered by a native tool or not.
    func heldTools(listsHidden: Bool) -> Set<String> {
        listsHidden ? toolNames(for: Self.remindersEngine) : []
    }

    /// The engine tools that no client gets now: the retired ones, the Reminders engine's while a list is hidden,
    /// and those whose replacement the person switched off (`switchedOff`, see ``switchedOffCoverage(disabled:)``).
    ///
    /// ListTools leaves them out, CallTool refuses them (see ``retirementRefusal(for:)`` and
    /// ``listHoldRefusal(for:listsHidden:)``), and ``access(offered:listsHidden:)`` leaves them out of the
    /// engines' prompts, resources, and completions, so the three can't disagree.
    func withheldTools(listsHidden: Bool, switchedOff: Set<String> = []) -> Set<String> {
        retiredTools()
            .union(heldTools(listsHidden: listsHidden))
            .union(switchedOffCoverage(disabled: switchedOff).keys)
    }

    /// For each engine, the names of its tools that a client may call now,
    /// from the tools the client is offered, without the withheld ones (see ``withheldTools(listsHidden:)``).
    func access(offered: [(engine: String?, name: String)], listsHidden: Bool, switchedOff: Set<String> = []) -> Access
    {
        let withheld = withheldTools(listsHidden: listsHidden, switchedOff: switchedOff)
        var access: Access = [:]
        for (engine, name) in offered {
            guard let engine, !withheld.contains(name) else { continue }
            access[engine, default: []].insert(name)
        }
        return access
    }

    /// Why a call to this tool is refused while a reminder list is hidden, or `nil` if it isn't.
    func listHoldRefusal(for tool: String, listsHidden: Bool) -> String? {
        guard heldTools(listsHidden: listsHidden).contains(tool) else { return nil }
        return
            "Some reminder lists are hidden from iMCP+ in Settings, under Reminders, "
            + "and \(tool) can't leave them out, so these tools are off until every list is shared again."
    }

    /// Why a call to this tool is refused because the engine it needs isn't bundled, or `nil` if it is.
    func engineGatedRefusal(for tool: String) -> String? {
        guard tool == "notes_delete_folder", !isBundled(Self.notesEngine) else { return nil }
        return "notes_delete_folder can't run in this copy of iMCP+: "
            + "it deletes folders through the Notes engine in iMCP+ Helper, and no current build bundles that engine. "
            + "Nothing was changed. Delete the folder in the Notes app, moving its notes out first."
    }

    /// Why a call to this tool is refused because the tool is retired, or `nil` if it isn't.
    /// The Reminders engine's tools refuse from the built-in map too, now that the engine is gone,
    /// and the Notes and Mail engines' covered tools refuse from theirs ahead of them,
    /// escape hatches included, both maps activated once their engines' last tools
    /// were covered (Notes at 55, Mail at 28 of its 41 covered names).
    func retirementRefusal(for tool: String) -> String? {
        if let replacement = retirements()[tool] ?? Self.retiredNotesTools[tool]
            ?? Self.retiredMailTools[tool] ?? Self.retiredRemindersTools[tool]
        {
            // A tool whose only replacement is itself is a live native tool
            // under the engine's name, never a retirement: the manifest's
            // covered lists kept some names, and refusing those refused the
            // native tools. Guarded here as well as in the maps, so a future
            // regenerated map cannot reintroduce it.
            guard replacement != [tool] else { return nil }
            return EngineRetirement(tool: tool, replacement: replacement).refusal
        }
        return nil
    }

    /// Why a client on another device can't make this call, or `nil` if it can.
    /// iMCP's own tools other than the engines' companions have their own checks.
    func remoteRefusal(of arguments: [String: Value], tool: String) -> String? {
        if EngineCompanions.localOnly.contains(tool) {
            return "A client on another device can't use \(tool), which \(EngineCompanions.localOnlyReason(tool))."
        }
        let found = lock.withLock {
            cache.compactMap { engine, tools in
                tools.first { $0.name == tool }.map { (engine: engine, schema: $0.inputSchema) }
            }.first
        }
        guard let found else { return nil }
        guard let spec = specs.first(where: { $0.id == found.engine }) else {
            return "iMCP+ can't check what \(tool) would read for a client on another device."
        }
        return spec.remoteRefusal(of: arguments, tool: tool, schema: found.schema)
    }

    /// Whether the tool carries out other tools' changes.
    func isRelay(_ tool: String) -> Bool { relay(tool) != nil }

    private func relay(_ tool: String) -> EngineRelay? {
        specs.flatMap { spec in spec.relays ?? [] }.first { relay in relay.tool == tool }
    }

    /// Why a client can't make this call to a relaying tool, or `nil` if it can,
    /// or if the tool relays nothing.
    ///
    /// The change that the call names must equal tools that the client may call now,
    /// all of them, under the same checks for a client on another device.
    /// - Parameters:
    ///   - offered: The tools that the client is offered, after the service and per-tool
    ///     switches, "Allow tools that make changes", and its access token.
    ///   - switchedOff: The tools switched off in Settings that replace an engine tool,
    ///     which refuse a relayed change to that tool as a direct call is refused.
    func relayRefusal(
        of arguments: [String: Value],
        tool: String,
        offered: Set<String>,
        isRemote: Bool,
        switchedOff: Set<String> = []
    ) -> String? {
        guard let relay = relay(tool) else { return nil }
        do {
            let (targets, payload) = try relay.change(in: arguments)
            if let retired = targets.lazy.compactMap({ self.retirementRefusal(for: $0) }).first {
                throw EngineError(retired)
            }
            if let off = targets.lazy.compactMap({ self.switchedOffRefusal(for: $0, disabled: switchedOff) }).first {
                throw EngineError(off)
            }
            let unavailable = targets.filter { !offered.contains($0) }
            guard unavailable.isEmpty else {
                throw EngineError(
                    "This change needs \(unavailable.joined(separator: " and ")), which this client can't use now. "
                        + "Check the service, its changes switch, the tool's switch, and the access token."
                )
            }
            if isRemote, let refusal = targets.lazy.compactMap({ self.remoteRefusal(of: payload, tool: $0) }).first {
                throw EngineError(refusal)
            }
            return nil
        } catch {
            return "\(error) Nothing was changed."
        }
    }

    /// Asks the helper for what the engine offers. Returns whether it changed.
    @discardableResult
    func refresh(_ engine: String) async throws -> Bool {
        guard bundled.contains(engine) else { return false }
        let response = try await send(EngineRequest(operation: .list, engine: engine))
        guard let tools = response.tools else { throw EngineError("iMCP+ Helper listed no tools.") }
        let toolsChanged = lock.withLock {
            guard cache[engine] != tools else { return false }
            cache[engine] = tools
            built[engine] = nil
            return true
        }
        if toolsChanged, let data = try? JSONEncoder().encode(tools) {
            defaults.set(data, forKey: Self.cacheKey(engine))
        }
        // The tools work without the rest, so a failure here keeps what was known.
        guard let surface = try? await send(EngineRequest(operation: .surface, engine: engine)).surface else {
            return toolsChanged
        }
        let surfaceChanged = lock.withLock {
            guard surfaces[engine] != surface else { return false }
            surfaces[engine] = surface
            return true
        }
        if surfaceChanged, let data = try? JSONEncoder().encode(surface) {
            defaults.set(data, forKey: Self.surfaceKey(engine))
        }
        return toolsChanged || surfaceChanged
    }

    // MARK: - Prompts, resources, and completions

    /// The offers of every engine that a client with this access gets, each key once.
    private func offers(_ kind: KeyPath<EngineSurface, [EngineOffer]>, access: Access)
        -> [(engine: String, offer: EngineOffer)]
    {
        let known = lock.withLock { surfaces }
        var keys = Set<String>()
        return known.keys.sorted().flatMap { engine in
            (known[engine]?[keyPath: kind] ?? [])
                .filter { Self.allows($0.tools, access[engine]) && keys.insert($0.key).inserted }
                .map { (engine, $0) }
        }
    }

    /// Whether a client may have something that needs `required`: all of those tools,
    /// or, when it needs none in particular, any of the engine's tools.
    static func allows(_ required: [String], _ available: Set<String>?) -> Bool {
        guard let available, !available.isEmpty else { return false }
        return available.isSuperset(of: required)
    }

    func prompts(access: Access) -> [Prompt] {
        offers(\.prompts, access: access).compactMap { try? Self.decode(Prompt.self, from: $0.offer.entry) }
    }

    func resources(access: Access) -> [Resource] {
        offers(\.resources, access: access).compactMap { try? Self.decode(Resource.self, from: $0.offer.entry) }
    }

    func resourceTemplates(access: Access) -> [Resource.Template] {
        offers(\.templates, access: access).compactMap {
            try? Self.decode(Resource.Template.self, from: $0.offer.entry)
        }
    }

    func prompt(name: String, arguments: [String: String], access: Access) async throws -> GetPrompt.Result {
        guard let found = offers(\.prompts, access: access).first(where: { $0.offer.key == name }) else {
            throw MCPError.invalidParams("Prompt not found: \(name)")
        }
        let reply = try await reply(
            .getPrompt,
            engine: found.engine,
            params: ["name": .string(name), "arguments": .object(arguments.mapValues { .string($0) })]
        )
        return try Self.decode(GetPrompt.Result.self, from: reply)
    }

    func resource(uri: String, access: Access) async throws -> ReadResource.Result {
        func owner() -> String? {
            let known = lock.withLock { surfaces }
            return known.keys.sorted().first(where: { engine in
                guard let required = known[engine]?.requirement(forResource: uri) else { return false }
                return Self.allows(required, access[engine])
            })
        }
        var found = owner()
        // An updated engine gives its widget a new address, which the saved surface doesn't know
        // until iMCP asks the helper again, for example when the helper restarted after iMCP did.
        if found == nil {
            for engine in bundled.sorted() where Self.allows([], access[engine]) {
                _ = try? await refresh(engine)
            }
            found = owner()
        }
        guard let engine = found else { throw MCPError.invalidParams("Resource not found: \(uri)") }
        let reply = try await reply(.readResource, engine: engine, params: ["uri": .string(uri)])
        return try Self.decode(ReadResource.Result.self, from: reply)
    }

    /// Suggestions for an argument, or none when the client may not read the values.
    func complete(_ parameters: Complete.Parameters, access: Access) async throws -> Complete.Result {
        let nothing = Complete.Result(completion: .init(values: []))
        let found: (engine: String, offer: EngineOffer)?
        switch parameters.ref {
        case .prompt(let reference):
            found = offers(\.prompts, access: access).first { $0.offer.key == reference.name }
        case .resource(let reference):
            found = (offers(\.templates, access: access) + offers(\.resources, access: access))
                .first { $0.offer.key == reference.uri }
        }
        guard let found,
            let required = lock.withLock({ surfaces[found.engine]?.completions[parameters.argument.name] }),
            Self.allows([required], access[found.engine])
        else { return nothing }
        let params = try Self.decode(
            [String: Value].self,
            from: parameters
        )
        let reply = try await reply(.complete, engine: found.engine, params: params)
        return try Self.decode(Complete.Result.self, from: reply)
    }

    // MARK: - Results

    /// The result to give a client for a tool that passed on an engine's reply.
    static func callResult(from reply: ToolReply) -> CallTool.Result {
        let content = reply.content.map { block -> MCP.Tool.Content in
            if let decoded = try? decode(MCP.Tool.Content.self, from: block) { return decoded }
            // A kind of block that iMCP's MCP library doesn't know arrives as its JSON.
            let text = (try? JSONEncoder().encode(block)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            return .text(text: text, annotations: nil, _meta: nil)
        }
        return CallTool.Result(
            content: content,
            structuredContent: reply.structuredContent,
            isError: reply.isError,
            _meta: reply.meta.map { Metadata(additionalFields: $0) }
        )
    }

    private static func decode<Source: Encodable, Target: Decodable>(_ type: Target.Type, from source: Source)
        throws -> Target
    {
        try JSONDecoder().decode(type, from: try JSONEncoder().encode(source))
    }

    private static func cacheKey(_ engine: String) -> String { "engineTools.\(engine)" }

    private static func surfaceKey(_ engine: String) -> String { "engineSurface.\(engine)" }

    private func send(_ request: EngineRequest) async throws -> EngineResponse {
        guard let transport = lock.withLock({ transport }) else {
            throw EngineError("iMCP+ isn't connected to iMCP+ Helper yet.")
        }
        let response = try await transport(request)
        if let message = response.error { throw EngineError(message) }
        return response
    }

    private func reply(_ operation: EngineRequest.Operation, engine: String, params: [String: Value])
        async throws -> Value
    {
        let request = EngineRequest(operation: operation, engine: engine, params: params)
        guard let reply = try await send(request).reply else { throw EngineError("The engine returned no result.") }
        return reply
    }

    private func tool(for description: EngineTool, engine: String) -> Tool {
        let name = description.name
        // The helper validates nothing here: the engine checks its own arguments.
        let schema = Self.schema(from: description.inputSchema)
        return Tool(
            name: name,
            description: description.description,
            inputSchema: schema,
            rawInputSchema: description.inputSchema,
            annotations: .init(
                title: description.title,
                readOnlyHint: description.readOnly,
                destructiveHint: description.destructive,
                idempotentHint: description.idempotent,
                openWorldHint: description.openWorld
            ),
            meta: description.meta
        ) { [weak self] arguments in
            guard let self else { throw EngineError("The engine catalog is gone.") }
            let request = EngineRequest(operation: .call, engine: engine, tool: name, arguments: arguments)
            let interceptor = self.lock.withLock { self.interceptors[engine] }
            let call: @Sendable () async throws -> EngineResponse = {
                if let interceptor, let result = try await interceptor(name, arguments) {
                    return EngineResponse(result: result)
                }
                return try await self.send(request)
            }
            let response =
                if self.holdsApp(for: name, engine: engine, readOnly: description.readOnly),
                    let launcher = self.launcher, let app = Self.app(for: engine)
                {
                    try await launcher.withApp(app) { try await call() }
                } else {
                    try await call()
                }
            // A change that the engine writes into Notes' database uploads only after a nudge (see NotesUploadNudge).
            if engine == Self.notesEngine, !description.readOnly {
                NotesUploadNudge.shared.noteWritten(
                    ids: NotesUploadNudge.noteIDs(
                        in: [Value.object(arguments), response.result?.structuredContent ?? .null] as [Any],
                        keys: NotesUploadNudge.engineNoteKeys
                    )
                )
            }
            guard let result = response.result else { throw EngineError("The engine returned no result.") }
            // iMCP gives the client the engine's whole result, even one that reports an error.
            ToolCallContext.reply?.set(
                ToolReply(
                    content: result.content,
                    structuredContent: result.structuredContent,
                    meta: result.meta,
                    isError: result.isError
                )
            )
            return try Self.value(from: result)
        }
    }

    /// The schema as iMCP's type, for the parts of iMCP that read it. Clients get the engine's own schema.
    static func schema(from raw: Value) -> JSONSchema {
        guard let data = try? JSONEncoder().encode(raw),
            let schema = try? JSONDecoder().decode(JSONSchema.self, from: data)
        else { return .object(properties: [:]) }
        return schema
    }

    /// One value for an engine's result: an image, its structured content, or its text.
    static func value(from result: EngineResult) throws -> Value {
        let blocks = result.content.compactMap(\.objectValue)
        let text = blocks.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }
            .joined(separator: "\n")
        if result.isError {
            if !text.isEmpty { throw EngineError(text) }
            if let structured = result.structuredContent,
                let data = try? JSONEncoder().encode(structured)
            {
                throw EngineError(String(decoding: data, as: UTF8.self))
            }
            throw EngineError("The engine reported an error without a message.")
        }
        for block in blocks where block["type"]?.stringValue == "image" {
            if let encoded = block["data"]?.stringValue, let data = Data(base64Encoded: encoded),
                let mimeType = block["mimeType"]?.stringValue
            {
                return .data(mimeType: mimeType, data)
            }
        }
        if let structured = result.structuredContent { return structured }
        if blocks.count > 1, blocks.contains(where: { $0["type"]?.stringValue != "text" }) {
            return .array(result.content)
        }
        return .string(text)
    }
}

/// Carries persisted tool names over from the names iMCP offered engine tools under before.
///
/// No build bundles engines now, so no manifest supplies this map. It is the union of the
/// `formerNames` maps the last bundled manifests carried: the Reminders engine's 29 `remctl_`
/// names and the Notes and Mail engines' `notesctl_` and `mailctl_` names from `lib/tool_names.py`
/// in oliverames/imcp-engines (through dd9c075^, the last commit that assembled them).
/// A tool that was switched off, or allowed by a token, under its old name stays so under the
/// name iMCP offered the engine tool under after the rename. It never switches a tool on.
///
/// The move is naturally idempotent: no value in the map is also a key, so once no old name is
/// left it changes nothing. That matters because the hub can deliver another Mac's switches
/// after launch, so the move runs at launch and again when a synced value arrives, with no
/// run-once stamp that would skip the late arrival.
enum ToolNameMigration {
    /// The per-tool switches, as `ServerController` stores them: a JSON set of the names that are off.
    static let disabledToolsKey = RemindersMigration.disabledToolsKey

    /// For each name that iMCP offered for an engine tool before, the name that it offered after.
    static let renames: [String: String] = [
        "remctl_create_list": "reminders_create_list",
        "remctl_create_reminder": "reminders_create_reminder",
        "remctl_delete_reminder": "reminders_delete_reminder",
        "remctl_doctor": "reminders_doctor",
        "remctl_export_attachment": "reminders_export_attachment",
        "remctl_export_remctl_file": "reminders_export_file",
        "remctl_flagged": "reminders_flagged_numbered",
        "remctl_get_list": "reminders_get_list",
        "remctl_get_reminder": "reminders_get_reminder",
        "remctl_lists": "reminders_lists_numbered",
        "remctl_overdue": "reminders_overdue_numbered",
        "remctl_preview_smart_filter": "reminders_preview_smart_filter",
        "remctl_read": "reminders_read",
        "remctl_recently_deleted": "reminders_recently_deleted_numbered",
        "remctl_resolve_location": "reminders_geocode_address",
        "remctl_restore_reminder": "reminders_restore_reminder",
        "remctl_run": "reminders_run",
        "remctl_search": "reminders_search_numbered",
        "remctl_set_completion": "reminders_set_completion",
        "remctl_set_flagged": "reminders_set_flagged",
        "remctl_show_list": "reminders_show_list",
        "remctl_today": "reminders_today_numbered",
        "remctl_upcoming": "reminders_upcoming_numbered",
        "remctl_update_list": "reminders_update_list",
        "remctl_update_reminder": "reminders_update_reminder",
        "remctl_workspace_attach_image": "reminders_workspace_attach_image",
        "remctl_workspace_detail": "reminders_workspace_detail",
        "remctl_workspace_mutate": "reminders_workspace_mutate",
        "remctl_workspace_query": "reminders_workspace_query",
        "notesctl_accounts": "notes_account_identifiers",
        "notesctl_add_content": "notes_add_content",
        "notesctl_add_tags": "notes_add_tags",
        "notesctl_apply_batch": "notes_apply_batch",
        "notesctl_apply_change": "notes_apply_change",
        "notesctl_apply_delete_table_row": "notes_apply_delete_table_row",
        "notesctl_apply_drawing": "notes_apply_drawing",
        "notesctl_apply_edit": "notes_apply_edit",
        "notesctl_apply_prune_table": "notes_apply_prune_table",
        "notesctl_attach_file": "notes_attach_file",
        "notesctl_attachments": "notes_attachment_identifiers",
        "notesctl_capabilities": "notes_capabilities",
        "notesctl_check": "notes_check",
        "notesctl_checklist_add": "notes_checklist_add",
        "notesctl_cli": "notes_cli",
        "notesctl_create": "notes_create_from_blocks",
        "notesctl_create_with_attachment": "notes_create_with_attachment",
        "notesctl_delete_search": "notes_delete_search",
        "notesctl_doctor": "notes_doctor",
        "notesctl_export_notes": "notes_export_notes",
        "notesctl_fetch_image": "notes_fetch_image",
        "notesctl_folders": "notes_folder_identifiers",
        "notesctl_import_markdown": "notes_import_markdown",
        "notesctl_links": "notes_links",
        "notesctl_mkfolder": "notes_mkfolder",
        "notesctl_move": "notes_move_reviewed",
        "notesctl_open_link": "notes_open_link",
        "notesctl_pin": "notes_pin_by_uuid",
        "notesctl_preview_add_content": "notes_preview_add_content",
        "notesctl_preview_attach_file": "notes_preview_attach_file",
        "notesctl_preview_batch": "notes_preview_batch",
        "notesctl_preview_change": "notes_preview_change",
        "notesctl_preview_delete_table_row": "notes_preview_delete_table_row",
        "notesctl_preview_drawing": "notes_preview_drawing",
        "notesctl_preview_edit": "notes_preview_edit",
        "notesctl_preview_prune_table": "notes_preview_prune_table",
        "notesctl_preview_trash": "notes_preview_trash",
        "notesctl_read": "notes_read_command",
        "notesctl_recent": "notes_recent",
        "notesctl_remove_tags": "notes_remove_tags",
        "notesctl_reveal": "notes_reveal",
        "notesctl_run": "notes_run",
        "notesctl_save_attachment": "notes_save_to_downloads",
        "notesctl_save_search": "notes_save_search",
        "notesctl_saved_searches": "notes_saved_searches",
        "notesctl_search": "notes_search",
        "notesctl_show": "notes_read_blocks",
        "notesctl_table": "notes_decode_tables",
        "notesctl_tags": "notes_detected_tags",
        "notesctl_transcribe": "notes_transcribe",
        "notesctl_trash": "notes_trash",
        "notesctl_uncheck": "notes_uncheck",
        "notesctl_unpin": "notes_unpin",
        "notesctl_workspace_mutate": "notes_workspace_mutate",
        "notesctl_workspace_query": "notes_workspace_query",
        "mailctl_accounts": "mail_accounts",
        "mailctl_archive": "mail_archive",
        "mailctl_attachment_fetch": "mail_attachment_fetch",
        "mailctl_attachments": "mail_attachments",
        "mailctl_body": "mail_body",
        "mailctl_capabilities": "mail_capabilities",
        "mailctl_categories": "mail_categories",
        "mailctl_cli": "mail_cli",
        "mailctl_doctor": "mail_doctor",
        "mailctl_draft_create": "mail_draft_create",
        "mailctl_drafts": "mail_drafts",
        "mailctl_flag": "mail_flag",
        "mailctl_flagged": "mail_flagged",
        "mailctl_follow_up": "mail_follow_up",
        "mailctl_forward_draft": "mail_forward_draft",
        "mailctl_headers": "mail_headers",
        "mailctl_inbox": "mail_inbox",
        "mailctl_info": "mail_info",
        "mailctl_links": "mail_links",
        "mailctl_mailbox_create": "mail_mailbox_create",
        "mailctl_mailboxes": "mail_mailboxes",
        "mailctl_mark_read": "mail_mark_read",
        "mailctl_move": "mail_move",
        "mailctl_recent": "mail_recent",
        "mailctl_remind_me": "mail_remind_me",
        "mailctl_reply_draft": "mail_reply_draft",
        "mailctl_rule_set_enabled": "mail_rule_set_enabled",
        "mailctl_rules": "mail_rules",
        "mailctl_run": "mail_run",
        "mailctl_search": "mail_search",
        "mailctl_show": "mail_show",
        "mailctl_signatures": "mail_signatures",
        "mailctl_smart_mailboxes": "mail_smart_mailboxes",
        "mailctl_stats": "mail_stats",
        "mailctl_summaries": "mail_summaries",
        "mailctl_template_save": "mail_template_save",
        "mailctl_templates": "mail_templates",
        "mailctl_thread": "mail_thread",
        "mailctl_unread": "mail_unread",
        "mailctl_unsubscribe_info": "mail_unsubscribe_info",
        "mailctl_urgent": "mail_urgent",
    ]

    /// The name that iMCP offered an engine tool under after the rename, or the name itself.
    static func currentName(for name: String) -> String {
        renames[name] ?? name
    }

    /// The given tool names under the names that iMCP offered after the rename. Pure.
    static func renaming(_ names: Set<String>) -> Set<String> {
        Set(names.map(currentName(for:)))
    }

    /// Renames the stored switches. Returns each old name that it replaced, with its new name.
    @discardableResult
    static func migrateDisabledTools(defaults: UserDefaults = .standard) -> [String: String] {
        guard let data = defaults.data(forKey: disabledToolsKey),
            let stored = try? JSONDecoder().decode(Set<String>.self, from: data)
        else { return [:] }
        var moved: [String: String] = [:]
        for name in stored {
            let current = currentName(for: name)
            if current != name { moved[name] = current }
        }
        guard !moved.isEmpty, let encoded = try? JSONEncoder().encode(renaming(stored)) else {
            return [:]
        }
        defaults.set(encoded, forKey: disabledToolsKey)
        // Update the hub sync baseline in place without touching its timestamp or unsent set,
        // so this Mac doesn't mistake the launch-time rename for a local edit and clobber a newer remote value.
        if let stateData = defaults.data(forKey: HubSettingsState.defaultsKey),
            var hubState = try? JSONDecoder().decode(HubSettingsState.self, from: stateData),
            hubState.values[disabledToolsKey] != nil,
            let encodedValue = SyncedSettings.encode(encoded)
        {
            hubState.values[disabledToolsKey] = .some(encodedValue)
            if let updatedState = try? JSONEncoder().encode(hubState) {
                defaults.set(updatedState, forKey: HubSettingsState.defaultsKey)
            }
        }
        return moved
    }

    /// The given stored switches with former names renamed, or the data unchanged when it
    /// holds no former name (or isn't a JSON set of names, which the caller stores as it was).
    static func renamingDisabledTools(_ data: Data) -> Data {
        guard let stored = try? JSONDecoder().decode(Set<String>.self, from: data)
        else { return data }
        let renamed = renaming(stored)
        guard renamed != stored, let encoded = try? JSONEncoder().encode(renamed) else { return data }
        return encoded
    }
}
