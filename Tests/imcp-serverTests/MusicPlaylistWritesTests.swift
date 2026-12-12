import AppKit
import Foundation
import MCP
import XCTest

/// These tests send no Apple events to Music, and use a private `UserDefaults` suite.
final class MusicPlaylistWritesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "MusicPlaylistWritesTests.\(UUID().uuidString)"
        defaults = TestDefaults.suite(named: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - The setting

    func testEveryPlaylistWriteToolIsAWriteAndThereIsNoDeleteTool() {
        let tools = MusicService.shared.tools
        let names = Set(tools.map(\.name))
        XCTAssertTrue(MusicPlaylistWrites.toolNames.isSubset(of: names))
        XCTAssertTrue(MusicPlaylistWrites.toolNames.isSubset(of: MusicService.shared.writeToolNames))
        XCTAssertFalse(names.contains { $0.contains("delete") })
        // Playlist writes follow the Music service's normal write switch.
        defaults.set(false, forKey: ServiceWrites.settingKey(forService: MusicService.shared.serviceID))
        let listed = Set(MusicService.shared.listedTools(defaults: defaults).map(\.name))
        XCTAssertTrue(listed.isDisjoint(with: MusicPlaylistWrites.toolNames))
        // The read tools stay available whatever the settings say.
        for name in ["music_playlists_list", "music_playlist_tracks"] {
            XCTAssertEqual(tools.first { $0.name == name }?.isWrite, false, name)
        }
    }

    // MARK: - Arguments

    func testNamesAreTrimmedAndLimited() throws {
        XCTAssertEqual(try MusicPlaylistWrites.validatedName("  Road trip \n"), "Road trip")
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedName("   "))
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedName("a\u{0}b"))
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedName("a\tb"))
        XCTAssertThrowsError(
            try MusicPlaylistWrites.validatedName(
                String(repeating: "n", count: MusicPlaylistWrites.maximumNameLength + 1)
            )
        )
        XCTAssertNoThrow(
            try MusicPlaylistWrites.validatedName(String(repeating: "n", count: MusicPlaylistWrites.maximumNameLength))
        )
    }

    func testTrackIDsAreUppercasedAndDeduplicated() throws {
        let ids = try MusicPlaylistWrites.validatedTrackIDs(
            from: .array(["0123456789abcdef", "0123456789ABCDEF", "FEDCBA9876543210"])
        )
        XCTAssertEqual(ids, ["0123456789ABCDEF", "FEDCBA9876543210"])
    }

    func testBadTrackIDsAreRefused() {
        let tooMany = Value.array(
            (0 ..< MusicPlaylistWrites.maximumTracks + 1).map { .string(String(format: "%016X", $0)) }
        )
        for value: Value? in [
            nil, .null, .string("0123456789ABCDEF"), .array([]), .array([.int(1)]), .array(["short"]),
            .array(["0123456789ABCDEG"]), .array(["0123456789ABCDEF0"]), .array(["\" & (do shell script \"id\") & \""]),
            tooMany,
        ] {
            XCTAssertThrowsError(try MusicPlaylistWrites.validatedTrackIDs(from: value), "\(String(describing: value))")
        }
        XCTAssertNoThrow(
            try MusicPlaylistWrites.validatedTrackIDs(
                from: .array((0 ..< MusicPlaylistWrites.maximumTracks).map { .string(String(format: "%016X", $0)) })
            )
        )
    }

    // MARK: - Scripts

    /// A playlist name that tries to end its string and run a command stays an argument.
    func testCallerTextReachesTheScriptOnlyAsAnArgument() throws {
        let hostile = "x\" & (do shell script \"id\") & \"\n\\"
        let call = MusicPlaylistScripts.createPlaylist(name: hostile)
        XCTAssertEqual(call.parameters, [.string(hostile)])
        XCTAssertFalse(MusicPlaylistScripts.source.contains("do shell script"))

        let event = call.event()
        let arguments = try XCTUnwrap(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
        XCTAssertEqual(arguments.atIndex(1)?.stringValue, hostile)

        let ids = ["0123456789ABCDEF", "FEDCBA9876543210"]
        let add = MusicPlaylistScripts.addTracks(playlistID: "AAAAAAAAAAAAAAAA", trackIDs: ids)
        XCTAssertEqual(add.name, "addtracks")
        XCTAssertEqual(add.parameters, [.string("AAAAAAAAAAAAAAAA"), .strings(ids)])
        let list = try XCTUnwrap(add.event().paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.atIndex(2))
        XCTAssertEqual(list.numberOfItems, 2)
        XCTAssertEqual(list.atIndex(2)?.stringValue, "FEDCBA9876543210")
    }

    func testTheScriptNeverDeletesAPlaylistOrATrackFromTheLibrary() {
        let source = MusicPlaylistScripts.source
        // The only delete is of tracks of the playlist that was checked, never of a playlist or the library.
        let deletes = source.split(separator: "\n").filter { $0.contains("delete") }
        XCTAssertEqual(deletes.count, 1)
        XCTAssertTrue(deletes[0].contains("every track of thePlaylist whose persistent ID"), "\(deletes[0])")
        // Both editing handlers check that the playlist is a plain user playlist first.
        XCTAssertEqual(source.components(separatedBy: "my requireplain(thePlaylist)").count - 1, 2)
    }

    func testTheScriptCompilesWhereMusicIsInstalled() throws {
        guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") != nil else {
            throw XCTSkip("Music isn't installed")
        }
        var errorInfo: NSDictionary?
        let script = try XCTUnwrap(NSAppleScript(source: MusicPlaylistScripts.source))
        XCTAssertTrue(script.compileAndReturnError(&errorInfo), String(describing: errorInfo))
    }

    // MARK: - Results

    func testAnswersAreShapedIntoValues() throws {
        func list(_ items: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
            let list = NSAppleEventDescriptor.list()
            for (index, item) in items.enumerated() { list.insert(item, at: index + 1) }
            return list
        }
        func text(_ string: String) -> NSAppleEventDescriptor { NSAppleEventDescriptor(string: string) }

        let answer = list([
            text("Road trip"), NSAppleEventDescriptor(int32: 3), NSAppleEventDescriptor(int32: 4),
            list([text("0123456789ABCDEF")]), list([text("FEDCBA9876543210")]),
        ])
        XCTAssertEqual(
            try MusicPlaylistResults.changed(from: answer, playlistID: "AAAAAAAAAAAAAAAA", changedKey: "added"),
            [
                "id": "AAAAAAAAAAAAAAAA", "name": "Road trip", "trackCountBefore": 3, "trackCountAfter": 4,
                "added": ["0123456789ABCDEF"], "notFound": ["FEDCBA9876543210"],
            ]
        )
        XCTAssertThrowsError(try MusicPlaylistResults.changed(from: list([]), playlistID: "A", changedKey: "added"))
        XCTAssertEqual(
            try MusicPlaylistResults.created(from: list([text("ID"), text("Mix")])),
            ["id": "ID", "name": "Mix", "trackCount": 0]
        )
    }

    func testCatalogIDsAreNumericSongIDsWithoutRepeats() throws {
        XCTAssertEqual(try MusicPlaylistWrites.validatedCatalogIDs(from: nil), [])
        XCTAssertEqual(
            try MusicPlaylistWrites.validatedCatalogIDs(from: ["1440857781", " 1440857781", "310730204"]),
            ["1440857781", "310730204"]
        )
        for bad: Value in [["pl.u-abc"], ["i.B0xyz"], [""], [12], "1440857781", ["12a"]] {
            XCTAssertThrowsError(try MusicPlaylistWrites.validatedCatalogIDs(from: bad), "\(bad)")
        }
    }

    func testAnAdditionNeedsTrackOrCatalogIDsAndCapsThemTogether() throws {
        let track = "0123456789ABCDEF"
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedAddition(trackIDs: nil, catalogIDs: nil))
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedAddition(trackIDs: [], catalogIDs: nil))
        let catalogOnly = try MusicPlaylistWrites.validatedAddition(trackIDs: nil, catalogIDs: ["1440857781"])
        XCTAssertEqual(catalogOnly.tracks, [])
        XCTAssertEqual(catalogOnly.catalog, ["1440857781"])
        let both = try MusicPlaylistWrites.validatedAddition(trackIDs: [.string(track)], catalogIDs: ["1"])
        XCTAssertEqual(both.tracks, [track])
        // A catalog ID in trackIDs is still a catalog song.
        let mixed = try MusicPlaylistWrites.validatedAddition(
            trackIDs: [.string(track), "1451077338"],
            catalogIDs: nil
        )
        XCTAssertEqual(mixed.tracks, [track])
        XCTAssertEqual(mixed.catalog, ["1451077338"])
        let many: Value = .array((1 ... MusicPlaylistWrites.maximumTracks).map { .string(String($0)) })
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedAddition(trackIDs: [.string(track)], catalogIDs: many))
    }

    func testTheFindHandlerTakesTheSongsAsArguments() {
        let songs = [
            MusicCatalogAdd.Song(catalogID: "1", title: "A \" quote", artistName: "B", albumTitle: "C"),
            MusicCatalogAdd.Song(catalogID: "2", title: "D", artistName: "E", albumTitle: ""),
        ]
        let call = MusicPlaylistScripts.findTracks(songs)
        XCTAssertEqual(call.name, "findtracks")
        XCTAssertEqual(call.parameters, [.strings(["A \" quote", "D"]), .strings(["B", "E"]), .strings(["C", ""])])
        XCTAssertTrue(MusicPlaylistScripts.source.contains("on findtracks(trackNames, trackArtists, trackAlbums)"))
    }

    /// Songs go into the playlist in the order asked for: a song Music hasn't shown yet holds back the
    /// ones after it until it appears, or until nothing more is coming.
    func testCatalogSongsReachThePlaylistInOrder() {
        func song(_ id: String, track: String? = nil, error: String? = nil, added: Bool = false)
            -> MusicCatalogAdd.Song
        {
            MusicCatalogAdd.Song(catalogID: id, trackID: track, addedToPlaylist: added, error: error)
        }
        var songs = [song("1", track: "T1"), song("2", error: "gone"), song("3"), song("4", track: "T4")]
        var run = MusicCatalogAdd.nextRun(of: songs, from: 0, final: false)
        XCTAssertEqual(run.trackIDs, ["T1"])
        XCTAssertEqual(run.next, 2)

        // Nothing more until song 3 shows up.
        run = MusicCatalogAdd.nextRun(of: songs, from: 2, final: false)
        XCTAssertEqual(run.trackIDs, [])
        XCTAssertEqual(run.next, 2)
        songs[2].trackID = "T3"
        run = MusicCatalogAdd.nextRun(of: songs, from: 2, final: false)
        XCTAssertEqual(run.trackIDs, ["T3", "T4"])
        XCTAssertEqual(run.next, 4)

        // At the end, a song that never showed up is passed over and stays pending.
        let late = [song("1"), song("2", track: "T2")]
        run = MusicCatalogAdd.nextRun(of: late, from: 0, final: true)
        XCTAssertEqual(run.trackIDs, ["T2"])
        XCTAssertEqual(late[0].value(finished: true).objectValue?["pending"], true)
        XCTAssertNil(late[1].value(finished: true).objectValue?["pending"])
    }

    func testAJobReportsItsCountsAndOnlyTheSongsStillOutstanding() async throws {
        let jobs = MusicCatalogAdd.Jobs()
        let job = await jobs.start(
            playlistID: "0123456789ABCDEF",
            songs: ["1", "2", "3"].map { MusicCatalogAdd.Song(catalogID: $0) }
        )
        await jobs.update(job.id) { job in
            job.songs[0].trackID = "T1"
            job.songs[0].addedToPlaylist = true
            job.songs[1].error = "No song in the Apple Music catalog has this ID."
        }
        let found = await jobs.job(job.id.uppercased())
        let running = try XCTUnwrap(found?.value().objectValue)
        XCTAssertEqual(running["status"], "running")
        XCTAssertEqual(running["total"], 3)
        XCTAssertEqual(running["addedToPlaylist"], 1)
        XCTAssertEqual(running["failed"], 1)
        XCTAssertEqual(running["pending"], 1)
        // While it runs only the failed song is listed; at the end the one Music never showed is too.
        XCTAssertEqual(running["catalog"]?.arrayValue?.count, 1)
        await jobs.update(job.id) { $0.isFinished = true }
        let done = await jobs.job(job.id)
        XCTAssertEqual(done?.value().objectValue?["status"], "finished")
        XCTAssertEqual(done?.value().objectValue?["catalog"]?.arrayValue?.count, 2)
        let missing = await jobs.job("nope")
        XCTAssertNil(missing)
    }
}
