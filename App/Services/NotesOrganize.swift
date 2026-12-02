import CryptoKit
import Foundation

// Finding, reading, editing, moving, and removing notes and folders through the Notes app's
// scripting interface.
//
// This file holds the logic that needs no Notes app, so that tests can cover it:
// checking a request, the guard that refuses a stale write, reading the script's answers,
// and the fixed script. `NotesOrganizeTools.swift` connects it to the Notes service.

/// A note as the Notes app reports it, through scripting.
struct NotesScriptNote: Equatable, Sendable {
    /// The number of strings that the `getNote` handler returns for one note.
    static let fieldCount = 11

    let id: String
    let title: String
    let folderID: String
    let folder: String
    let account: String
    let created: Date?
    let modified: Date?
    let plainText: String
    let bodyHTML: String
    let isPasswordProtected: Bool
    let isShared: Bool
    let attachmentCount: Int

    /// The answer of `getNote`, which lists these fields in order and ends with the account name.
    init(fields: [String]) throws {
        guard fields.count == Self.fieldCount + 1 else {
            throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
        }
        id = fields[0]
        title = fields[1]
        folderID = fields[2]
        folder = fields[3]
        created = NotesDates.date(fromLocalISO: fields[4])
        modified = NotesDates.date(fromLocalISO: fields[5])
        plainText = fields[6]
        bodyHTML = fields[7]
        isPasswordProtected = fields[8] == "true"
        isShared = fields[9] == "true"
        attachmentCount = Int(fields[10]) ?? 0
        account = fields[11]
    }

    /// A short code of the note's text, which a later write passes back to show that the text is unchanged.
    var contentHash: String { NotesContentHash.hash(of: plainText) }
}

/// A line of a list of notes: the note, where it is, and when it changed.
struct NotesScriptSummary: Equatable, Sendable {
    static let fieldCount = 5

    let id: String
    let title: String
    let folder: String
    let folderID: String
    let modified: Date?

    /// Reads a flat list of strings, `fieldCount` for each note.
    static func list(from fields: [String]) throws -> [NotesScriptSummary] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
        }
        return stride(from: 0, to: fields.count, by: fieldCount).map { start in
            NotesScriptSummary(
                id: fields[start],
                title: fields[start + 1],
                folder: fields[start + 2],
                folderID: fields[start + 3],
                modified: NotesDates.date(fromLocalISO: fields[start + 4])
            )
        }
    }

    /// The most recently changed first, at most `limit`, leaving out the notes that were deleted.
    static func recent(_ notes: [NotesScriptSummary], limit: Int) -> [NotesScriptSummary] {
        let kept = notes.filter { !NotesFolderNames.isRecentlyDeleted($0.folder) }
        let sorted = kept.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        return Array(sorted.prefix(max(0, limit)))
    }
}

/// A folder of the tree of folders.
struct NotesScriptFolder: Equatable, Sendable {
    static let fieldCount = 5

    let id: String
    let name: String
    /// The id of the folder that holds this one, or empty at the top level of the account.
    let parentID: String
    let account: String
    let noteCount: Int

    static func list(from fields: [String]) throws -> [NotesScriptFolder] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
        }
        return stride(from: 0, to: fields.count, by: fieldCount).map { start in
            NotesScriptFolder(
                id: fields[start],
                name: fields[start + 1],
                parentID: fields[start + 2],
                account: fields[start + 3],
                noteCount: Int(fields[start + 4]) ?? 0
            )
        }
    }

    /// The folders as a tree, in the order that they were listed.
    static func tree(_ folders: [NotesScriptFolder]) -> [Node] {
        let ids = Set(folders.map(\.id))
        func children(of parent: String) -> [Node] {
            folders.filter { $0.parentID == parent }.map {
                Node(folder: $0, children: children(of: $0.id))
            }
        }
        // A folder whose parent isn't listed is shown at the top, so that none is lost.
        let top = folders.filter { $0.parentID.isEmpty || !ids.contains($0.parentID) }
        return top.map { Node(folder: $0, children: children(of: $0.id)) }
    }

    struct Node: Equatable, Sendable {
        let folder: NotesScriptFolder
        let children: [Node]
    }
}

/// An attachment of a note.
struct NotesScriptAttachment: Equatable, Sendable {
    static let fieldCount = 5

    let id: String
    let name: String
    let contentID: String
    let url: String
    let created: Date?

    static func list(from fields: [String]) throws -> [NotesScriptAttachment] {
        guard fields.count.isMultiple(of: fieldCount) else {
            throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
        }
        return stride(from: 0, to: fields.count, by: fieldCount).map { start in
            NotesScriptAttachment(
                id: fields[start],
                name: fields[start + 1],
                contentID: fields[start + 2],
                url: fields[start + 3],
                created: NotesDates.date(fromLocalISO: fields[start + 4])
            )
        }
    }
}

/// The names that the Notes app gives its own folders.
enum NotesFolderNames {
    /// Notes shows deleted notes in a folder with this name, in English.
    /// The scripting interface has no flag for it, so another language's name isn't recognized.
    static func isRecentlyDeleted(_ name: String) -> Bool {
        name == "Recently Deleted"
    }
}

/// The dates that scripting returns, as local ISO 8601 text without a time zone.
enum NotesDates {
    static func date(fromLocalISO text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.date(from: text)
    }

    static func iso(_ date: Date?) -> String? {
        date.map { $0.formatted(.iso8601) }
    }
}

/// A code of a note's text.
///
/// A write that changes or removes a note takes the code of the text that the caller read.
/// It is refused when the note has changed since, so that it never acts on a note the caller hasn't seen.
enum NotesContentHash {
    static func hash(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Throws unless `expected` is the code of `note`'s current text.
    static func requireCurrent(_ note: NotesScriptNote, expected: String) throws {
        let expected = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !expected.isEmpty else {
            throw NotesWriteError.invalid(
                "expectedContentHash is required: read the note first and pass its contentHash"
            )
        }
        guard expected == note.contentHash else {
            throw NotesWriteError.stale
        }
    }

    /// The plain text that a delete must still find, once the caller's hash matches it.
    ///
    /// A note locked with a password has no readable text, so there is no hash to give for it, and
    /// the result is `nil`. A hash for a locked note is from before it was locked, so it is stale.
    static func requireCurrentForDelete(_ note: NotesScriptNote, expected: String?) throws -> String? {
        if note.isPasswordProtected {
            guard expected == nil else { throw NotesWriteError.stale }
            return nil
        }
        try requireCurrent(note, expected: expected ?? "")
        return note.plainText
    }
}

/// The arguments of the tools that organize and edit notes, once checked.
enum NotesOrganizeInput {
    static let maximumBatch = 50
    static let maximumListed = 200

    /// A note named by its database UUID or by the id that the scripting interface gives it,
    /// such as `x-coredata://…/ICNote/p12`.
    static func validatedNoteReference(_ id: String) throws -> NotesReference {
        try NotesReference.parse(id, label: "id", kind: .note)
    }

    static func validatedNoteReferences(_ ids: [String]) throws -> [NotesReference] {
        guard !ids.isEmpty else { throw NotesWriteError.invalid("ids can't be empty") }
        guard ids.count <= maximumBatch else {
            throw NotesWriteError.invalid("ids can have at most \(maximumBatch) notes")
        }
        return try ids.map(validatedNoteReference)
    }

    /// A folder that must exist: its path can't be empty.
    static func requiredFolderPath(_ text: String) throws -> NotesFolderPath {
        try NotesFolderPath.parse(text)
    }

    /// Where a note moves to: a folder written as a path, or a folder's UUID or scripting id,
    /// which `notes_folders` reports.
    enum MoveTarget: Equatable, Sendable {
        case path(NotesFolderPath)
        case folder(NotesReference)
    }

    /// Reads a destination written as `Parent/Child`, a folder UUID, or an `x-coredata://` folder id.
    static func moveTarget(_ text: String) throws -> MoveTarget {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: trimmed) != nil || trimmed.hasPrefix(NotesScriptID.prefix) {
            return .folder(try NotesReference.parse(trimmed, label: "folder", kind: .folder))
        }
        return .path(try requiredFolderPath(text))
    }

    /// The path or the scripting id that the move script takes for `target`.
    static func resolvedMove(
        _ target: MoveTarget,
        account: String?,
        mapper: any NotesIDMapping,
        runner: any NotesScriptRunning
    ) async throws -> (path: NotesFolderPath, folderID: String?) {
        switch target {
        case .path(let path):
            return (try await NotesFolderResolver.resolvedPath(path, account: account, runner: runner), nil)
        case .folder(let reference):
            let resolved = try await mapper.resolve(reference, kind: .folder)
            return (NotesFolderPath(components: []), resolved.scriptID)
        }
    }

    static func validatedLimit(_ limit: Int?, default defaultLimit: Int) throws -> Int {
        guard let limit else { return defaultLimit }
        guard (1 ... maximumListed).contains(limit) else {
            throw NotesWriteError.invalid("limit must be between 1 and \(maximumListed)")
        }
        return limit
    }

    /// A file that an attachment is read from or written to: an absolute path with no control characters.
    static func validatedPath(_ path: String, called label: String) throws -> String {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/"), path.count <= 1024,
            !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else {
            throw NotesWriteError.invalid("\(label) must be an absolute path")
        }
        return path
    }
}

/// The fixed script of the tools that organize and edit notes, and the calls that run its handlers.
///
/// As in `NotesScripts`, every value is a handler argument, never part of the script's text.
/// The script raises errors numbered 4001 and up, with messages that say what went wrong.
enum NotesOrganizeScripts {
    static let source = NotesScripts.source + "\n" + organizeSource

    static let organizeSource = """
        -- Local ISO 8601 text of a date, without a time zone.
        on isoDate(theDate)
        	return (theDate as «class isot» as string)
        end isoDate

        -- The note with the id, which is the id that Notes gives it.
        on findNote(noteID)
        	tell application "Notes"
        		try
        			set theNote to note id noteID
        			set ignored to id of theNote
        			return theNote
        		on error
        			error "There is no note with the id: " & noteID number 4004
        		end try
        	end tell
        end findNote

        -- The name of the account that holds a folder, found through the folders that contain it.
        on accountNameOf(theFolder)
        	tell application "Notes"
        		set walker to container of theFolder
        		repeat while (class of walker) is folder
        			set walker to container of walker
        		end repeat
        		return name of walker
        	end tell
        end accountNameOf

        -- The folders directly inside an account or a folder.
        on childFolders(parentRef)
        	set found to {}
        	tell application "Notes"
        		set parentID to id of parentRef
        		repeat with candidate in (folders of parentRef)
        			if (id of (container of candidate)) is parentID then set end of found to contents of candidate
        		end repeat
        	end tell
        	return found
        end childFolders

        -- A note's fields: id, title, folder id, folder name, created, modified, plain text, HTML,
        -- whether it is locked, whether it is shared, how many attachments it has, and its account's name.
        -- A locked note's text can't be read, so it has none.
        on getNote(noteID)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		set isLocked to password protected of theNote
        		set thePlain to ""
        		set theBody to ""
        		if not isLocked then
        			set thePlain to plaintext of theNote
        			set theBody to body of theNote
        		end if
        		set theFolder to container of theNote
        		return {id of theNote, name of theNote, id of theFolder, name of theFolder, my isoDate(creation date of theNote), my isoDate(modification date of theNote), thePlain, theBody, isLocked as text, (shared of theNote) as text, (count of attachments of theNote) as text, my accountNameOf(theFolder)}
        	end tell
        end getNote

        -- Lists the notes of a folder, or of every folder of an account when the path is empty,
        -- as id, title, folder name, folder id, and modified date for each note.
        on listNotes(accountName, folderPath)
        	set theAccount to my resolveAccount(accountName)
        	set scopes to {}
        	if (count of folderPath) > 0 then
        		set scopes to {my resolveFolder(accountName, folderPath, false)}
        	else
        		tell application "Notes" to set scopes to folders of theAccount
        	end if
        	set results to {}
        	repeat with scope in scopes
        		tell application "Notes"
        			set folderName to name of scope
        			set folderID to id of scope
        			set noteIDs to id of every note of scope
        			set noteNames to name of every note of scope
        			set noteDates to modification date of every note of scope
        		end tell
        		repeat with position from 1 to (count of noteIDs)
        			set end of results to item position of noteIDs
        			set end of results to item position of noteNames
        			set end of results to folderName
        			set end of results to folderID
        			set end of results to my isoDate(item position of noteDates)
        		end repeat
        	end repeat
        	return results
        end listNotes

        -- The notes that are selected in the Notes window, as id, title, folder name, folder id, and modified date.
        on selectedNotes()
        	set results to {}
        	tell application "Notes"
        		repeat with theNote in (selection as list)
        			set theFolder to container of theNote
        			set end of results to id of theNote
        			set end of results to name of theNote
        			set end of results to name of theFolder
        			set end of results to id of theFolder
        			set end of results to my isoDate(modification date of theNote)
        		end repeat
        	end tell
        	return results
        end selectedNotes

        -- The default account and its default folder: account id, account name, folder id, folder name.
        on defaultLocation()
        	tell application "Notes"
        		set theAccount to default account
        		set theFolder to default folder of theAccount
        		return {id of theAccount, name of theAccount, id of theFolder, name of theFolder}
        	end tell
        end defaultLocation

        -- Every folder of an account, with the folders inside them, as id, name, parent id, account name, and note count.
        on listFolders(accountName)
        	set theAccount to my resolveAccount(accountName)
        	set results to {}
        	tell application "Notes" to set accountLabel to name of theAccount
        	return my collectFolders(theAccount, "", accountLabel, results, 0)
        end listFolders

        on collectFolders(parentRef, parentID, accountLabel, results, depth)
        	if depth > 10 then return results
        	repeat with theFolder in my childFolders(parentRef)
        		tell application "Notes"
        			set folderID to id of theFolder
        			set end of results to folderID
        			set end of results to name of theFolder
        			set end of results to parentID
        			set end of results to accountLabel
        			set end of results to (count of notes of theFolder) as text
        		end tell
        		set results to my collectFolders(contents of theFolder, folderID, accountLabel, results, depth + 1)
        	end repeat
        	return results
        end collectFolders

        -- Replaces a note's HTML, but only while its plain text is still expectedPlain.
        -- A locked note, or one with attachments, is refused, because the HTML would drop them.
        on updateNote(noteID, expectedPlain, newBody)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		if password protected of theNote then error "The note is locked with a password" number 4005
        		if (count of attachments of theNote) > 0 then error "The note has attachments, which replacing its text would drop" number 4006
        		considering case
        			set isCurrent to ((plaintext of theNote) is expectedPlain)
        		end considering
        		if not isCurrent then error "The note changed after it was read" number 4007
        		set body of theNote to newBody
        		return {id of theNote, name of theNote, my isoDate(modification date of theNote)}
        	end tell
        end updateNote

        -- Adds HTML to the end of a note's HTML, with the same refusals and guard as updateNote.
        on appendToNote(noteID, expectedPlain, checkExpected, addition)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		if password protected of theNote then error "The note is locked with a password" number 4005
        		if (count of attachments of theNote) > 0 then error "The note has attachments, which rewriting its text would drop" number 4006
        		if checkExpected then
        			considering case
        				set isCurrent to ((plaintext of theNote) is expectedPlain)
        			end considering
        			if not isCurrent then error "The note changed after it was read" number 4007
        		end if
        		set body of theNote to (body of theNote) & addition
        		return {id of theNote, name of theNote, my isoDate(modification date of theNote)}
        	end tell
        end appendToNote

        -- Moves a note to Recently Deleted, from which Notes can restore it. Nothing is erased.
        -- With checkExpected, only while the note's plain text is still expectedPlain.
        on deleteNote(noteID, expectedPlain, checkExpected)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		if checkExpected then
        			considering case
        				set isCurrent to ((plaintext of theNote) is expectedPlain)
        			end considering
        			if not isCurrent then error "The note changed after it was read" number 4007
        		end if
        		set theName to name of theNote
        		delete theNote
        		return {noteID, theName}
        	end tell
        end deleteNote

        -- The folder with the id, which is the id that Notes gives it.
        on findFolder(folderID)
        	tell application "Notes"
        		try
        			set theFolder to folder id folderID
        			set ignored to id of theFolder
        			return theFolder
        		on error
        			error "There is no folder with the id: " & folderID number 4002
        		end try
        	end tell
        end findFolder

        -- Moves a note into a folder, found by path (accountName and folderPath) or, when folderID is not empty, by id.
        -- It returns the note's id, which a move to another account changes, its name, and the folder's name.
        -- The move command's own result is not used: Notes returns nothing from it on some versions.
        on moveNote(noteID, accountName, folderPath, folderID)
        	set theNote to my findNote(noteID)
        	if folderID is not "" then
        		set targetFolder to my findFolder(folderID)
        	else
        		if (count of folderPath) is 0 then error "A folder path is required" number 4008
        		set targetFolder to my resolveFolder(accountName, folderPath, false)
        	end if
        	tell application "Notes"
        		set theName to name of theNote
        		set createdAt to creation date of theNote
        		set folderName to name of targetFolder
        		move theNote to targetFolder
        		set newID to noteID
        		try
        			set newID to id of theNote
        		on error
        			-- The note's id changed with the move, so find it in the folder it went to.
        			repeat with candidate in (notes of targetFolder)
        				if (name of candidate) is theName and (creation date of candidate) is createdAt then
        					set newID to id of candidate
        					exit repeat
        				end if
        			end repeat
        		end try
        		return {newID, theName, folderName}
        	end tell
        end moveNote

        -- Renames a folder, refusing a name that a sibling has.
        on renameFolder(accountName, folderPath, newName)
        	if (count of folderPath) is 0 then error "A folder path is required" number 4008
        	set theFolder to my resolveFolder(accountName, folderPath, false)
        	tell application "Notes" to set parentRef to container of theFolder
        	set existing to my findChild(parentRef, newName)
        	if existing is not missing value then error "There is already a folder named: " & newName number 4003
        	tell application "Notes"
        		set name of theFolder to newName
        		return {id of theFolder, name of theFolder}
        	end tell
        end renameFolder

        -- Deletes a folder. A folder that holds notes or folders is refused unless deleteContents is true,
        -- and then its notes go to Recently Deleted with it. The account's default folder is never deleted.
        on deleteFolder(accountName, folderPath, deleteContents)
        	if (count of folderPath) is 0 then error "A folder path is required" number 4008
        	set theAccount to my resolveAccount(accountName)
        	set theFolder to my resolveFolder(accountName, folderPath, false)
        	tell application "Notes"
        		if (id of theFolder) is (id of (default folder of theAccount)) then error "The default folder can't be deleted" number 4009
        		set noteTotal to count of notes of theFolder
        	end tell
        	set subfolderTotal to count of my childFolders(theFolder)
        	if (noteTotal > 0 or subfolderTotal > 0) and not deleteContents then
        		error "The folder holds " & noteTotal & " notes and " & subfolderTotal & " folders; pass deleteContents to delete it with them" number 4010
        	end if
        	tell application "Notes"
        		set theName to name of theFolder
        		set theID to id of theFolder
        		delete theFolder
        		return {theID, theName, noteTotal as text, subfolderTotal as text}
        	end tell
        end deleteFolder

        -- The notes of a folder and of every folder inside it, as id, title, and attachment count for each note.
        on folderNoteTree(accountName, folderPath)
        	if (count of folderPath) is 0 then error "A folder path is required" number 4008
        	return my notesUnder(my resolveFolder(accountName, folderPath, false))
        end folderNoteTree

        on notesUnder(theFolder)
        	set results to {}
        	tell application "Notes"
        		repeat with theNote in (notes of theFolder)
        			set end of results to id of theNote
        			set end of results to name of theNote
        			set end of results to (count of attachments of theNote) as text
        		end repeat
        	end tell
        	repeat with child in my childFolders(theFolder)
        		set results to results & my notesUnder(contents of child)
        	end repeat
        	return results
        end notesUnder

        -- Shows a note in the Notes window.
        on showNote(noteID)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		activate
        		show theNote
        		return {id of theNote, name of theNote}
        	end tell
        end showNote

        -- Shows a folder in the Notes window.
        on showFolder(accountName, folderPath)
        	if (count of folderPath) is 0 then error "A folder path is required" number 4008
        	set theFolder to my resolveFolder(accountName, folderPath, false)
        	tell application "Notes"
        		activate
        		show theFolder
        		return {id of theFolder, name of theFolder}
        	end tell
        end showFolder

        -- Shows an account in the Notes window.
        on showAccount(accountName)
        	set theAccount to my resolveAccount(accountName)
        	tell application "Notes"
        		activate
        		show theAccount
        		return {id of theAccount, name of theAccount}
        	end tell
        end showAccount

        -- Shows one of a note's attachments in the Notes window.
        on showAttachment(noteID, attachmentID)
        	set theNote to my findNote(noteID)
        	tell application "Notes"
        		set found to missing value
        		repeat with theAttachment in (attachments of theNote)
        			if (id of theAttachment) is attachmentID then set found to contents of theAttachment
        		end repeat
        		if found is missing value then error "The note has no attachment with the id: " & attachmentID number 4004
        		activate
        		show found
        		return {attachmentID, name of found}
        	end tell
        end showAttachment

        -- A note's attachments, as id, name, content identifier, URL, and created date for each.
        -- Some attachments, tables among them, have no name or no id, which scripting reports as missing value,
        -- so each field is read in a try and left empty when it has no value. A field is never missing from the list.
        on listAttachments(noteID)
        	set theNote to my findNote(noteID)
        	set results to {}
        	tell application "Notes"
        		repeat with theAttachment in (attachments of theNote)
        			set theID to ""
        			try
        				set theID to (id of theAttachment) as text
        			end try
        			set theName to ""
        			try
        				set theName to (name of theAttachment) as text
        			end try
        			set theURL to ""
        			try
        				set theURL to (URL of theAttachment) as text
        			end try
        			set theCID to ""
        			try
        				set theCID to (content identifier of theAttachment) as text
        			end try
        			set theCreated to ""
        			try
        				set theCreated to my isoDate(creation date of theAttachment)
        			end try
        			set end of results to theID
        			set end of results to theName
        			set end of results to theCID
        			set end of results to theURL
        			set end of results to theCreated
        		end repeat
        	end tell
        	return results
        end listAttachments

        -- Adds the file at filePath to the end of a note. Notes itself reads the file.
        on addAttachment(noteID, filePath)
        	set theNote to my findNote(noteID)
        	set theFile to POSIX file filePath
        	tell application "Notes"
        		set newAttachment to make new attachment at end of attachments of theNote with data theFile
        		return {id of newAttachment, name of newAttachment, id of theNote}
        	end tell
        end addAttachment

        -- Saves an attachment of a note to filePath. Notes itself writes the file.
        on saveAttachment(noteID, attachmentID, filePath)
        	set theNote to my findNote(noteID)
        	set theFile to POSIX file filePath
        	tell application "Notes"
        		set found to missing value
        		repeat with theAttachment in (attachments of theNote)
        			if (id of theAttachment) is attachmentID then set found to contents of theAttachment
        		end repeat
        		if found is missing value then error "The note has no attachment with the id: " & attachmentID number 4004
        		save found in theFile
        		return {attachmentID, name of found}
        	end tell
        end saveAttachment
        """

    private static func call(_ name: String, _ parameters: [NSAppleScript.Subroutine.Parameter])
        -> NSAppleScript.Subroutine
    {
        NSAppleScript.Subroutine(name, parameters)
    }

    static func getNote(_ id: String) -> NSAppleScript.Subroutine { call("getNote", [.string(id)]) }

    static func listNotes(account: String?, folder: NotesFolderPath) -> NSAppleScript.Subroutine {
        call("listNotes", [.string(account ?? ""), .strings(folder.components)])
    }

    static let selectedNotes = call("selectedNotes", [])
    static let defaultLocation = call("defaultLocation", [])

    static func listFolders(account: String?) -> NSAppleScript.Subroutine {
        call("listFolders", [.string(account ?? "")])
    }

    static func updateNote(id: String, expectedPlainText: String, bodyHTML: String) -> NSAppleScript.Subroutine {
        call("updateNote", [.string(id), .string(expectedPlainText), .string(bodyHTML)])
    }

    static func appendToNote(id: String, expectedPlainText: String?, additionHTML: String) -> NSAppleScript.Subroutine {
        call(
            "appendToNote",
            [.string(id), .string(expectedPlainText ?? ""), .boolean(expectedPlainText != nil), .string(additionHTML)]
        )
    }

    static func deleteNote(_ id: String, expectedPlainText: String?) -> NSAppleScript.Subroutine {
        call(
            "deleteNote",
            [.string(id), .string(expectedPlainText ?? ""), .boolean(expectedPlainText != nil)]
        )
    }

    /// Moves to the folder at `folder`, or to the folder with the scripting id `folderID` when it is given.
    static func moveNote(id: String, account: String?, folder: NotesFolderPath, folderID: String? = nil)
        -> NSAppleScript.Subroutine
    {
        call("moveNote", [.string(id), .string(account ?? ""), .strings(folder.components), .string(folderID ?? "")])
    }

    static func renameFolder(account: String?, folder: NotesFolderPath, newName: String) -> NSAppleScript.Subroutine {
        call("renameFolder", [.string(account ?? ""), .strings(folder.components), .string(newName)])
    }

    static func deleteFolder(account: String?, folder: NotesFolderPath, deleteContents: Bool)
        -> NSAppleScript.Subroutine
    {
        call("deleteFolder", [.string(account ?? ""), .strings(folder.components), .boolean(deleteContents)])
    }

    /// Every note in the folder and the folders inside it: id, title, and attachment count for each.
    static func folderNoteTree(account: String?, folder: NotesFolderPath) -> NSAppleScript.Subroutine {
        call("folderNoteTree", [.string(account ?? ""), .strings(folder.components)])
    }

    static func showNote(_ id: String) -> NSAppleScript.Subroutine { call("showNote", [.string(id)]) }

    static func showFolder(account: String?, folder: NotesFolderPath) -> NSAppleScript.Subroutine {
        call("showFolder", [.string(account ?? ""), .strings(folder.components)])
    }

    static func showAccount(_ account: String?) -> NSAppleScript.Subroutine {
        call("showAccount", [.string(account ?? "")])
    }

    static func showAttachment(id: String, attachmentID: String) -> NSAppleScript.Subroutine {
        call("showAttachment", [.string(id), .string(attachmentID)])
    }

    static func listAttachments(_ id: String) -> NSAppleScript.Subroutine { call("listAttachments", [.string(id)]) }

    static func addAttachment(id: String, path: String) -> NSAppleScript.Subroutine {
        call("addAttachment", [.string(id), .string(path)])
    }

    static func saveAttachment(id: String, attachmentID: String, path: String) -> NSAppleScript.Subroutine {
        call("saveAttachment", [.string(id), .string(attachmentID), .string(path)])
    }
}

/// What a note holds, read from the Notes database for a note named by its scripting id.
/// It throws when that can't be read.
typealias NotesTraitLookup = @Sendable (String) async throws -> NoteTraits

/// Refuses to rewrite a note whose body holds structure that scripting can't carry.
///
/// `notes_update` and `notes_append` set the note's whole HTML body, and the HTML that scripting
/// exports hides what the note really holds: a checklist is a plain list, a link has no `href`, and
/// a tag is an inline attachment. So the structure is read from the database (`NoteTraits`), and the
/// guard fails closed: a note whose structure can't be read is refused. A shared note is refused too,
/// because a rewrite replaces the collaborators' edits. `notes_edit` and `notes_append_rich` go through Notes' own
/// editor and keep all of these.
enum NotesRewriteGuard {
    /// What a rewrite of this note would damage, in the words used in the refusal.
    static func hazards(shared: Bool, plainText: String, traits: NoteTraits?) -> [String] {
        var found: [String] = []
        if shared { found.append("it is shared") }
        // An inline attachment, such as a tag or a link card, shows in scripting's plain text as U+FFFC.
        if plainText.contains("\u{FFFC}") { found.append("it has inline objects") }
        guard let traits else { return found }
        if traits.features.contains(.checklist) { found.append("it has a checklist") }
        if traits.features.contains(.table) { found.append("it has a table") }
        if traits.features.contains(.link) { found.append("it has links") }
        if !traits.tags.isEmpty { found.append("it has native tags") }
        return found
    }

    /// Whether scripting can rewrite a note without loss.
    enum Verdict: Equatable {
        /// Scripting can rewrite it (a locked note counts: the script refuses it with its own reason).
        case safe
        /// A rewrite would lose these.
        case structure([String])
        /// The note's structure could not be read, for this reason.
        case unchecked(String)
    }

    static let settingHint =
        "Or turn on \"Private Notes features\" in iMCP Settings under Notes: then notes_update and notes_append make this change through Notes' own editor and keep the note's structure."

    /// What stands in the way of a scripting rewrite of this note.
    static func check(_ note: NotesScriptNote, lookup: NotesTraitLookup) async -> Verdict {
        if note.isPasswordProtected { return .safe }
        // These need no database read.
        var found = hazards(shared: note.isShared, plainText: note.plainText, traits: nil)
        if note.attachmentCount > 0 { found.append("it has attachments") }
        if !found.isEmpty { return .structure(found) }
        let traits: NoteTraits
        do {
            traits = try await lookup(note.id)
        } catch {
            return .unchecked(error.localizedDescription)
        }
        found = hazards(shared: false, plainText: "", traits: traits)
        return found.isEmpty ? .safe : .structure(found)
    }

    /// The refusal for a note that scripting can't rewrite, when Notes' own editor can't be used instead.
    static func refusal(_ verdict: Verdict, tool: String) -> NotesWriteError? {
        switch verdict {
        case .safe:
            return nil
        case .structure(let found):
            return .invalid(
                "\(tool) would rewrite the whole note and lose its structure, because \(found.joined(separator: ", ")). Nothing was written. Use notes_edit to change part of this note, or notes_append_rich to add text to it. \(settingHint)"
            )
        case .unchecked(let reason):
            return .invalid(
                "\(tool) could not check the note's structure (\(reason)), so nothing was written. Use notes_edit to change part of the note, or notes_append_rich to add to it; both keep its structure. \(settingHint)"
            )
        }
    }

    /// Throws when the note can't be rewritten without loss, or when that can't be checked.
    static func requireSafeToRewrite(
        _ note: NotesScriptNote,
        tool: String,
        lookup: NotesTraitLookup
    ) async throws {
        if let refusal = refusal(await check(note, lookup: lookup), tool: tool) { throw refusal }
    }
}

/// Makes `notes_update` and `notes_append` for a note that scripting can't rewrite without loss (links, checklists,
/// tables, tags, inline objects, attachments, a shared note) through `notes_edit`'s native path instead, while
/// Private Notes features are on. That path edits the note in Notes' own editor, keeps what it doesn't touch, and
/// checks the content hash and the note's revision before it writes. Its limits stay: an edit that would change a
/// table or an attachment is refused with the reason.
///
/// `notes_append` adds the text as new paragraphs at the end. `notes_update` puts the title and body in as new
/// paragraphs at the top, then deletes the old paragraphs with `keep_attachments`, so attachments and tables stay
/// (after the new text) and everything else is replaced.
struct NotesRichRewrite: Sendable {
    /// Whether Private Notes features are on now.
    var isEnabled: @Sendable () -> Bool
    /// How many paragraphs the note has, as `notes_edit` counts them.
    var paragraphCount: @Sendable (_ scriptID: String) async throws -> Int
    /// Runs `notes_edit` with these arguments.
    var edit: @Sendable (_ arguments: [String: Any]) async throws -> [String: Any]

    static let live = NotesRichRewrite(
        isEnabled: { NotesPrivate.isEnabled(defaults: .standard) },
        paragraphCount: { id in
            let result = try await NotesPrivate.perform(
                NotesPrivate.Request(action: "structure", args: ["id": id, "paragraphs": true])
            )
            guard let paragraphs = result["paragraphs"] as? [Any] else {
                throw NotesWriteError.scriptFailed("The NotesShared bridge gave no paragraphs for the note")
            }
            return paragraphs.count
        },
        edit: { arguments in
            try await NotesPrivate.run(tool: NotesEdit.toolName, arguments: arguments, editor: NotesTopoEditing())
        }
    )

    /// The `notes_edit` arguments that add `text` at the end of the note.
    static func appendArguments(
        id: String,
        expectedHash: String,
        text: String,
        format: NotesContentFormat,
        linkify: Bool
    ) -> [String: Any] {
        let edits = chunks(paragraphs(text, format: format)).map { chunk -> [String: Any] in
            ["op": "insert_paragraphs", "paragraphs": chunk, "position": ["end": true]]
        }
        return ["id": id, "expectedContentHash": expectedHash, "linkify": linkify, "edits": edits]
    }

    /// The `notes_edit` arguments that replace the note's text with `title` and `body`, keeping its attachments and
    /// tables. `existing` is how many paragraphs the note has now.
    static func updateArguments(
        id: String,
        expectedHash: String,
        title: String,
        body: String,
        format: NotesContentFormat,
        linkify: Bool,
        existing: Int
    ) -> [String: Any] {
        let new: [[String: Any]] = [["text": title, "style": "title"]] + paragraphs(body, format: format)
        var edits: [[String: Any]] = []
        var placed = 0
        for chunk in chunks(new) {
            let position: [String: Any] = placed == 0 ? ["before": ["index": 0]] : ["after": ["index": placed - 1]]
            edits.append(["op": "insert_paragraphs", "paragraphs": chunk, "position": position])
            placed += chunk.count
        }
        if existing > 0 {
            edits.append([
                "op": "delete_range", "from": ["index": placed], "to": ["index": placed + existing - 1],
                "keep_attachments": true,
            ])
        }
        return ["id": id, "expectedContentHash": expectedHash, "linkify": linkify, "edits": edits]
    }

    private static func chunks(_ paragraphs: [[String: Any]]) -> [[[String: Any]]] {
        stride(from: 0, to: paragraphs.count, by: NotesEdit.maxParagraphs).map {
            Array(paragraphs[$0 ..< min($0 + NotesEdit.maxParagraphs, paragraphs.count)])
        }
    }

    /// The paragraphs of `text`. Markdown's headings, lists, checklists and code blocks become Notes' own styles;
    /// a link becomes its text followed by its address, and emphasis marks are dropped.
    static func paragraphs(_ text: String, format: NotesContentFormat) -> [[String: Any]] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard format == .markdown else { return lines.map { ["text": $0] } }
        var out: [[String: Any]] = []
        var inCode = false
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inCode.toggle()
                continue
            }
            if inCode {
                out.append(["text": line, "style": "monospaced"])
                continue
            }
            out.append(markdownParagraph(line))
        }
        return out
    }

    private static func markdownParagraph(_ line: String) -> [String: Any] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        func rest(_ prefix: String) -> String { inline(String(trimmed.dropFirst(prefix.count))) }
        for (prefix, checked) in [
            ("- [ ] ", false), ("* [ ] ", false), ("- [x] ", true), ("- [X] ", true), ("* [x] ", true),
        ]
        where trimmed.hasPrefix(prefix) {
            return ["text": rest(prefix), "style": "checklist", "checked": checked]
        }
        for (prefix, style) in [("### ", "subheading"), ("## ", "subheading"), ("# ", "heading")]
        where trimmed.hasPrefix(prefix) {
            return ["text": rest(prefix), "style": style]
        }
        for prefix in ["- ", "* ", "+ "] where trimmed.hasPrefix(prefix) {
            return ["text": rest(prefix), "style": "bulleted"]
        }
        if let match = trimmed.range(of: #"^\d+[.)] "#, options: .regularExpression) {
            return ["text": inline(String(trimmed[match.upperBound...])), "style": "numbered"]
        }
        if trimmed.hasPrefix("> ") { return ["text": rest("> ")] }
        return ["text": inline(line)]
    }

    /// Inline Markdown as plain text: `[text](url)` becomes `text (url)`, and `**`, `__` and backticks go.
    private static func inline(_ text: String) -> String {
        var out = text.replacingOccurrences(
            of: #"\[([^\]]*)\]\(([^)\s]+)\)"#,
            with: "$1 ($2)",
            options: .regularExpression
        )
        for mark in ["**", "__", "`"] { out = out.replacingOccurrences(of: mark, with: "") }
        return out
    }
}
