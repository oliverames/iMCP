import AppKit
import Foundation

/// One Mail account as scripting reports it.
struct MailScriptAccount: Sendable, Equatable {
    static let fieldCount = 4

    let name: String
    let id: String
    let addresses: [String]
    let accountType: String

    /// Reads the `listAccounts` handler's flat answer: name, id, addresses
    /// joined by newlines, and account type, per account.
    static func list(from fields: [String]) throws -> [MailScriptAccount] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected account answer")
        }
        var accounts: [MailScriptAccount] = []
        for start in stride(from: 0, to: fields.count, by: fieldCount) {
            var addresses: [String] = []
            for piece in fields[start + 2].split(separator: "\n", omittingEmptySubsequences: false) {
                if !piece.isEmpty {
                    addresses.append(String(piece))
                }
            }
            accounts.append(
                MailScriptAccount(
                    name: fields[start],
                    id: fields[start + 1],
                    addresses: addresses,
                    accountType: fields[start + 3]
                )
            )
        }
        return accounts
    }
}

/// Mapping index accounts onto scripting accounts, and caller tokens onto either.
enum MailScriptAccounts {
    /// The synthetic account name for local mailboxes that belong to no Mail
    /// account (Mail keeps them on `application "Mail"` top-level `mailboxes`).
    static let onMyMacName = "On My Mac"
    static let onMyMacAccount = MailScriptAccount(
        name: onMyMacName,
        id: "local",
        addresses: [],
        accountType: "local"
    )

    static func isOnMyMac(_ token: String?) -> Bool {
        guard let token else { return false }
        let lowered = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered == "on my mac" || lowered == "local"
    }

    /// The scripting account an index account names: by email first (any
    /// address Mail lists for the account), then by the account id Mail
    /// records. With neither recorded, the local account is the only match
    /// that can be meant. Ambiguity refuses rather than picking.
    static func match(indexAccountID: String?, email: String?, in rows: [MailScriptAccount]) throws -> MailScriptAccount
    {
        if let email {
            let matches = rows.filter { row in
                row.addresses.contains { $0.lowercased() == email.lowercased() }
            }
            if matches.count == 1 {
                return matches[0]
            }
            if matches.count > 1 {
                throw MailWriteError.accountMismatch(
                    "The address \(email) is listed by more than one Mail account (\(matches.map(\.name).joined(separator: ", "))), so the account cannot be told apart. Nothing was changed."
                )
            }
        }
        if let indexAccountID {
            let matches = rows.filter { $0.id.lowercased() == indexAccountID.lowercased() }
            if matches.count == 1 {
                return matches[0]
            }
            if matches.count > 1 {
                throw MailWriteError.accountMismatch(
                    "More than one Mail account carries the index account id \(indexAccountID). Nothing was changed."
                )
            }
        }
        if (indexAccountID == nil && email == nil) || isOnMyMac(indexAccountID) {
            let local = rows.filter { $0.name.caseInsensitiveCompare(onMyMacName) == .orderedSame }
            if local.count == 1 {
                return local[0]
            }
            if local.isEmpty {
                return onMyMacAccount
            }
        }
        let known = rows.map { row in
            row.addresses.first.map { "\(row.name) (\($0))" } ?? row.name
        }
        throw MailWriteError.accountMismatch(
            "Mail's accounts do not include the account the index names (\(indexAccountID ?? email ?? "unknown")). Mail knows: \(known.joined(separator: ", ")). Nothing was changed."
        )
    }

    /// The scripting account a caller token names, exactly (name, id, or one
    /// of its addresses) first, then by a unique substring. Used where the
    /// engine resolves `--account` against host accounts (drafts, mailbox
    /// creation): refused when unknown or ambiguous.
    static func matchToken(_ token: String, in rows: [MailScriptAccount]) throws -> MailScriptAccount {
        let needle = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else {
            throw MailError.invalidArgument("an account is required")
        }
        func names(_ row: MailScriptAccount) -> [String] {
            ([row.name, row.id] + row.addresses).map { $0.lowercased() }
        }
        let exact = rows.filter { names($0).contains(needle) }
        if exact.isEmpty, isOnMyMac(needle) {
            return onMyMacAccount
        }
        let pool = exact.isEmpty ? rows.filter { names($0).contains(where: { $0.contains(needle) }) } : exact
        guard let only = pool.first else {
            throw MailWriteError.accountMismatch(
                "unknown account: \(token). Mail knows: \((rows.map(\.name) + [onMyMacName]).joined(separator: ", "))."
            )
        }
        guard pool.count == 1 else {
            throw MailWriteError.accountMismatch(
                "\(token) names more than one account (\(pool.map(\.name).joined(separator: ", "))). Give the account's name, id, or full address."
            )
        }
        return only
    }

    /// Whether a caller token names this scripting account (exact name, id, or address).
    static func tokenMatches(_ token: String, account: MailScriptAccount) -> Bool {
        let needle = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ([account.name, account.id] + account.addresses).map { $0.lowercased() }.contains(needle)
    }
}

/// One message as Mail scripting reports it, in the home mailbox.
struct MailCandidate: Sendable, Equatable {
    static let fieldCount = 11

    let mailID: Int64
    let subject: String
    let senderAddress: String
    let date: Date
    let isRead: Bool
    let isFlagged: Bool

    /// Reads the `messageRows` handler's flat answer: id, subject, sender
    /// address, received year/month/day/hour/minute/second, read status,
    /// flagged status, per message.
    static func list(from fields: [String]) throws -> [MailCandidate] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected message answer")
        }
        return try stride(from: 0, to: fields.count, by: fieldCount).map { start in
            guard let mailID = Int64(fields[start]),
                let year = Int(fields[start + 3]), let month = Int(fields[start + 4]),
                let day = Int(fields[start + 5]), let hour = Int(fields[start + 6]),
                let minute = Int(fields[start + 7]), let second = Int(fields[start + 8]),
                let date = Calendar.current.date(
                    from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
                )
            else {
                throw MailWriteError.scriptFailed("Mail returned a message row that could not be read")
            }
            return MailCandidate(
                mailID: mailID,
                subject: fields[start + 1],
                senderAddress: fields[start + 2],
                date: date,
                isRead: fields[start + 9] == "true",
                isFlagged: fields[start + 10] == "true"
            )
        }
    }

    /// Whether this candidate is the index record by the fallback triple:
    /// subject exactly, sender address case-insensitively, received second.
    func matches(_ snapshot: MailMessageSnapshot) -> Bool {
        subject == snapshot.subjectText
            && MailAddressing.equal(senderAddress, snapshot.sender)
            && abs(date.timeIntervalSince(snapshot.date)) <= 1
    }
}

/// The outcome of resolving one index record to one Mail message.
enum MailResolution: Equatable {
    case resolved(mailID: Int64, tier: String)
    case ambiguous(String)
    case notFound(String)
    case mismatch(String)
}

/// Pure resolution over candidates Mail scripting already listed.
///
/// Tiers, strongest first: the row number Mail and the index share, verified
/// against the record's subject, sender, and second (and its Message-ID
/// header when the index records one and the header was fetched); a unique
/// Message-ID header match among exact date/sender/subject matches; then a
/// unique exact triple. Anything else refuses with the reason.
enum MailResolver {
    static func resolve(
        snapshot: MailMessageSnapshot,
        byID: [MailCandidate],
        byTriple: [MailCandidate],
        headers: [Int64: String]
    ) -> MailResolution {
        let idHits = byID.filter { $0.mailID == snapshot.rowID }
        if idHits.count > 1 {
            return .ambiguous(
                "Mail reports \(idHits.count) messages with id \(snapshot.rowID) in \(snapshot.mailboxPathText), so the row the index names cannot be told apart. Nothing was changed."
            )
        }
        if let hit = idHits.first {
            guard hit.matches(snapshot) else {
                return .mismatch(
                    "Mail's message \(snapshot.rowID) is \"\(hit.subject)\" from \(hit.senderAddress), but the index record \(snapshot.envelopeID) is \"\(snapshot.subjectText)\" from \(snapshot.sender ?? "an unknown sender"). The message may have moved or changed; read it again before writing. Nothing was changed."
                )
            }
            if MailMessageID.looksLikeHeader(snapshot.messageID ?? ""),
                let header = headers[hit.mailID], !header.isEmpty,
                MailMessageID.normalized(header) != MailMessageID.normalized(snapshot.messageID ?? "")
            {
                return .mismatch(
                    "Mail's message \(snapshot.rowID) carries Message-ID \(header), but the index record carries \(snapshot.messageID ?? ""). Nothing was changed."
                )
            }
            return .resolved(mailID: hit.mailID, tier: "id")
        }

        let triple = byTriple.filter { $0.matches(snapshot) }
        if MailMessageID.looksLikeHeader(snapshot.messageID ?? "") {
            let expected = MailMessageID.normalized(snapshot.messageID ?? "")
            let withHeader = triple.filter { !(headers[$0.mailID] ?? "").isEmpty }
            let hits = withHeader.filter { MailMessageID.normalized(headers[$0.mailID] ?? "") == expected }
            if hits.count == 1 {
                return .resolved(mailID: hits[0].mailID, tier: "message-id")
            }
            if hits.count > 1 {
                return .ambiguous(
                    "\(hits.count) messages in \(snapshot.mailboxPathText) carry Message-ID \(snapshot.messageID ?? "") and match the index record's date, sender, and subject. Name the message by its @id from a search scoped to that mailbox. Nothing was changed."
                )
            }
            if !triple.isEmpty, withHeader.count == triple.count {
                return .mismatch(
                    "No message matching the index record's date, sender, and subject carries its Message-ID (\(snapshot.messageID ?? "")). Nothing was changed."
                )
            }
        }
        if triple.count == 1 {
            return .resolved(mailID: triple[0].mailID, tier: "date-sender-subject")
        }
        if triple.count > 1 {
            return .ambiguous(
                "\(triple.count) messages in \(snapshot.mailboxPathText) match the index record's date, sender, and subject exactly, so Mail cannot be asked for one of them precisely. Nothing was changed."
            )
        }
        return .notFound(
            "Mail has no message \(snapshot.rowID) (\"\(snapshot.subjectText)\") in \(snapshot.mailboxPathText). It may have moved or not yet been downloaded; search again before writing. Nothing was changed."
        )
    }
}

/// Runs the script that changes the Mail app.
///
/// The Mail service uses Mail.app through `NSAppleScript`, as Notes uses the
/// Notes app; tests use a stand-in that sends nothing. The script source is
/// fixed (`MailScript.source`): every caller-supplied value travels as a
/// subroutine argument, never as interpolated script text.
protocol MailScriptRunning: Sendable {
    /// Runs `subroutine` of the script `source`, and returns the strings of the list that it returns.
    func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String]
}

/// Runs the script in the Mail app, which asks the person to allow it the first time.
struct AppleMailScriptRunner: MailScriptRunning {
    private let isMailRunning: @Sendable () -> Bool

    init(
        isMailRunning: @escaping @Sendable () -> Bool = {
            !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
        }
    ) {
        self.isMailRunning = isMailRunning
    }

    /// The strings of a list reply, as `AppleNotesScriptRunner.strings(of:)` reads them.
    static func strings(of result: NSAppleEventDescriptor) -> [String] {
        guard result.descriptorType == typeAEList else { return [] }
        return (0 ..< result.numberOfItems).map { result.atIndex($0 + 1)?.stringValue ?? "" }
    }

    func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
        guard isMailRunning() else {
            throw MailWriteError.mailNotRunning(
                "Apple Mail is not running, so it cannot make this change. Open Mail and run the command again. iMCP+ does not launch Mail for you. Nothing was changed."
            )
        }
        do {
            let result = try await NSAppleScript.execute(source, calling: subroutine, in: "com.apple.mail")
            return Self.strings(of: result)
        } catch let error as NSAppleScript.ExecutionError {
            if error.number == Int(errAEEventNotPermitted) || error.number == -1744 {
                throw MailWriteError.automationDenied(
                    "macOS did not permit iMCP+ to control Mail. Allow it in System Settings > Privacy & Security > Automation. Nothing was changed."
                )
            }
            if error.number == -600 {
                throw MailWriteError.mailNotRunning(
                    "Apple Mail is not running (-600), so it cannot make this change. Open Mail and run the command again. Nothing was changed."
                )
            }
            throw MailWriteError.scriptFailedNumber(
                number: error.number,
                message: "Mail scripting failed: \(error.message)"
            )
        }
    }
}

/// The fixed AppleScript Tier D runs, and the subroutine calls into it.
///
/// One script, handlers per verb, values always as arguments. Mailbox paths
/// travel as one `/`-joined string the script walks level by level. Handlers
/// return flat string lists in the fixed widths the Swift readers expect,
/// mirroring the Notes scripting layer.
///
/// Not live-verified (no Mail.app call was made for this slice): the reply
/// verb's `reply to all` parameter spelling, the forward verb, outgoing
/// message creation, and recipient/attachment element names follow Mail's
/// scripting dictionary as the engine's host uses them; live verification
/// belongs to the approved #13 run.
enum MailScript {
    static let source = #"""
        on splitText(theText, theDelimiter)
            set oldDelimiters to AppleScript's text item delimiters
            try
                set AppleScript's text item delimiters to theDelimiter
                set theItems to text items of theText
                set AppleScript's text item delimiters to oldDelimiters
                return theItems
            on error errMsg number errNum
                set AppleScript's text item delimiters to oldDelimiters
                error errMsg number errNum
            end try
        end splitText

        on joinText(theItems, theDelimiter)
            set oldDelimiters to AppleScript's text item delimiters
            try
                set AppleScript's text item delimiters to theDelimiter
                set theText to theItems as text
                set AppleScript's text item delimiters to oldDelimiters
                return theText
            on error errMsg number errNum
                set AppleScript's text item delimiters to oldDelimiters
                error errMsg number errNum
            end try
        end joinText

        on trimText(theText)
            set theText to theText as text
            repeat while (count of theText) > 0 and (character 1 of theText is " " or character 1 of theText is tab)
                if (count of theText) is 1 then
                    set theText to ""
                else
                    set theText to text 2 thru -1 of theText
                end if
            end repeat
            repeat while (count of theText) > 0 and (last character of theText is " " or last character of theText is tab)
                if (count of theText) is 1 then
                    set theText to ""
                else
                    set theText to text 1 thru -2 of theText
                end if
            end repeat
            return theText
        end trimText

        on extractAngleAddress(s)
            set s to s as text
            set lt to offset of "<" in s
            if lt > 0 then
                set gt to offset of ">" in s
                if gt > lt then return text (lt + 1) thru (gt - 1) of s
            end if
            return s
        end extractAngleAddress

        on mailboxOf(accountName, pathText)
            tell application "Mail"
                if accountName is "On My Mac" then
                    if pathText is "" then error "A mailbox path is required for On My Mac."
                    set parts to my splitText(pathText, "/")
                    set cur to mailbox (item 1 of parts as text)
                    repeat with i from 2 to (count of parts)
                        set cur to mailbox (item i of parts as text) of cur
                    end repeat
                    return cur
                end if
                set cur to account accountName
                if pathText is not "" then
                    repeat with partName in my splitText(pathText, "/")
                        set cur to mailbox (partName as text) of cur
                    end repeat
                end if
                return cur
            end tell
        end mailboxOf

        on senderAddressOf(theMessage)
            tell application "Mail"
                try
                    set s to sender of theMessage
                on error
                    return ""
                end try
                if s is missing value then return ""
                return my extractAngleAddress(s as text)
            end tell
        end senderAddressOf

        on subjectOf(theMessage)
            tell application "Mail"
                try
                    if subject of theMessage is not missing value then return subject of theMessage as text
                end try
                return ""
            end tell
        end subjectOf

        on normalizeMessageID(theText)
            set t to my trimText(theText as text)
            if (count of t) > 1 and character 1 of t is "<" and last character of t is ">" then
                set t to my trimText(text 2 thru -2 of t)
            end if
            return t
        end normalizeMessageID

        on headerValue(src, headerName)
            set collected to ""
            set collecting to false
            if src is missing value then return ""
            repeat with para in paragraphs of (src as text)
                set para to para as text
                if para is "" then exit repeat
                set firstChar to character 1 of para
                if firstChar is " " or firstChar is tab then
                    if collecting then set collected to collected & " " & my trimText(para)
                else if para starts with headerName & ":" then
                    set collecting to true
                    set prefixLen to (count of headerName) + 1
                    if (count of para) > prefixLen then
                        set collected to my trimText(text (prefixLen + 1) thru -1 of para)
                    else
                        set collected to ""
                    end if
                else
                    set collecting to false
                end if
            end repeat
            return collected
        end headerValue

        on checkMessage(theMessage, expSubject, expSender, expYear, expMonth, expDay, expHour, expMinute, expSecond, expMessageID)
            tell application "Mail"
                set foundSubject to my subjectOf(theMessage)
                set foundSender to my senderAddressOf(theMessage)
                set ok to true
                if foundSubject is not expSubject then set ok to false
                if foundSender is not expSender then set ok to false
                try
                    set d to date received of theMessage
                    set expDate to current date
                    set day of expDate to 1
                    set year of expDate to (expYear as integer)
                    set month of expDate to (expMonth as integer)
                    set day of expDate to (expDay as integer)
                    set hours of expDate to (expHour as integer)
                    set minutes of expDate to (expMinute as integer)
                    set seconds of expDate to (expSecond as integer)
                    set diff to d - expDate
                    if diff < -1 or diff > 1 then set ok to false
                on error
                    set ok to false
                end try
                if expMessageID is not "" then
                    set foundMessageID to ""
                    try
                        set foundMessageID to message id of theMessage
                    end try
                    if foundMessageID is missing value then set foundMessageID to ""
                    if my normalizeMessageID(foundMessageID as text) is not my normalizeMessageID(expMessageID) then set ok to false
                end if
                if ok then
                    return {"true", foundSubject, foundSender}
                else
                    return {"false", foundSubject, foundSender}
                end if
            end tell
        end checkMessage

        on listAccounts()
            tell application "Mail"
                set out to {}
                repeat with acct in every account
                    set addrs to ""
                    try
                        repeat with a in email addresses of acct
                            if addrs is not "" then set addrs to addrs & "\n"
                            set addrs to addrs & (a as text)
                        end repeat
                    end try
                    set acctId to ""
                    try
                        set acctId to id of acct as text
                    end try
                    set acctType to ""
                    try
                        set acctType to (account type of acct) as text
                    end try
                    set end of out to name of acct
                    set end of out to acctId
                    set end of out to addrs
                    set end of out to acctType
                end repeat
                return out
            end tell
        end listAccounts

        on messageRows(accountName, pathText, modeText, arg1, arg2)
            tell application "Mail"
                set mb to my mailboxOf(accountName, pathText)
                if modeText is "id" then
                    set hits to every message of mb whose id is (arg1 as integer)
                else
                    set hits to every message of mb whose subject is arg1 and sender contains arg2
                end if
                set out to {}
                repeat with m in hits
                    try
                        set d to date received of m
                        set row to {}
                        set end of row to (id of m) as text
                        set end of row to my subjectOf(m)
                        set end of row to my senderAddressOf(m)
                        set end of row to (year of d) as text
                        set end of row to ((month of d) as integer) as text
                        set end of row to (day of d) as text
                        set end of row to (hours of d) as text
                        set end of row to (minutes of d) as text
                        set end of row to (seconds of d) as text
                        set end of row to (read status of m) as text
                        set end of row to (flagged status of m) as text
                        repeat with field in row
                            set end of out to (field as text)
                        end repeat
                    end try
                end repeat
                return out
            end tell
        end messageRows

        on messageHeader(accountName, pathText, idText, headerName)
            tell application "Mail"
                set mb to my mailboxOf(accountName, pathText)
                set hits to every message of mb whose id is (idText as integer)
                if (count of hits) is 0 then return {""}
                if headerName is "Message-ID" then
                    set midText to ""
                    try
                        set midText to message id of item 1 of hits
                    end try
                    if midText is missing value then set midText to ""
                    return {midText as text}
                end if
                set src to ""
                try
                    set src to source of item 1 of hits
                end try
                if src is missing value then set src to ""
                return {my headerValue(src as text, headerName as text)}
            end tell
        end messageHeader

        on applyToMessage(accountName, pathText, idText, actionText, destAccountName, destPathText, expSubject, expSender, expYear, expMonth, expDay, expHour, expMinute, expSecond, expMessageID)
            tell application "Mail"
                set mb to my mailboxOf(accountName, pathText)
                set hits to every message of mb whose id is (idText as integer)
                if (count of hits) is 0 then return {"notfound", "", "", "", "", "", ""}
                set m to item 1 of hits
                set chk to my checkMessage(m, expSubject, expSender, expYear, expMonth, expDay, expHour, expMinute, expSecond, expMessageID)
                set readBefore to (read status of m) as text
                set flaggedBefore to (flagged status of m) as text
                set leafBefore to ""
                try
                    set leafBefore to name of mailbox of m
                end try
                if (item 1 of chk) is "false" then
                    return {"mismatch", idText, item 2 of chk, item 3 of chk, readBefore, flaggedBefore, leafBefore}
                end if
                if actionText is "flag" then
                    set flagged status of m to true
                else if actionText is "unflag" then
                    set flagged status of m to false
                else if actionText is "read" then
                    set read status of m to true
                else if actionText is "unread" then
                    set read status of m to false
                else if actionText is "move" then
                    set dest to my mailboxOf(destAccountName, destPathText)
                    set mailbox of m to dest
                end if
                set readAfter to ""
                set flaggedAfter to ""
                set leafAfter to ""
                try
                    set readAfter to (read status of m) as text
                end try
                try
                    set flaggedAfter to (flagged status of m) as text
                end try
                try
                    set leafAfter to name of mailbox of m
                end try
                return {"ok", idText, item 2 of chk, item 3 of chk, readAfter, flaggedAfter, leafAfter}
            end tell
        end applyToMessage

        on openMessage(accountName, pathText, idText, expSubject, expSender, expYear, expMonth, expDay, expHour, expMinute, expSecond, expMessageID)
            tell application "Mail"
                set mb to my mailboxOf(accountName, pathText)
                set hits to every message of mb whose id is (idText as integer)
                if (count of hits) is 0 then return {"notfound", "", ""}
                set m to item 1 of hits
                set chk to my checkMessage(m, expSubject, expSender, expYear, expMonth, expDay, expHour, expMinute, expSecond, expMessageID)
                if (item 1 of chk) is "false" then
                    return {"mismatch", item 2 of chk, item 3 of chk}
                end if
                open m
                activate
                return {"ok", item 2 of chk, item 3 of chk}
            end tell
        end openMessage

        on createMailbox(accountName, pathText)
            tell application "Mail"
                set isLocal to (accountName is "On My Mac")
                if not isLocal then set cur to account accountName
                set parts to my splitText(pathText, "/")
                set wasCreated to false
                set indexOfPart to 1
                repeat with partName in parts
                    set partNameText to partName as text
                    set mailboxExists to false
                    if isLocal and indexOfPart is 1 then
                        try
                            set testMb to mailbox partNameText
                            set mailboxExists to true
                        end try
                        if mailboxExists then
                            set cur to mailbox partNameText
                            if indexOfPart is (count of parts) then set wasCreated to false
                        else
                            set cur to make new mailbox at end of mailboxes with properties {name:partNameText}
                            if indexOfPart is (count of parts) then set wasCreated to true
                        end if
                    else
                        try
                            set testMb to mailbox partNameText of cur
                            set mailboxExists to true
                        end try
                        if mailboxExists then
                            set cur to mailbox partNameText of cur
                            if indexOfPart is (count of parts) then set wasCreated to false
                        else
                            set cur to make new mailbox at end of mailboxes of cur with properties {name:partNameText}
                            if indexOfPart is (count of parts) then set wasCreated to true
                        end if
                    end if
                    set indexOfPart to indexOfPart + 1
                end repeat
                if wasCreated then
                    return {"created", name of cur}
                else
                    return {"exists", name of cur}
                end if
            end tell
        end createMailbox

        on setRuleEnabled(ruleName, wantedFlag)
            tell application "Mail"
                set matchingRules to every rule whose name is ruleName
                set matchCount to count of matchingRules
                if matchCount is 0 then return {"notfound", "", ""}
                if matchCount > 1 then return {"ambiguous", matchCount as text, ""}
                set r to item 1 of matchingRules
                set beforeState to ""
                try
                    set beforeState to (enabled of r) as text
                end try
                if (beforeState is "true" and wantedFlag is true) or (beforeState is "false" and wantedFlag is false) then
                    return {"already_there", beforeState, beforeState}
                end if
                set enabled of r to wantedFlag
                set afterState to ""
                try
                    set afterState to (enabled of r) as text
                end try
                return {"ok", beforeState, afterState}
            end tell
        end setRuleEnabled

        on addRecipients(theMessage, toList, ccList, bccList)
            tell application "Mail"
                repeat with a in toList
                    make new to recipient at end of to recipients of theMessage with properties {address:(a as text)}
                end repeat
                repeat with a in ccList
                    make new cc recipient at end of cc recipients of theMessage with properties {address:(a as text)}
                end repeat
                repeat with a in bccList
                    make new bcc recipient at end of bcc recipients of theMessage with properties {address:(a as text)}
                end repeat
            end tell
        end addRecipients

        on attachFiles(theMessage, attachPaths)
            tell application "Mail"
                repeat with p in attachPaths
                    make new attachment at end of attachments of content of theMessage with properties {file name:(POSIX file (p as text))}
                end repeat
            end tell
        end attachFiles

        on draftIDsForSubject(subj)
            tell application "Mail"
                set ids to {}
                try
                    set hits to every message of drafts mailbox whose subject is subj
                    repeat with dm in hits
                        try
                            set end of ids to id of dm
                        end try
                    end repeat
                end try
                return ids
            end tell
        end draftIDsForSubject

        on savedDraftHeaders(subj, earlierIDs)
            tell application "Mail"
                try
                    set hits to every message of drafts mailbox whose subject is subj
                    set bestMsg to missing value
                    set bestID to -1
                    repeat with dm in hits
                        try
                            set dmID to id of dm
                            if earlierIDs does not contain dmID then
                                if dmID > bestID then
                                    set bestID to dmID
                                    set bestMsg to dm
                                end if
                            end if
                        end try
                    end repeat
                    if bestMsg is not missing value then
                        try
                            set hdrs to all headers of bestMsg
                            if hdrs is not missing value then return hdrs as text
                        end try
                        try
                            set src to source of bestMsg
                            if src is not missing value then return src as text
                        end try
                    end if
                end try
                return ""
            end tell
        end savedDraftHeaders

        on outgoingFields(theMessage)
            tell application "Mail"
                set subj to my subjectOf(theMessage)
                set bodyText to ""
                try
                    if content of theMessage is not missing value then set bodyText to content of theMessage as text
                end try
                set sndr to ""
                try
                    if sender of theMessage is not missing value then set sndr to sender of theMessage as text
                end try
                set tos to {}
                try
                    repeat with r in to recipients of theMessage
                        try
                            if address of r is not missing value then set end of tos to address of r
                        end try
                    end repeat
                end try
                set ccs to {}
                try
                    repeat with r in cc recipients of theMessage
                        try
                            if address of r is not missing value then set end of ccs to address of r
                        end try
                    end repeat
                end try
                set bccs to {}
                try
                    repeat with r in bcc recipients of theMessage
                        try
                            if address of r is not missing value then set end of bccs to address of r
                        end try
                    end repeat
                end try
                set atts to {}
                try
                    repeat with att in attachments of content of theMessage
                        set attName to ""
                        try
                            if name of att is not missing value then set attName to name of att
                        end try
                        if attName is "" or attName is missing value then
                            try
                                if (file name of att) is not missing value then set attName to (file name of att) as text
                            end try
                        end if
                        if attName is missing value then set attName to ""
                        set end of atts to attName
                    end repeat
                end try
                return {subj, bodyText, sndr, my joinText(tos, "\n"), my joinText(ccs, "\n"), my joinText(bccs, "\n"), my joinText(atts, "\n"), ""}
            end tell
        end outgoingFields

        on makeDraft(subjectText, contentText, senderAddress, toList, ccList, bccList, attachPaths)
            tell application "Mail"
                set m to make new outgoing message with properties {subject:subjectText, content:contentText, visible:false}
                try
                    if senderAddress is not "" then
                        set sender of m to senderAddress
                    end if
                    my addRecipients(m, toList, ccList, bccList)
                    my attachFiles(m, attachPaths)
                    set saveStatus to "ok"
                    try
                        save m
                    on error
                        set saveStatus to "savefailed"
                    end try
                    set f to my outgoingFields(m)
                    if saveStatus is "ok" then
                        try
                            close m saving yes
                        end try
                    else
                        try
                            close m saving no
                        end try
                    end if
                    return {saveStatus} & f
                on error errMsg number errNum
                    try
                        close m saving no
                    end try
                    error errMsg number errNum
                end try
            end tell
        end makeDraft

        on removeRecipients(theMessage, excludeList)
            tell application "Mail"
                repeat with ex in excludeList
                    set exText to ex as text
                    set doomed to {}
                    try
                        repeat with r in to recipients of theMessage
                            if address of r is exText then set end of doomed to r
                        end repeat
                    end try
                    try
                        repeat with r in cc recipients of theMessage
                            if address of r is exText then set end of doomed to r
                        end repeat
                    end try
                    try
                        repeat with r in bcc recipients of theMessage
                            if address of r is exText then set end of doomed to r
                        end repeat
                    end try
                    repeat with i from (count of doomed) to 1 by -1
                        try
                            delete item i of doomed
                        end try
                    end repeat
                end repeat
            end tell
        end removeRecipients

        on findMessage(accountName, pathText, idText)
            tell application "Mail"
                set mb to my mailboxOf(accountName, pathText)
                set hits to every message of mb whose id is (idText as integer)
                if (count of hits) is 0 then return missing value
                return item 1 of hits
            end tell
        end findMessage

        on replyDraft(accountName, pathText, idText, replyAllFlag, excludeList, contentText, ccList, bccList, attachPaths)
            tell application "Mail"
                set orig to my findMessage(accountName, pathText, idText)
                if orig is missing value then return {"notfound", "", "", "", "", "", "", "", ""}
                if replyAllFlag then
                    set m to reply orig reply to all true opening window false
                else
                    set m to reply orig opening window false
                end if
                try
                    set content of m to contentText
                    if replyAllFlag then my removeRecipients(m, excludeList)
                    my addRecipients(m, {}, ccList, bccList)
                    my attachFiles(m, attachPaths)
                    set subj to my subjectOf(m)
                    set earlierIDs to my draftIDsForSubject(subj)
                    set saveStatus to "ok"
                    try
                        save m
                    on error
                        set saveStatus to "savefailed"
                    end try
                    set f to my outgoingFields(m)
                    if saveStatus is "ok" then
                        try
                            close m saving yes
                        end try
                        set item 8 of f to my savedDraftHeaders(item 1 of f, earlierIDs)
                    else
                        try
                            close m saving no
                        end try
                    end if
                    return {saveStatus} & f
                on error errMsg number errNum
                    try
                        close m saving no
                    end try
                    error errMsg number errNum
                end try
            end tell
        end replyDraft

        on forwardDraft(accountName, pathText, idText, toList, ccList, bccList, attachPaths, setContentFlag, contentText)
            tell application "Mail"
                set orig to my findMessage(accountName, pathText, idText)
                if orig is missing value then return {"notfound", "", "", "", "", "", "", "", ""}
                set m to forward orig opening window false
                try
                    if setContentFlag then set content of m to contentText
                    my addRecipients(m, toList, ccList, bccList)
                    my attachFiles(m, attachPaths)
                    set saveStatus to "ok"
                    try
                        save m
                    on error
                        set saveStatus to "savefailed"
                    end try
                    set f to my outgoingFields(m)
                    if saveStatus is "ok" then
                        try
                            close m saving yes
                        end try
                    else
                        try
                            close m saving no
                        end try
                    end if
                    return {saveStatus} & f
                on error errMsg number errNum
                    try
                        close m saving no
                    end try
                    error errMsg number errNum
                end try
            end tell
        end forwardDraft
        """#

    static func listAccounts() -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine("listAccounts", [])
    }

    static func messageRows(account: String, path: String, mode: String, arg1: String, arg2: String)
        -> NSAppleScript.Subroutine
    {
        NSAppleScript.Subroutine(
            "messageRows",
            [.string(account), .string(path), .string(mode), .string(arg1), .string(arg2)]
        )
    }

    /// One header of one message, extracted inside Mail: the whole source
    /// stays there, only the header value crosses to Swift.
    static func messageHeader(account: String, path: String, id: Int64, header: String) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine(
            "messageHeader",
            [.string(account), .string(path), .string(String(id)), .string(header)]
        )
    }

    static func apply(
        account: String,
        path: String,
        id: Int64,
        action: String,
        destinationAccount: String,
        destinationPath: String,
        snapshot: MailMessageSnapshot
    ) -> NSAppleScript.Subroutine {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: snapshot.date
        )
        let header = snapshot.messageID.flatMap { MailMessageID.looksLikeHeader($0) ? $0 : nil } ?? ""
        return NSAppleScript.Subroutine(
            "applyToMessage",
            [
                .string(account),
                .string(path),
                .string(String(id)),
                .string(action),
                .string(destinationAccount),
                .string(destinationPath),
                .string(snapshot.subjectText),
                .string(MailAddressing.extract(snapshot.sender ?? "")),
                .string(String(components.year ?? 0)),
                .string(String(components.month ?? 0)),
                .string(String(components.day ?? 0)),
                .string(String(components.hour ?? 0)),
                .string(String(components.minute ?? 0)),
                .string(String(components.second ?? 0)),
                .string(header),
            ]
        )
    }

    static func createMailbox(account: String, path: String) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine("createMailbox", [.string(account), .string(path)])
    }

    static func setRuleEnabled(name: String, enabled: Bool) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine("setRuleEnabled", [.string(name), .boolean(enabled)])
    }

    /// Shows one verified message in Mail: the same home-mailbox ROWID lookup
    /// and in-Mail re-verification `apply` runs, then `open m` (Mail's
    /// message class responds to `open`, opening it in a viewer window).
    static func openMessage(
        account: String,
        path: String,
        id: Int64,
        snapshot: MailMessageSnapshot
    ) -> NSAppleScript.Subroutine {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: snapshot.date
        )
        let header = snapshot.messageID.flatMap { MailMessageID.looksLikeHeader($0) ? $0 : nil } ?? ""
        return NSAppleScript.Subroutine(
            "openMessage",
            [
                .string(account),
                .string(path),
                .string(String(id)),
                .string(snapshot.subjectText),
                .string(MailAddressing.extract(snapshot.sender ?? "")),
                .string(String(components.year ?? 0)),
                .string(String(components.month ?? 0)),
                .string(String(components.day ?? 0)),
                .string(String(components.hour ?? 0)),
                .string(String(components.minute ?? 0)),
                .string(String(components.second ?? 0)),
                .string(header),
            ]
        )
    }

    static func makeDraft(
        subject: String,
        content: String,
        sender: String,
        to: [String],
        cc: [String],
        bcc: [String],
        attachments: [String]
    ) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine(
            "makeDraft",
            [
                .string(subject),
                .string(content),
                .string(sender),
                .strings(to),
                .strings(cc),
                .strings(bcc),
                .strings(attachments),
            ]
        )
    }

    static func reply(
        account: String,
        path: String,
        id: Int64,
        replyAll: Bool,
        exclude: [String],
        content: String,
        cc: [String],
        bcc: [String],
        attachments: [String]
    ) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine(
            "replyDraft",
            [
                .string(account),
                .string(path),
                .string(String(id)),
                .boolean(replyAll),
                .strings(exclude),
                .string(content),
                .strings(cc),
                .strings(bcc),
                .strings(attachments),
            ]
        )
    }

    static func forward(
        account: String,
        path: String,
        id: Int64,
        to: [String],
        cc: [String],
        bcc: [String],
        attachments: [String],
        setContent: Bool,
        content: String
    ) -> NSAppleScript.Subroutine {
        NSAppleScript.Subroutine(
            "forwardDraft",
            [
                .string(account),
                .string(path),
                .string(String(id)),
                .strings(to),
                .strings(cc),
                .strings(bcc),
                .strings(attachments),
                .boolean(setContent),
                .string(content),
            ]
        )
    }
}

/// One saved draft as Mail scripting reads it back: the `outgoingFields`
/// handler's answer behind a status word.
struct MailOutgoingReadBack: Equatable {
    let subject: String
    let content: String
    let sender: String
    let to: [String]
    let cc: [String]
    let bcc: [String]
    let attachmentNames: [String]
    let source: String

    static func parse(fields: [String]) throws -> MailOutgoingReadBack {
        guard fields.count == 9 else {
            throw MailWriteError.scriptFailed("Mail returned an unexpected draft answer")
        }
        func lines(_ text: String) -> [String] {
            text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
        }
        return MailOutgoingReadBack(
            subject: fields[1],
            content: fields[2],
            sender: fields[3],
            to: lines(fields[4]),
            cc: lines(fields[5]),
            bcc: lines(fields[6]),
            attachmentNames: lines(fields[7]),
            source: fields[8]
        )
    }

    /// Whether a recipient list matches what was asked, by address.
    static func recipientsMatch(_ readBack: [String], expected: [String]) -> Bool {
        Set(readBack.map { MailAddressing.extract($0).lowercased() })
            == Set(expected.map { MailAddressing.extract($0).lowercased() })
    }

    /// Content equality with Mail's trailing-whitespace normalisation forgiven.
    static func contentMatches(_ readBack: String, expected: String) -> Bool {
        readBack.trimmingCharacters(in: .whitespacesAndNewlines)
            == expected.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
