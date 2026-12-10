import MCP
import XCTest

final class NativeOffersTests: XCTestCase {
    // MARK: - NotesOffers

    func testNotesPromptsAndNeeds() {
        let names = Set(NotesOffers.prompts.map(\.prompt.name))
        XCTAssertEqual(names, ["triage-recent", "summarize-note", "compose-note"])
        XCTAssertEqual(NotesOffers.promptNeeds("triage-recent"), ["notes_recent_changes", "notes_read"])
        XCTAssertEqual(NotesOffers.promptNeeds("summarize-note"), ["notes_read"])
        XCTAssertEqual(NotesOffers.promptNeeds("compose-note"), ["notes_create_markdown"])
        XCTAssertNil(NotesOffers.promptNeeds("unknown-prompt"))

        let triage = NotesOffers.promptResult(name: "triage-recent", arguments: ["days": "14", "folder": "Work"])
        XCTAssertNotNil(triage)
        XCTAssertEqual(triage?.messages.count, 1)

        let summarize = NotesOffers.promptResult(name: "summarize-note", arguments: ["note": "abc-123"])
        XCTAssertNotNil(summarize)

        let compose = NotesOffers.promptResult(
            name: "compose-note",
            arguments: ["topic": "Release Plan", "folder": "Projects", "account": "iCloud", "tags": "#work"]
        )
        XCTAssertNotNil(compose)
        XCTAssertNil(NotesOffers.promptResult(name: "nope", arguments: [:]))
    }

    func testNotesResourceURIsAndTemplates() {
        XCTAssertEqual(Set(NotesOffers.resources.map(\.resource.uri)), ["notesctl://folders", "notesctl://doctor"])
        XCTAssertEqual(
            Set(NotesOffers.resourceTemplates.map(\.template.uriTemplate)),
            ["notesctl://note/{identifier}", "notesctl://folder/{identifier}"]
        )

        XCTAssertEqual(NotesOffers.resourceKind(for: "notesctl://folders"), .folders)
        XCTAssertEqual(NotesOffers.resourceKind(for: "notesctl://doctor"), .doctor)
        XCTAssertEqual(NotesOffers.resourceKind(for: "notesctl://note/NOTE-1"), .note(identifier: "NOTE-1"))
        XCTAssertEqual(NotesOffers.resourceKind(for: "notesctl://folder/F%201"), .folder(identifier: "F 1"))
        XCTAssertNil(NotesOffers.resourceKind(for: "notesctl://note/"))
        XCTAssertNil(NotesOffers.resourceKind(for: "notesctl://note/a/b"))
        XCTAssertNil(NotesOffers.resourceKind(for: "mailctl://accounts"))

        XCTAssertEqual(NotesOffers.ResourceKind.folders.requiredTool, "notes_folders")
        XCTAssertEqual(NotesOffers.ResourceKind.doctor.requiredTool, "notes_status")
        XCTAssertEqual(NotesOffers.ResourceKind.note(identifier: "N1").requiredTool, "notes_read")
        XCTAssertEqual(NotesOffers.ResourceKind.note(identifier: "N1").toolArguments, ["id": .string("N1")])
        XCTAssertEqual(NotesOffers.ResourceKind.folder(identifier: "42").requiredTool, "notes_query_workspace")
        XCTAssertEqual(
            NotesOffers.ResourceKind.folder(identifier: "42").toolArguments,
            ["operation": .string("list"), "view": .string("folder"), "folderId": .int(42)]
        )
        XCTAssertEqual(NotesOffers.ResourceKind.folder(identifier: "Work").requiredTool, "notes_fetch")
        XCTAssertEqual(
            NotesOffers.ResourceKind.folder(identifier: "Work").toolArguments,
            ["folder": .string("Work")]
        )
    }

    func testNotesCompletionsRoutingAndExtraction() {
        let promptRef = CompletionReference.prompt(Prompt.Reference(name: "compose-note"))
        XCTAssertEqual(NotesOffers.completionTool(for: promptRef, argumentName: "folder"), "notes_folders")
        XCTAssertEqual(NotesOffers.completionTool(for: promptRef, argumentName: "parent"), "notes_folders")
        XCTAssertEqual(NotesOffers.completionTool(for: promptRef, argumentName: "account"), "notes_accounts")
        XCTAssertEqual(NotesOffers.completionTool(for: promptRef, argumentName: "tag"), "notes_tags")
        XCTAssertEqual(NotesOffers.completionTool(for: promptRef, argumentName: "tags"), "notes_tags")
        XCTAssertNil(NotesOffers.completionTool(for: promptRef, argumentName: "topic"))

        let unknownRef = CompletionReference.prompt(Prompt.Reference(name: "daily_review"))
        XCTAssertNil(NotesOffers.completionTool(for: unknownRef, argumentName: "folder"))

        let folderTemplateRef = CompletionReference.resource(ResourceReference(uri: NotesOffers.folderTemplate))
        XCTAssertEqual(
            NotesOffers.completionTool(for: folderTemplateRef, argumentName: "identifier"),
            "notes_folders"
        )

        let foldersValue: Value = .object([
            "itemListElement": .array([
                .object(["name": .string("Work"), "identifier": .string("f1")]),
                .object(["name": .string("Workshop"), "identifier": .string("f2")]),
                .object(["name": .string("Personal"), "identifier": .string("f3")]),
                .object(["name": .string("Work"), "identifier": .string("f4")]),
            ])
        ])
        let matched = NotesOffers.extractCompletions(from: foldersValue, for: "folder", prefix: "wo")
        XCTAssertEqual(matched.completion.values, ["Work", "Workshop"])
        XCTAssertEqual(matched.completion.total, 2)
        XCTAssertEqual(matched.completion.hasMore, false)

        let tagsValue: Value = .object([
            "itemListElement": .array([
                .object(["tag": .string("#urgent")]),
                .object(["tag": .string("#update")]),
                .object(["tag": .string("#home")]),
            ])
        ])
        let tagResult = NotesOffers.extractCompletions(from: tagsValue, for: "tags", prefix: "#u", limit: 1)
        XCTAssertEqual(tagResult.completion.values, ["#update"])
        XCTAssertEqual(tagResult.completion.total, 2)
        XCTAssertEqual(tagResult.completion.hasMore, true)
    }

    // MARK: - MailOffers

    func testMailPromptsAndNeeds() {
        let names = Set(MailOffers.prompts.map(\.prompt.name))
        XCTAssertEqual(names, ["triage_inbox", "draft_reply"])
        XCTAssertEqual(
            MailOffers.promptNeeds("triage_inbox"),
            ["mail_inbox", "mail_messages_urgent", "mail_messages_follow_up"]
        )
        XCTAssertEqual(MailOffers.promptNeeds("draft_reply"), ["mail_thread", "mail_reply_draft"])
        XCTAssertNil(MailOffers.promptNeeds("triage-recent"))

        let triage = MailOffers.promptResult(name: "triage_inbox", arguments: ["account": "Work", "limit": "15"])
        XCTAssertNotNil(triage)
        XCTAssertEqual(triage?.messages.count, 1)

        let reply = MailOffers.promptResult(
            name: "draft_reply",
            arguments: ["message_id": "42", "tone": "concise", "instructions": "Confirm Tuesday"]
        )
        XCTAssertNotNil(reply)
        XCTAssertNil(MailOffers.promptResult(name: "nope", arguments: [:]))
    }

    func testMailResourceURIsAndTemplates() {
        XCTAssertEqual(
            Set(MailOffers.resources.map(\.resource.uri)),
            ["mailctl://accounts", "mailctl://mailboxes", "mailctl://templates"]
        )
        XCTAssertEqual(
            Set(MailOffers.resourceTemplates.map(\.template.uriTemplate)),
            ["mailctl://message/{identifier}"]
        )

        XCTAssertEqual(MailOffers.resourceKind(for: "mailctl://accounts"), .accounts)
        XCTAssertEqual(MailOffers.resourceKind(for: "mailctl://mailboxes"), .mailboxes)
        XCTAssertEqual(MailOffers.resourceKind(for: "mailctl://templates"), .templates)
        XCTAssertEqual(MailOffers.resourceKind(for: "mailctl://message/9876"), .message(identifier: "9876"))
        XCTAssertNil(MailOffers.resourceKind(for: "mailctl://message/"))
        XCTAssertNil(MailOffers.resourceKind(for: "mailctl://message/1/2"))
        XCTAssertNil(MailOffers.resourceKind(for: "notesctl://folders"))

        XCTAssertEqual(MailOffers.ResourceKind.accounts.requiredTool, "mail_accounts_list")
        XCTAssertEqual(MailOffers.ResourceKind.mailboxes.requiredTool, "mail_mailboxes_list")
        XCTAssertEqual(MailOffers.ResourceKind.templates.requiredTool, "mail_templates_list")
        XCTAssertEqual(MailOffers.ResourceKind.message(identifier: "9876").requiredTool, "mail_show")
        XCTAssertEqual(
            MailOffers.ResourceKind.message(identifier: "9876").toolArguments,
            ["id": .string("9876")]
        )
    }
}
