import Foundation
import MCP

// Creating playlists and changing the tracks in them, through Music's scripting interface.
//
// This file holds the logic that needs no Music app, so that tests can cover it:
// checking a request, the fixed script, and shaping what it returns.
// `Music.swift` connects it to the Music service.
//
// There is deliberately no tool that deletes a playlist.
// A playlist can hold tracks that exist nowhere else in the library,
// and deleting the playlist deletes them.

/// A request that the playlist tools refuse, and the reason.
enum MusicPlaylistWriteError: LocalizedError, CustomStringConvertible, Equatable {
    case invalid(String)
    case noSuchPlaylist(String)
    case notEditable(String)
    case automationDenied
    case scriptFailed(String)

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .invalid(let message):
            return "Invalid argument: \(message)"
        case .noSuchPlaylist(let id):
            return "No playlist has ID \(id). Use music_playlists_list to find playlist IDs."
        case .notEditable(let message):
            return message
        case .automationDenied:
            return
                "Not authorized to send Apple events to Music. Enable iMCP+ in System Settings > Privacy & Security > Automation."
        case .scriptFailed(let message):
            return "Music could not complete the request: \(message)"
        }
    }
}

/// Playlist changes follow the Music service's "Allow tools that make changes" switch, like playback control.
enum MusicPlaylistWrites {
    static let toolNames: Set<String> = [
        "music_playlist_create", "music_playlist_add_tracks", "music_playlist_remove_tracks",
    ]

    /// The most tracks that one call adds or removes.
    static let maximumTracks = 100
    static let maximumNameLength = 255

    /// Checks the name of a new playlist.
    static func validatedName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MusicPlaylistWriteError.invalid("name can't be empty") }
        guard name.count <= maximumNameLength else {
            throw MusicPlaylistWriteError.invalid("name can have at most \(maximumNameLength) characters")
        }
        guard !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw MusicPlaylistWriteError.invalid("name can't contain control characters or line breaks")
        }
        return name
    }

    /// Checks a list of track IDs: one to ``maximumTracks`` persistent IDs, in uppercase, without repeats.
    static func validatedTrackIDs(from value: Value?) throws -> [String] {
        guard let value, !value.isNull else { throw MusicPlaylistWriteError.invalid("trackIDs is required") }
        guard let items = value.arrayValue else {
            throw MusicPlaylistWriteError.invalid("trackIDs must be an array of track IDs")
        }
        guard !items.isEmpty else { throw MusicPlaylistWriteError.invalid("trackIDs can't be empty") }
        var ids: [String] = []
        for item in items {
            guard let id = item.stringValue?.uppercased(), id.count == 16, id.allSatisfy(\.isHexDigit) else {
                throw MusicPlaylistWriteError.invalid(
                    "each track ID must be a 16-digit hexadecimal ID, as music_playlist_tracks lists them"
                )
            }
            if !ids.contains(id) { ids.append(id) }
        }
        guard ids.count <= maximumTracks else {
            throw MusicPlaylistWriteError.invalid("trackIDs can have at most \(maximumTracks) different IDs")
        }
        return ids
    }

    /// Checks a list of Apple Music catalog song IDs, as music_catalog_search returns them:
    /// up to ``maximumTracks`` IDs made of digits, without repeats. Absent or null is no IDs.
    static func validatedCatalogIDs(from value: Value?) throws -> [String] {
        guard let value, !value.isNull else { return [] }
        guard let items = value.arrayValue else {
            throw MusicPlaylistWriteError.invalid("catalogIDs must be an array of catalog song IDs")
        }
        var ids: [String] = []
        for item in items {
            guard let id = item.stringValue?.trimmingCharacters(in: .whitespaces),
                (1 ... 20).contains(id.count), id.allSatisfy({ $0.isASCII && $0.isNumber })
            else {
                throw MusicPlaylistWriteError.invalid(
                    "each catalog ID must be a song's numeric ID, as music_catalog_search returns it for type song"
                )
            }
            if !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    /// The track IDs and catalog IDs of one add: at least one of either, and no more than ``maximumTracks`` together.
    static func validatedAddition(
        trackIDs: Value?,
        catalogIDs: Value?
    ) throws -> (tracks: [String], catalog: [String]) {
        var catalog = try validatedCatalogIDs(from: catalogIDs)
        // A catalog ID is all digits and shorter than a persistent ID's 16 hexadecimal digits, so one
        // given in trackIDs is still a catalog song: a client with an older tool list has no other place for it.
        var libraryItems: [Value] = []
        for item in trackIDs?.arrayValue ?? [] {
            if let id = item.stringValue, id.count < 16, !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }) {
                if !catalog.contains(id) { catalog.append(id) }
            } else {
                libraryItems.append(item)
            }
        }
        let hasTracks = trackIDs.map { !$0.isNull && ($0.arrayValue == nil || !libraryItems.isEmpty) } ?? false
        guard hasTracks || !catalog.isEmpty else {
            throw MusicPlaylistWriteError.invalid("give trackIDs, catalogIDs, or both")
        }
        let tracks =
            hasTracks ? try validatedTrackIDs(from: trackIDs?.arrayValue == nil ? trackIDs : .array(libraryItems)) : []
        guard tracks.count + catalog.count <= maximumTracks else {
            throw MusicPlaylistWriteError.invalid(
                "trackIDs and catalogIDs can have at most \(maximumTracks) IDs together"
            )
        }
        return (tracks, catalog)
    }

    /// The AppleScript error numbers that the script uses.
    static let noSuchPlaylistNumber = 1003
    static let notEditableNumber = 1004
}

/// The script, and the calls to its handlers.
///
/// The script is fixed text. The name, the playlist ID, and the track IDs
/// reach it as arguments of a handler, never as part of its source.
enum MusicPlaylistScripts {
    static let source = """
        on requireplain(thePlaylist)
            tell application id "com.apple.Music"
                if (class of thePlaylist) is not user playlist then
                    error "That playlist can't be changed through iMCP+." number \(MusicPlaylistWrites.notEditableNumber)
                end if
                if smart of thePlaylist then
                    error "That is a smart playlist, which Music fills by its rules. Only playlists that you filled yourself can be changed." number \(MusicPlaylistWrites.notEditableNumber)
                end if
                if (special kind of thePlaylist) is not none then
                    error "That is a folder or a playlist that Music manages itself. Only playlists that you filled yourself can be changed." number \(MusicPlaylistWrites.notEditableNumber)
                end if
            end tell
        end requireplain

        on createplaylist(playlistName)
            tell application id "com.apple.Music"
                set newPlaylist to make new user playlist with properties {name:playlistName}
                return {persistent ID of newPlaylist, name of newPlaylist}
            end tell
        end createplaylist

        on addtracks(playlistID, trackIDs)
            tell application id "com.apple.Music"
                set matchingPlaylists to (every user playlist whose persistent ID is playlistID)
                if (count of matchingPlaylists) is 0 then error "No playlist has that ID." number \(MusicPlaylistWrites.noSuchPlaylistNumber)
                set thePlaylist to item 1 of matchingPlaylists
                my requireplain(thePlaylist)
                set countBefore to count of tracks of thePlaylist
                set addedIDs to {}
                set missingIDs to {}
                repeat with oneID in trackIDs
                    set theID to contents of oneID
                    set matchingTracks to (every track of library playlist 1 whose persistent ID is theID)
                    if (count of matchingTracks) is 0 then
                        set end of missingIDs to theID
                    else
                        duplicate (item 1 of matchingTracks) to thePlaylist
                        set end of addedIDs to theID
                    end if
                end repeat
                return {name of thePlaylist, countBefore, count of tracks of thePlaylist, addedIDs, missingIDs}
            end tell
        end addtracks

        on findtracks(trackNames, trackArtists, trackAlbums)
            tell application id "com.apple.Music"
                set foundIDs to {}
                repeat with i from 1 to (count of trackNames)
                    set trackName to (item i of trackNames) as text
                    set trackArtist to (item i of trackArtists) as text
                    set trackAlbum to (item i of trackAlbums) as text
                    set matchingTracks to (every track of library playlist 1 whose name is trackName and artist is trackArtist)
                    set foundID to ""
                    if (count of matchingTracks) > 0 then
                        set foundID to ((persistent ID of item 1 of matchingTracks) as text)
                        repeat with oneTrack in matchingTracks
                            if (album of oneTrack) is trackAlbum then
                                set foundID to ((persistent ID of oneTrack) as text)
                                exit repeat
                            end if
                        end repeat
                    end if
                    set end of foundIDs to foundID
                end repeat
                return foundIDs
            end tell
        end findtracks

        on removetracks(playlistID, trackIDs)
            tell application id "com.apple.Music"
                set matchingPlaylists to (every user playlist whose persistent ID is playlistID)
                if (count of matchingPlaylists) is 0 then error "No playlist has that ID." number \(MusicPlaylistWrites.noSuchPlaylistNumber)
                set thePlaylist to item 1 of matchingPlaylists
                my requireplain(thePlaylist)
                set countBefore to count of tracks of thePlaylist
                set takenOutIDs to {}
                set missingIDs to {}
                repeat with oneID in trackIDs
                    set theID to contents of oneID
                    if (count of (every track of thePlaylist whose persistent ID is theID)) is 0 then
                        set end of missingIDs to theID
                    else
                        delete (every track of thePlaylist whose persistent ID is theID)
                        set end of takenOutIDs to theID
                    end if
                end repeat
                return {name of thePlaylist, countBefore, count of tracks of thePlaylist, takenOutIDs, missingIDs}
            end tell
        end removetracks
        """

    static func createPlaylist(name: String) -> NSAppleScript.Subroutine {
        .init("createplaylist", [.string(name)])
    }

    static func addTracks(playlistID: String, trackIDs: [String]) -> NSAppleScript.Subroutine {
        .init("addtracks", [.string(playlistID), .strings(trackIDs)])
    }

    /// Finds library tracks by name and artist, preferring the one on the album, in one run.
    /// The answer has one persistent ID per song, in order, empty for a song that isn't in the library.
    static func findTracks(_ songs: [MusicCatalogAdd.Song]) -> NSAppleScript.Subroutine {
        .init(
            "findtracks",
            [.strings(songs.map(\.title)), .strings(songs.map(\.artistName)), .strings(songs.map(\.albumTitle))]
        )
    }

    static func removeTracks(playlistID: String, trackIDs: [String]) -> NSAppleScript.Subroutine {
        .init("removetracks", [.string(playlistID), .strings(trackIDs)])
    }
}

/// Adding Apple Music catalog songs to a playlist: the songs of one call and how far each has got.
///
/// A catalog song has to be in the library before Music's scripting can put it in a playlist, and
/// Music shows a song some seconds after the library takes it. So a call looks up, adds and waits for
/// all of its songs together, and a large call does that as a job that the caller checks on.
enum MusicCatalogAdd {
    /// The most catalog songs a call handles before it answers; a larger call becomes a job.
    static let inlineLimit = 8
    /// How long a call that answers itself waits for Music to show its songs.
    static let inlineWait: Duration = .seconds(30)
    /// How long a job keeps looking for songs Music hasn't shown yet.
    static let jobWait: Duration = .seconds(600)
    /// How many songs one library request or one lookup script takes.
    static let chunkSize = 25

    struct Song: Equatable, Sendable {
        let catalogID: String
        var title = ""
        var artistName = ""
        var albumTitle = ""
        /// The track's persistent ID once Music shows it.
        var trackID: String?
        var addedToLibrary = false
        var addedToPlaylist = false
        var error: String?

        /// Whether the song still has to appear in Music.
        var isAwaited: Bool { trackID == nil && error == nil }

        func value(finished: Bool) -> Value {
            var object: [String: Value] = ["catalogID": .string(catalogID)]
            if !title.isEmpty { object["title"] = .string(title) }
            if !artistName.isEmpty { object["artistName"] = .string(artistName) }
            if let trackID { object["trackID"] = .string(trackID) }
            if let error {
                object["error"] = .string(error)
            } else {
                object["addedToLibrary"] = .bool(addedToLibrary)
                if isAwaited {
                    object["pending"] = true
                    if finished {
                        object["note"] =
                            "The song was added to the library, but Music hasn't shown it yet. Call again with the same catalog ID to add it to the playlist."
                    }
                }
            }
            return .object(object)
        }
    }

    /// The tracks to add to the playlist now, keeping the order that was asked for: the songs from
    /// `start` on that Music shows, up to the first one still awaited. With `final`, awaited songs are
    /// passed over, because nothing more is coming. Returns the persistent IDs and where the next run starts.
    static func nextRun(of songs: [Song], from start: Int, final: Bool) -> (trackIDs: [String], next: Int) {
        var trackIDs: [String] = []
        var index = start
        while index < songs.count {
            let song = songs[index]
            if let trackID = song.trackID {
                if !song.addedToPlaylist { trackIDs.append(trackID) }
            } else if song.isAwaited, !final {
                break
            }
            index += 1
        }
        return (trackIDs, index)
    }

    /// One job: a large call's songs, kept while the app runs.
    struct Job: Sendable {
        let id: String
        let playlistID: String
        var songs: [Song]
        var isFinished = false
        var failure: String?
        let startedAt: Date
        var finishedAt: Date?
        var timing: [String: Double] = [:]

        func value(now: Date = Date()) -> Value {
            let added = songs.filter(\.addedToPlaylist).count
            let failed = songs.filter { $0.error != nil }.count
            var object: [String: Value] = [
                "jobID": .string(id),
                "id": .string(playlistID),
                "status": .string(isFinished ? "finished" : "running"),
                "total": .int(songs.count),
                "addedToPlaylist": .int(added),
                "failed": .int(failed),
                "pending": .int(songs.count - added - failed),
                "secondsElapsed": .double(((finishedAt ?? now).timeIntervalSince(startedAt) * 10).rounded() / 10),
                "timing": .object(timing.mapValues { .double(($0 * 10).rounded() / 10) }),
                // Only the songs that need attention get a line: the failed ones, and at the end the ones
                // Music never showed.
                "catalog": .array(
                    songs.filter { $0.error != nil || (isFinished && !$0.addedToPlaylist) }
                        .map { $0.value(finished: isFinished) }
                ),
            ]
            if let failure { object["error"] = .string(failure) }
            if !isFinished {
                object["note"] =
                    "Still working. Call music_playlist_add_tracks again with only jobID to see how far it is."
            } else if added + failed < songs.count {
                object["note"] =
                    "Music hasn't shown the pending songs yet. They are in the library; send their catalogIDs again later to add them to the playlist."
            }
            return .object(object)
        }
    }

    /// The jobs of this run of the app. A job is gone when iMCP+ quits; its songs stay in the library.
    actor Jobs {
        static let shared = Jobs()
        private var jobs: [String: Job] = [:]
        private var order: [String] = []
        private let limit = 50

        func start(playlistID: String, songs: [Song]) -> Job {
            let job = Job(
                id: String(UUID().uuidString.prefix(8)).lowercased(),
                playlistID: playlistID,
                songs: songs,
                startedAt: Date()
            )
            jobs[job.id] = job
            order.append(job.id)
            while order.count > limit { jobs[order.removeFirst()] = nil }
            return job
        }

        func update(_ id: String, _ change: (inout Job) -> Void) {
            guard var job = jobs[id] else { return }
            change(&job)
            jobs[id] = job
        }

        func job(_ id: String) -> Job? { jobs[id.lowercased()] }
    }
}

/// What a script returns, as values.
enum MusicPlaylistResults {
    /// The strings of a list a script returned, in order, keeping empty ones.
    static func strings(ofList descriptor: NSAppleEventDescriptor) -> [String] {
        guard descriptor.descriptorType == typeAEList, descriptor.numberOfItems > 0 else { return [] }
        return (1 ... descriptor.numberOfItems).map { descriptor.atIndex($0)?.stringValue ?? "" }
    }

    private static func strings(of descriptor: NSAppleEventDescriptor) -> [String] {
        guard descriptor.descriptorType == typeAEList, descriptor.numberOfItems > 0 else { return [] }
        return (1 ... descriptor.numberOfItems).compactMap { descriptor.atIndex($0)?.stringValue }
    }

    static func created(from descriptor: NSAppleEventDescriptor) throws -> Value {
        guard descriptor.numberOfItems >= 2,
            let id = descriptor.atIndex(1)?.stringValue,
            let name = descriptor.atIndex(2)?.stringValue
        else { throw MusicPlaylistWriteError.scriptFailed("Music returned an unexpected answer") }
        return ["id": .string(id), "name": .string(name), "trackCount": 0]
    }

    /// The answer of `addtracks` and `removetracks`: the playlist's name,
    /// its track counts before and after, the IDs that were changed, and the IDs that weren't found.
    static func changed(
        from descriptor: NSAppleEventDescriptor,
        playlistID: String,
        changedKey: String
    ) throws -> Value {
        guard descriptor.numberOfItems >= 5,
            let name = descriptor.atIndex(1)?.stringValue,
            let descriptorBefore = descriptor.atIndex(2),
            let descriptorAfter = descriptor.atIndex(3),
            let changed = descriptor.atIndex(4),
            let missing = descriptor.atIndex(5)
        else { throw MusicPlaylistWriteError.scriptFailed("Music returned an unexpected answer") }
        return [
            "id": .string(playlistID),
            "name": .string(name),
            "trackCountBefore": .int(Int(descriptorBefore.int32Value)),
            "trackCountAfter": .int(Int(descriptorAfter.int32Value)),
            changedKey: .array(strings(of: changed).map(Value.string)),
            "notFound": .array(strings(of: missing).map(Value.string)),
        ]
    }
}
