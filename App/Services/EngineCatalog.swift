import Foundation
import MCP

/// Refusal maps for retired external engine tools and local-only companion checks.
///
/// Notes, Mail, and Reminders are native in iMCP+, and no build bundles external engines anymore.
/// Keeping the retirement maps lets clients holding an old tool name receive the native replacements
/// instead of a generic unknown-tool error.
final class EngineCatalog: @unchecked Sendable {
    static let shared = EngineCatalog()

    static let notesEngine = "notes"
    static let remindersEngine = "reminders"

    init() {}

    /// The Reminders engine's tools, retired with the engine in M8.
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

    /// The Mail engine's retired tools, each naming the native tools that replace it.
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

    /// Why a call to `notes_delete_folder` is refused, or `nil` for other tools.
    func engineGatedRefusal(for tool: String) -> String? {
        guard tool == "notes_delete_folder" else { return nil }
        return "notes_delete_folder isn't available in iMCP+: "
            + "Notes' scripting can't delete an iCloud folder. "
            + "Nothing was changed. Delete the folder in the Notes app, moving its notes out first."
    }

    /// Why a call to this tool is refused because the tool is retired, or `nil` if it isn't.
    func retirementRefusal(for tool: String) -> String? {
        if let replacement = Self.retiredNotesTools[tool]
            ?? Self.retiredMailTools[tool] ?? Self.retiredRemindersTools[tool]
        {
            guard replacement != [tool] else { return nil }
            return EngineRetirement(tool: tool, replacement: replacement).refusal
        }
        return nil
    }

    /// Why a client on another device can't make this call, or `nil` if it can.
    func remoteRefusal(of arguments: [String: Value], tool: String) -> String? {
        if EngineCompanions.localOnly.contains(tool) {
            return "A client on another device can't use \(tool), which \(EngineCompanions.localOnlyReason(tool))."
        }
        return nil
    }
}

/// Carries persisted tool names over from the names iMCP offered engine tools under before.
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
