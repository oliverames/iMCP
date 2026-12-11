import CryptoKit
import Foundation
import MCP
import os

/// Views that iMCP's own tools show their results in, for clients that support MCP Apps.
///
/// Each widget is an HTML file in the app's resources. Its address carries a digest of the file,
/// because clients keep a widget by its address; an older address still gets the current file.
enum AppWidget: String, CaseIterable, Sendable {
    /// Results drawn like the Apple apps: a note, calendar events, contacts, or weather.
    /// The result's `_meta[viewKey]` names the kind; the view reads the same JSON text that the model gets.
    case view = "imcp-view"

    static let mimeType = "text/html;profile=mcp-app"
    /// The `_meta` key that names the kind of result, such as `note` or `events`.
    static let viewKey = "imcp/view"
    private static let scheme = "ui://imcp/"

    /// The widgets' loaded files and addresses, kept for the process: a bundle
    /// resource cannot change while the app runs, and listing tools asks for the
    /// address of every tool, so reading and hashing the file each time would
    /// re-read the whole widget per tool per list.
    private struct LoadedWidgets {
        var html: [String: String] = [:]
        var uri: [String: String] = [:]
    }

    private static let loaded = OSAllocatedUnfairLock<LoadedWidgets>(initialState: LoadedWidgets())

    var html: String? {
        Self.loaded.withLock { Self.html(named: rawValue, state: &$0) }
    }

    var uri: String {
        Self.loaded.withLock { state in
            if let uri = state.uri[rawValue] { return uri }
            let digest =
                Self.html(named: rawValue, state: &state).map {
                    SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()
                } ?? ""
            let uri = Self.scheme + rawValue + "-" + digest.prefix(12) + ".html"
            state.uri[rawValue] = uri
            return uri
        }
    }

    /// The named widget's file, loading and keeping it in `state` on first use.
    /// Call with the lock held, through ``loaded``.
    private static func html(named name: String, state: inout LoadedWidgets) -> String? {
        if let html = state.html[name] { return html }
        guard let url = Bundle.main.url(forResource: name, withExtension: "html"),
            let html = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        state.html[name] = html
        return html
    }

    /// The widget at `uri`, at this address or an earlier one.
    init?(uri: String) {
        guard uri.hasPrefix(Self.scheme), uri.hasSuffix(".html") else { return nil }
        let name = uri.dropFirst(Self.scheme.count).dropLast(".html".count)
        guard let widget = Self.allCases.first(where: { name == $0.rawValue || name.hasPrefix($0.rawValue + "-") })
        else { return nil }
        self = widget
    }

    /// The `_meta` of a tool whose results this widget shows as `kind`.
    func toolMeta(kind: String) -> [String: Value] {
        let uri = uri
        return [
            "ui": ["resourceUri": .string(uri)],
            "ui/resourceUri": .string(uri),
            "openai/outputTemplate": .string(uri),
            Self.viewKey: .string(kind),
        ]
    }

    /// The `_meta` key of data that only the view reads, such as calendar colors.
    static let viewDataKey = "imcp/viewData"

    /// The kind of view for a tool that names none, or `nil` for one whose result the view can't show,
    /// such as an image or a recording.
    static func kind(forTool name: String) -> String? {
        let binary = [
            "capture_", "photo", "_audio_fetch", "messages_attachment_read", "mail_attachment_fetch",
            "notes_attachment_image", "notes_attachment_bytes", "maps_generate", "files_read",
        ]
        if binary.contains(where: { name.hasPrefix($0) || name.hasSuffix($0) || name == $0 }) { return nil }
        switch name {
        case "messages_chats": return "messages-chats"
        case "messages_fetch": return "messages-thread"
        case "messages_send": return "messages-sent"
        case "notes_get", "notes_create", "notes_create_markdown", "notes_update", "notes_append", "notes_append_rich",
            "notes_edit", "notes_checklist", "notes_table", "notes_tags", "notes_pin", "notes_link",
            "notes_add_attachment":
            return "note"
        case "mail_messages_search", "mail_inbox", "mail_search", "mail_recent", "mail_unread", "mail_flagged",
            "mail_urgent", "mail_thread", "mail_drafts", "mail_follow_up", "mail_summaries",
            "mail_messages_flagged", "mail_messages_urgent", "mail_messages_follow_up",
            "mail_messages_in_mailbox", "mail_messages_high_impact", "mail_messages_send_later",
            "mail_messages_events", "mail_remind_me_list":
            return "mail-list"
        case "mail_messages_read", "mail_show", "mail_body", "mail_info", "mail_headers", "mail_links",
            "mail_unsubscribe_info", "mail_messages_headers", "mail_messages_body", "mail_messages_links",
            "mail_messages_attachments", "mail_messages_unsubscribe_info":
            return "mail-message"
        case "mail_draft_create", "mail_reply_draft", "mail_forward_draft": return "mail-draft"
        // The retired engine names (`mail_doctor`, `mail_capabilities`, `mail_cli`, `mail_run`) have no case:
        // EngineCatalog refuses them, and their native replacements draw their own cards (`mail_status` below).
        case "mail_status", "mail_index_schema": return "mail-checks"
        case "mail_rules", "mail_rules_list": return "collection:Rules"
        case "mail_signatures", "mail_signatures_list": return "collection:Signatures"
        case "mail_templates", "mail_templates_list": return "collection:Templates"
        case "mail_categories": return "collection:Categories"
        case "mail_smart_mailboxes", "mail_smart_mailboxes_list": return "collection:Smart Mailboxes"
        case "mail_attachments": return "collection:Attachments"
        case "mail_vips_list": return "collection:VIPs"
        case "mail_senders_list": return "collection:Senders"
        case "mail_businesses_list": return "collection:Businesses"
        case "mail_flags_list": return "collection:Flags"
        case "mail_mailbox_create", "mail_mailboxes_create": return "done:Mailbox Created"
        case "maps_search", "maps_explore", "location_geocode": return "maps-places"
        case "maps_directions", "maps_eta": return "maps-trip"
        case "location_current", "device_location": return "location"
        case "device_status": return "collection:Device Status"
        case "device_motion_activity": return "collection:Motion Activity"
        case "music_now_playing": return "music-now"
        case "music_catalog_search", "music_playlist_tracks": return "music-items"
        case "music_playlists_list": return "music-playlists"
        case "phone_calls_fetch": return "phone-calls"
        case "voicemails_fetch": return "voicemails"
        case "voice_memos_fetch": return "voice-memos"
        case "shortcuts_list": return "shortcuts"
        case "safari_tabs_list", "safari_cloud_tabs": return "safari-tabs"
        case "safari_history_search", "safari_reading_list", "safari_bookmarks_search": return "safari-pages"
        case "reminders_today", "reminders_overdue", "reminders_upcoming", "reminders_fetch", "reminders_search",
            "reminders_recently_deleted", "reminders_get", "reminders_subtasks", "reminders_create", "reminders_update",
            "reminders_complete", "reminders_flag", "reminders_restore", "reminders_delete_batch",
            "reminders_flagged", "reminders_urgent", "reminders_attachments", "reminders_smart_list_items",
            "reminders_smart_filter_preview":
            return "reminders"
        case "reminders_lists", "reminders_lists_get": return "reminder-lists"
        case "calendars_list": return "calendars"
        case "contacts_list", "contacts_create", "contacts_update": return "contacts"
        case "events_create", "events_update": return "events"
        case "location_reverse-geocode": return "maps-places"
        case "notes_list_recent", "notes_selected", "notes_recent_changes", "notes_query_workspace":
            return "notes-list"
        case "notes_folders": return "notes-folders"
        case "files_list", "files_search": return "files"
        case "accessories_list": return "home-accessories"
        case "mail_archive", "mail_move", "mail_flag", "mail_mark_read", "mail_rule_set_enabled",
            "mail_template_save", "mail_template_delete", "mail_messages_open", "mail_messages_archive",
            "mail_messages_move", "mail_messages_flag", "mail_messages_mark_read":
            return "mail-change"
        case "weather_minute": return "weather-minute"
        case "homes_list": return "home-homes"
        case "rooms_list": return "home-rooms"
        case "scenes_list": return "home-scenes"
        case "shortcuts_folders": return "shortcut-folders"
        case "mail_accounts", "mail_accounts_list": return "mail-accounts"
        case "zones_list": return "home-zones"
        case "automations_list": return "home-automations"
        case "health_statistics": return "health-stats"
        case "workouts_fetch": return "workouts"
        case "health_fetch": return "health-samples"
        case "safari_bookmark_folders": return "safari-folders"
        case "mail_stats", "mail_store_stats": return "mail-stats"
        case "mail_mailboxes_list", "mail_mailboxes": return "mail-mailboxes"
        case "files_roots": return "files-roots"
        case "messages_tapback_types": return "messages-tapbacks"
        case "events_delete": return "done:Event Deleted"
        case "music_control": return "done:Music Updated"
        case "music_playlist_create": return "done:Playlist Created"
        case "music_playlist_add_tracks": return "done:Added to Playlist"
        case "music_playlist_remove_tracks": return "done:Removed from Playlist"
        case "safari_open_url": return "done:Opened in Safari"
        case "safari_close_tab": return "done:Tab Closed"
        case "safari_reading_list_add": return "done:Added to Reading List"
        case "safari_cloud_tabs_open": return "done:Tabs Opened"
        case "shortcuts_run": return "done:Shortcut Ran"
        case "shortcuts_view": return "done:Opened in Shortcuts"
        case "files_write": return "done:File Saved"
        case "files_append": return "done:Added to File"
        case "files_move": return "done:Moved"
        case "files_copy": return "done:Copied"
        case "files_mkdir": return "done:Folder Created"
        case "files_trash": return "done:Moved to Trash"
        case "voice_memo_rename": return "done:Recording Renamed"
        case "mail_compose": return "done:New Message Opened in Mail"
        case "utilities_beep": return "done:Sound Played"
        case "voice_memo_transcript_fetch", "voicemail_transcript_fetch", "notes_stored_transcript",
            "notes_transcribe_audio":
            return "transcript"
        case "messages_attachments": return "messages-attachments"
        case "phone_call": return "done:Call Requested"
        case "notes_stats": return "notes-stats"
        case "notes_accounts": return "notes-accounts"
        case "notes_smart_folders": return "notes-smart-folders"
        case "notes_folder_tree": return "notes-tree"
        case "notes_default_location": return "notes-default"
        case "notes_read": return "note"
        case "notes_fetch": return "notes-list"
        case "notes_attachments": return "notes-attachments"
        case "messages_send_attachment": return "messages-sent"
        case "reminders_groups": return "collection:List Groups"
        case "reminders_smart_lists": return "collection:Smart Lists"
        case "reminders_templates": return "collection:Templates"
        case "reminders_sections": return "collection:Sections"
        case "reminders_sharees": return "collection:Shared With"
        case "reminders_tags": return "collection:Tags"
        case "reminders_list_icons": return "collection:List Icons"
        case "reminders_list_pin": return "collection:List Pinned"
        case "reminders_list_sharing": return "collection:Sharing Updated"
        case "reminders_list_appearance": return "collection:List Appearance"
        case "reminders_get_private": return "collection:Reminder"
        case "notes_native_tags": return "collection:Tags"
        case "notes_paragraph_links": return "collection:Paragraph Links"
        case "notes_paragraph_link": return "collection:Paragraph Link"
        case "notes_list_attachments": return "notes-attachments"
        case "reminders_move": return "done:Reminder Moved"
        case "reminders_assign": return "done:Assigned"
        case "reminders_early_reminder": return "done:Early Reminder Updated"
        case "reminders_messaging_contact": return "done:Messaging Contact Updated"
        case "reminders_attachment_add": return "done:Image Attached"
        case "reminders_export": return "document-text"
        case "reminders_import": return "collection:Imported"
        case "reminders_stats": return "reminders-stats"
        case "notes_status", "notes_paragraph_link_status": return "notes-status"
        case "reminders_status": return "reminders-status"
        case "notes_structure": return "notes-structure"
        case "messages_export": return "document-text"
        case "notes_markdown": return "note"
        case "reminders_resolve_location": return "resolved-place"
        case "files_stat": return "file-info"
        case "reminders_add_link": return "done:Link Added"
        case "reminders_delete": return "done:Reminder Deleted"
        case "reminders_show": return "done:Opened in Reminders"
        case "reminders_lists_create": return "done:List Created"
        case "reminders_lists_delete": return "done:List Deleted"
        case "reminders_lists_rename": return "done:List Renamed"
        case "reminders_lists_update": return "done:List Updated"
        case "notes_attach_clipboard": return "done:Clipboard Attached"
        case "notes_delete": return "done:Note Deleted"
        case "notes_batch_delete": return "done:Notes Deleted"
        case "notes_move": return "done:Note Moved"
        case "notes_batch_move": return "done:Notes Moved"
        case "notes_create_folder": return "done:Folder Created"
        case "notes_rename_folder": return "done:Folder Renamed"
        case "notes_delete_folder": return "done:Folder Deleted"
        case "notes_show", "notes_show_account", "notes_show_folder", "notes_show_attachment":
            return "done:Opened in Notes"
        case "notes_export": return "done:Note Exported"
        case "notes_export_to_downloads": return "done:Notes Exported"
        case "notes_deep_link": return "collection:Note Link"
        case "notes_list_links": return "collection:Links"
        case "notes_recover": return "done:Note Recovered"
        case "notes_list_drawings": return "collection:Drawings"
        case "notes_list_tables": return "collection:Tables"
        case "notes_save_attachment": return "done:Attachment Saved"
        case "notes_mutate_workspace": return "done:Change Applied"
        case "notes_list_saved_searches": return "collection:Saved Searches"
        case "notes_save_saved_search": return "done:Search Saved"
        case "notes_delete_saved_search": return "done:Saved Search Deleted"
        case "notes_list_templates": return "collection:Templates"
        case "notes_template", "notes_validate_template": return "collection:Template"
        case "notes_save_template": return "done:Template Saved"
        case "notes_delete_template": return "done:Template Deleted"
        case "notes_create_smart_folder": return "done:Smart Folder Created"
        case "notes_delete_smart_folder": return "done:Smart Folder Deleted"
        case "notes_sync_nudge": return "done:Sync Started"
        case "notes_sync_push": return "done:Notes Relaunched"
        case "terminal_discover", "terminal_add_tool": return "auto"
        case _ where name.hasPrefix("terminal_"): return "terminal"
        default: return "auto"
        }
    }

    /// The setting that shows result cards only for changes the card draws, such as a new note
    /// or a sent message. Reads, which the model often makes for itself while researching, come back
    /// as text alone, and so do changes the card could only list as fields, such as a file written.
    /// Off unless the person turns it on.
    static let changesOnlyKey = "resultCardsChangesOnly"

    /// The kind of view for a result that gets no card. The view draws nothing for it,
    /// for a client that still has a tool list from before the setting changed.
    static let hiddenKind = "none"

    /// A view-data flag a tool sets when this call gets no card, though the tool's others may:
    /// a read action of a tool that also makes changes, while cards are shown for changes only.
    static let hideCardKey = "hideCard"

    /// The `_meta` keys that point a client at the widget.
    private static let widgetKeys: Set<String> = ["ui", "ui/resourceUri", "openai/outputTemplate"]

    /// Whether clients get a card for `tool`'s results. With cards for changes only, a tool gets one when it
    /// changes something (a tool that doesn't say it only reads counts as a change) and its card draws the change
    /// itself: a kind of its own, or a widget of its own. The general field list (`auto`) isn't one.
    static func showsCard(for tool: Tool, defaults: UserDefaults = .standard) -> Bool {
        guard defaults.bool(forKey: changesOnlyKey) else { return true }
        // A reviewed preview, such as notes_preview_edit, only reads, but its card carries the button that applies it.
        guard tool.annotations.readOnlyHint != true || tool.name.contains("_preview_") else { return false }
        if tool.meta?["ui"] != nil, tool.meta?[viewKey] == nil { return true }
        let kind = tool.meta?[viewKey]?.stringValue ?? kind(forTool: tool.name)
        return kind != nil && kind != "auto"
    }

    /// The tool's `tools/list` entry: with the view's `_meta` when its results get a card, without any widget otherwise.
    static func listing(of tool: Tool, defaults: UserDefaults = .standard) throws -> MCP.Tool {
        guard showsCard(for: tool, defaults: defaults) else {
            return try tool.listing(extraMeta: [:], removing: widgetKeys)
        }
        return try tool.listing(extraMeta: defaultToolMeta(for: tool))
    }

    /// The view's `_meta` for a tool that has no widget of its own, or none.
    static func defaultToolMeta(for tool: Tool) -> [String: Value] {
        guard tool.meta?["ui"] == nil, let kind = kind(forTool: tool.name) else { return [:] }
        return view.toolMeta(kind: kind)
    }

    /// The `_meta` of a result of `tool`: what kind of result it is, and any data the tool left for the view.
    static func resultMeta(
        for tool: Tool,
        viewData: [String: Value] = [:],
        defaults: UserDefaults = .standard
    ) -> Metadata? {
        guard showsCard(for: tool, defaults: defaults), viewData[hideCardKey] != .bool(true) else {
            return tool.meta?["ui"] != nil || defaultToolMeta(for: tool)[viewKey] != nil
                ? Metadata(additionalFields: [viewKey: .string(hiddenKind)]) : nil
        }
        guard let kind = tool.meta?[viewKey] ?? defaultToolMeta(for: tool)[viewKey] else { return nil }
        var fields: [String: Value] = [viewKey: kind]
        if !viewData.isEmpty { fields[viewDataKey] = .object(viewData.filter { $0.key != hideCardKey }) }
        return Metadata(additionalFields: fields)
    }

    /// `result` with the view's `_meta` added, for a tool whose result comes whole from an engine.
    static func addingViewMeta(to result: CallTool.Result, for tool: Tool) -> CallTool.Result {
        guard let added = resultMeta(for: tool) else { return result }
        var result = result
        var fields = result._meta?.fields ?? [:]
        for (key, value) in added.fields where fields[key] == nil { fields[key] = value }
        result._meta = Metadata(additionalFields: fields)
        return result
    }

    /// The widget's `resources/list` entry.
    var resource: Resource {
        Resource(
            name: "imcp-" + rawValue,
            uri: uri,
            title: "iMCP",
            mimeType: Self.mimeType,
            _meta: Metadata(additionalFields: ["ui": Self.policy])
        )
    }

    /// The widget's contents for `resources/read`.
    func contents(for requested: String) -> ReadResource.Result? {
        guard let html else { return nil }
        return ReadResource.Result(contents: [
            .text(html, uri: requested, mimeType: Self.mimeType, _meta: Metadata(additionalFields: ["ui": Self.policy]))
        ])
    }

    /// No network access, and no outside files but Apple Music artwork. The card draws its own border.
    private static let policy: Value = [
        "prefersBorder": false,
        "csp": [
            "connectDomains": [],
            "resourceDomains": [
                "https://*.mzstatic.com", "https://is1-ssl.mzstatic.com", "https://is2-ssl.mzstatic.com",
                "https://is3-ssl.mzstatic.com", "https://is4-ssl.mzstatic.com", "https://is5-ssl.mzstatic.com",
            ],
        ],
    ]
}
