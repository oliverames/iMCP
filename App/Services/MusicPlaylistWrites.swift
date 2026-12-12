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

        on findtrack(trackName, trackArtist, trackAlbum)
            tell application id "com.apple.Music"
                set matchingTracks to (every track of library playlist 1 whose name is trackName and artist is trackArtist)
                if (count of matchingTracks) is 0 then return ""
                repeat with oneTrack in matchingTracks
                    if (album of oneTrack) is trackAlbum then return ((persistent ID of oneTrack) as text)
                end repeat
                return ((persistent ID of item 1 of matchingTracks) as text)
            end tell
        end findtrack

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

    /// Finds a library track by its name and artist, preferring the one on `album`.
    static func findTrack(name: String, artist: String, album: String) -> NSAppleScript.Subroutine {
        .init("findtrack", [.string(name), .string(artist), .string(album)])
    }

    static func removeTracks(playlistID: String, trackIDs: [String]) -> NSAppleScript.Subroutine {
        .init("removetracks", [.string(playlistID), .strings(trackIDs)])
    }
}

/// What a script returns, as values.
enum MusicPlaylistResults {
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
