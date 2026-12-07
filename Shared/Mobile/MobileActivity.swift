import Foundation

// Activity history events synced from the Mac to a paired iPhone or iPad.
// This file uses only Foundation, so the Mac app, the iOS app, and tests compile it.

enum MobileActivityLink {
    static let syncTool = "activity_sync"
}

/// One MCP tool call recorded on the Mac and synced to paired iOS devices.
struct MobileActivityEvent: Codable, Equatable, Identifiable, Sendable {
    enum Outcome: String, Codable, CaseIterable, Sendable {
        case succeeded
        case failed
        case denied
    }

    var id: UUID
    var sequence: Int64
    var timestamp: Date
    var clientName: String
    var serviceName: String
    var toolName: String
    /// The tool's name as people read it, such as "Create Note". Absent in events from older Macs.
    var toolTitle: String?
    var isWrite: Bool
    var outcome: Outcome
    var detail: String?
    var durationMs: Int

    init(
        id: UUID = UUID(),
        sequence: Int64 = 0,
        timestamp: Date = Date(),
        clientName: String,
        serviceName: String,
        toolName: String,
        toolTitle: String? = nil,
        isWrite: Bool,
        outcome: Outcome,
        detail: String? = nil,
        durationMs: Int = 0
    ) {
        self.id = id
        self.sequence = sequence
        self.timestamp = timestamp
        self.clientName = clientName
        self.serviceName = serviceName
        self.toolName = toolName
        self.toolTitle = toolTitle
        self.isWrite = isWrite
        self.outcome = outcome
        self.detail = detail
        self.durationMs = durationMs
    }
}

extension MobileActivityEvent {
    /// The tool's name for people: its title, or one made from its identifier.
    var displayTitle: String {
        if let toolTitle, !toolTitle.isEmpty { return toolTitle }
        return Self.title(fromToolName: toolName)
    }

    /// "notes_apply_edit" becomes "Notes Apply Edit".
    static func title(fromToolName name: String) -> String {
        name.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "." })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

struct MobileActivitySyncRequest: Codable, Equatable, Sendable {
    var events: [MobileActivityEvent]
}

struct MobileActivitySyncResponse: Codable, Equatable, Sendable {
    var ackedSequence: Int64
}
