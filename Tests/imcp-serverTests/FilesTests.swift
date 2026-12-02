import Foundation
import MCP
import XCTest

/// These tests use temporary folders only.
final class FilesTests: XCTestCase {
    private var temporary: URL!
    /// The shared folder, `<temporary>/Shared`.
    private var shared: URL!
    /// A folder next to the shared one, whose name starts with the shared folder's name.
    private var sibling: URL!
    private var access: FilesAccess!
    /// Where replaced files go in these tests, instead of the person's Trash.
    private var replacedFiles: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("imcp-files-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // Resolve /var to /private/var, as the app does for a shared folder.
        temporary = URL(fileURLWithPath: try XCTUnwrap(FilesAccess.realPath(base.path)))
        shared = temporary.appendingPathComponent("Shared")
        sibling = temporary.appendingPathComponent("Shared-private")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        access = FilesAccess(roots: [FilesRoot(name: "Shared", url: shared)])
        replacedFiles = temporary.appendingPathComponent("Replaced")
        try FileManager.default.createDirectory(at: replacedFiles, withIntermediateDirectories: true)
        let folder = replacedFiles.path
        FilesOperations.replacedFileTrash = { name, parent, displayPath, _ in
            let destination = folder + "/" + name
            guard renameat(parent.fd, name, AT_FDCWD, destination) == 0 else {
                throw FilesError.trashUnverified(displayPath)
            }
            return destination
        }
    }

    override func tearDownWithError() throws {
        FilesOperations.replacedFileTrash = FilesOperations.trashEntry
        try? FileManager.default.removeItem(at: temporary)
    }

    private func write(_ text: String, to name: String, in directory: URL? = nil) throws -> URL {
        let url = (directory ?? shared).appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func text(at url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    private func link(_ name: String, to target: URL) throws {
        try FileManager.default.createSymbolicLink(
            at: shared.appendingPathComponent(name),
            withDestinationURL: target
        )
    }

    private func assertRefused(
        _ path: String,
        _ expected: (FilesError) -> Bool,
        followingFinalSymlink: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try access.resolve(path, followingFinalSymlink: followingFinalSymlink),
            file: file,
            line: line
        ) {
            guard let error = $0 as? FilesError else { return XCTFail("\($0)", file: file, line: line) }
            XCTAssertTrue(expected(error), "\(error)", file: file, line: line)
        }
    }

    // MARK: - Confinement

    func testResolvesPathsInsideTheSharedFolder() throws {
        _ = try write("a", to: "a.txt")
        let file = try access.resolve("Shared/a.txt")
        XCTAssertEqual(file.url, shared.appendingPathComponent("a.txt"))
        XCTAssertEqual(file.displayPath, "Shared/a.txt")
        XCTAssertTrue(try access.resolve("Shared").isRoot)
        XCTAssertEqual(try access.resolve("Shared/./a.txt").displayPath, "Shared/a.txt")
        // A file that doesn't exist yet resolves, so that it can be created.
        XCTAssertEqual(try access.resolve("Shared/new/deeper.txt").url, shared.appendingPathComponent("new/deeper.txt"))
    }

    func testRefusesParentComponentsAndAbsolutePaths() {
        assertRefused("Shared/../Shared-private/x") { if case .invalidPath = $0 { true } else { false } }
        assertRefused("Shared/a/../../x") { if case .invalidPath = $0 { true } else { false } }
        assertRefused("/etc/passwd") { if case .invalidPath = $0 { true } else { false } }
        assertRefused("~/Documents") { if case .invalidPath = $0 { true } else { false } }
        assertRefused("") { if case .invalidPath = $0 { true } else { false } }
        assertRefused("Shared/a\0b") { if case .invalidPath = $0 { true } else { false } }
    }

    func testRefusesAFolderThatIsNotShared() {
        assertRefused("Shared-private/x") { if case .unknownFolder = $0 { true } else { false } }
        assertRefused("shared/x") { if case .unknownFolder = $0 { true } else { false } }
        XCTAssertThrowsError(try FilesAccess(roots: []).resolve("Shared/x")) {
            XCTAssertEqual($0 as? FilesError, .noFolders)
        }
    }

    func testRefusesASymlinkToAPlaceOutsideTheSharedFolder() throws {
        let outside = try write("secret", to: "secret.txt", in: sibling)
        try link("to-file", to: outside)
        try link("to-folder", to: sibling)
        try link("to-etc", to: URL(fileURLWithPath: "/etc"))
        assertRefused("Shared/to-file") { if case .escapesFolder = $0 { true } else { false } }
        assertRefused("Shared/to-folder/secret.txt") { if case .escapesFolder = $0 { true } else { false } }
        // Creating a file through a link to an outside folder is refused as well.
        assertRefused("Shared/to-folder/new.txt") { if case .escapesFolder = $0 { true } else { false } }
        assertRefused("Shared/to-etc/hosts") { if case .escapesFolder = $0 { true } else { false } }
        // Nothing was created outside.
        XCTAssertFalse(FileManager.default.fileExists(atPath: sibling.appendingPathComponent("new.txt").path))
    }

    func testAllowsASymlinkThatStaysInside() throws {
        _ = try write("a", to: "a.txt")
        try link("inside", to: shared.appendingPathComponent("a.txt"))
        XCTAssertEqual(try access.resolve("Shared/inside").url, shared.appendingPathComponent("a.txt"))
    }

    func testRefusesADanglingSymlink() throws {
        try link("dangling", to: shared.appendingPathComponent("missing.txt"))
        assertRefused("Shared/dangling") { if case .danglingSymlink = $0 { true } else { false } }
        // Moving or trashing acts on the link, which is inside the folder.
        let item = try access.resolve("Shared/dangling", followingFinalSymlink: false)
        XCTAssertEqual(item.url, shared.appendingPathComponent("dangling"))
    }

    func testActingOnALinkDoesNotFollowItOutside() throws {
        let outside = try write("secret", to: "secret.txt", in: sibling)
        try link("to-file", to: outside)
        let item = try access.resolve("Shared/to-file", followingFinalSymlink: false)
        XCTAssertEqual(item.url, shared.appendingPathComponent("to-file"))
        // Trashing it removes the link and leaves what it points to.
        XCTAssertThrowsError(try access.resolve("Shared/to-file/../x"))
    }

    func testRefusesARootThatMovedOrBecameALink() throws {
        let moved = FilesAccess(roots: [FilesRoot(name: "Gone", url: temporary.appendingPathComponent("Gone"))])
        XCTAssertThrowsError(try moved.resolve("Gone/x")) {
            XCTAssertEqual($0 as? FilesError, .folderUnavailable("Gone"))
        }
        let alias = temporary.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: shared)
        let linked = FilesAccess(roots: [FilesRoot(name: "Alias", url: alias)])
        XCTAssertThrowsError(try linked.resolve("Alias/x")) {
            XCTAssertEqual($0 as? FilesError, .folderUnavailable("Alias"))
        }
    }

    // MARK: - Photos libraries

    func testRefusesAPhotosLibraryAndWhatIsInsideIt() throws {
        let library = shared.appendingPathComponent("Photos Library.photoslibrary")
        try FileManager.default.createDirectory(
            at: library.appendingPathComponent("database"),
            withIntermediateDirectories: true
        )
        _ = try write("db", to: "Photos.sqlite", in: library.appendingPathComponent("database"))
        for path in [
            "Shared/Photos Library.photoslibrary",
            "Shared/Photos Library.photoslibrary/database/Photos.sqlite",
            "Shared/Other.PhotosLibrary/x",
            "Shared/Photos Library.photoslibrary/new.txt",
        ] {
            assertRefused(path) { if case .photosLibrary = $0 { true } else { false } }
        }
        // A link inside the folder to a library inside the folder is refused after resolution.
        try link("shortcut", to: library)
        assertRefused("Shared/shortcut/database") { if case .photosLibrary = $0 { true } else { false } }
        assertRefused("Shared/shortcut") { if case .photosLibrary = $0 { true } else { false } }
    }

    func testListingAndSearchSkipPhotosLibraries() throws {
        let library = shared.appendingPathComponent("Photos Library.photoslibrary")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        _ = try write("needle", to: "inside.txt", in: library)
        _ = try write("needle", to: "outside.txt")

        let listing = try FilesOperations.list(
            try access.resolve("Shared"),
            glob: nil,
            includeHidden: false,
            offset: 0,
            limit: 100
        )
        XCTAssertEqual(
            listing.objectValue?["entries"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue },
            ["outside.txt"]
        )

        let result = try FilesOperations.search(
            in: [try access.resolve("Shared")],
            name: nil,
            content: "needle",
            includeHidden: false,
            limit: 10,
            seconds: 5
        )
        XCTAssertEqual(result.objectValue?["matches"]?.arrayValue?.count, 1)
    }

    func testTheStoreRefusesToShareAPhotosLibrary() throws {
        let suite = "imcp-files-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = FilesRootStore(defaults: defaults)

        let library = shared.appendingPathComponent("Photos Library.photoslibrary")
        let inside = library.appendingPathComponent("originals")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        for url in [library, inside] {
            XCTAssertThrowsError(try store.add(url)) {
                guard case FilesRootStore.AddError.photosLibrary = $0 else { return XCTFail("\($0)") }
            }
        }
        // A link to a library is refused after it is resolved.
        try link("shortcut", to: library)
        XCTAssertThrowsError(try store.add(shared.appendingPathComponent("shortcut")))
        XCTAssertThrowsError(try store.add(URL(fileURLWithPath: "/"))) {
            guard case FilesRootStore.AddError.wholeDisk = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(store.grants().isEmpty)
    }

    func testRiskyFoldersAreClassifiedForAWarning() {
        func risk(_ path: String) -> FilesRootStore.Risk? {
            FilesRootStore.risk(
                ofPath: path,
                home: "/Users/me",
                volumeRoots: ["/", "/System/Volumes/Data", "/Volumes/Backup"]
            )
        }
        XCTAssertEqual(risk("/Users/me"), .home)
        XCTAssertEqual(risk("/users/ME"), .home, "names are compared ignoring case")
        XCTAssertEqual(risk("/Users/me/Library"), .library)
        XCTAssertEqual(risk("/Users/me/Library/LaunchAgents"), .library)
        XCTAssertEqual(risk("/Users"), .containsHome)
        XCTAssertEqual(risk("/"), .containsHome)
        XCTAssertEqual(risk("/Volumes/Backup"), .volumeRoot("Backup"))
        XCTAssertEqual(risk("/Volumes/USB"), .volumeRoot("USB"), "anything mounted under /Volumes")
        XCTAssertEqual(risk("/System/Volumes/Data"), .volumeRoot("Data"))
        XCTAssertNil(risk("/Users/me/Documents"))
        XCTAssertNil(risk("/Users/me/Libraryish"))
        XCTAssertNil(risk("/Users/other"))
        XCTAssertNil(risk("/Volumes/Backup/Projects"))
        XCTAssertNil(risk("/Users/me/Documents/Library"))
    }

    func testTheChosenFolderIsClassifiedFromTheFileSystem() throws {
        XCTAssertNil(FilesRootStore.risk(of: shared))
        let home = try XCTUnwrap(getpwuid(getuid())).pointee.pw_dir.map { String(cString: $0) }
        XCTAssertEqual(FilesRootStore.risk(of: URL(fileURLWithPath: try XCTUnwrap(home))), .home)
    }

    func testUniqueNamesForFoldersWithTheSameName() {
        XCTAssertEqual(FilesRootStore.uniqueName("Docs", among: []), "Docs")
        XCTAssertEqual(FilesRootStore.uniqueName("Docs", among: ["Docs"]), "Docs 2")
        XCTAssertEqual(FilesRootStore.uniqueName("Docs", among: ["Docs", "Docs 2"]), "Docs 3")
    }

    // MARK: - Listing and paging

    func testPagingCoversEveryItemOnce() {
        let items = Array(1 ... 7)
        var seen: [Int] = []
        var offset = 0
        while true {
            let page = FilesPaging.page(of: items, offset: offset, limit: 3)
            seen += page.items
            guard let next = page.nextOffset else { break }
            offset = next
        }
        XCTAssertEqual(seen, items)
        XCTAssertNil(FilesPaging.page(of: items, offset: 4, limit: 3).nextOffset)
        XCTAssertEqual(FilesPaging.page(of: items, offset: 99, limit: 3).items, [])
    }

    func testListingPagesSortsAndFilters() throws {
        for name in ["b.md", "a.md", "C.txt", ".hidden.md", "d.md"] { _ = try write("x", to: name) }
        try FileManager.default.createDirectory(
            at: shared.appendingPathComponent("sub"),
            withIntermediateDirectories: true
        )
        let directory = try access.resolve("Shared")

        func names(_ value: Value) -> [String] {
            value.objectValue?["entries"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        }
        let first = try FilesOperations.list(directory, glob: nil, includeHidden: false, offset: 0, limit: 3)
        XCTAssertEqual(names(first), ["a.md", "b.md", "C.txt"])
        XCTAssertEqual(first.objectValue?["total"], .int(5))
        XCTAssertEqual(first.objectValue?["nextOffset"], .int(3))
        let second = try FilesOperations.list(directory, glob: nil, includeHidden: false, offset: 3, limit: 3)
        XCTAssertEqual(names(second), ["d.md", "sub"])
        XCTAssertEqual(second.objectValue?["nextOffset"], .null)

        let markdown = try FilesOperations.list(directory, glob: "*.MD", includeHidden: false, offset: 0, limit: 10)
        XCTAssertEqual(names(markdown), ["a.md", "b.md", "d.md"])
        let hidden = try FilesOperations.list(directory, glob: "*.md", includeHidden: true, offset: 0, limit: 10)
        XCTAssertEqual(names(hidden), [".hidden.md", "a.md", "b.md", "d.md"])
    }

    func testListingSortsNamesInFinderOrder() throws {
        // Where É sorts among E names depends on the locale,
        // but in each locale in `Locale.availableIdentifiers`, it comes before I and Z.
        for name in ["Zebra.md", "item 10.md", "Éclair.md", "Item 2.md"] { _ = try write("x", to: name) }
        let directory = try access.resolve("Shared")

        let listing = try FilesOperations.list(directory, glob: nil, includeHidden: false, offset: 0, limit: 10)
        XCTAssertEqual(
            listing.objectValue?["entries"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue },
            ["Éclair.md", "Item 2.md", "item 10.md", "Zebra.md"]
        )
    }

    func testListingAFileIsAnError() throws {
        _ = try write("x", to: "a.txt")
        XCTAssertThrowsError(
            try FilesOperations.list(
                try access.resolve("Shared/a.txt"),
                glob: nil,
                includeHidden: false,
                offset: 0,
                limit: 5
            )
        ) { XCTAssertEqual($0 as? FilesError, .notADirectory("Shared/a.txt")) }
    }

    // MARK: - Reading

    private func read(
        _ path: String,
        offset: Int = 0,
        maxBytes: Int = FilesLimits.defaultReadBytes,
        format: FilesOperations.ReadFormat = .auto
    ) throws -> [String: Value] {
        try FilesOperations.read(try access.resolve(path), offset: offset, maxBytes: maxBytes, format: format)
            .objectValue ?? [:]
    }

    func testReadsTextAndFlagsTruncation() throws {
        _ = try write("hello world", to: "a.txt")
        let whole = try read("Shared/a.txt")
        XCTAssertEqual(whole["content"], "hello world")
        XCTAssertEqual(whole["truncated"], false)
        XCTAssertEqual(whole["nextOffset"], .null)

        let part = try read("Shared/a.txt", maxBytes: 5)
        XCTAssertEqual(part["content"], "hello")
        XCTAssertEqual(part["truncated"], true)
        XCTAssertEqual(part["nextOffset"], .int(5))
        let rest = try read("Shared/a.txt", offset: 5, maxBytes: 100)
        XCTAssertEqual(rest["content"], " world")
        XCTAssertEqual(rest["truncated"], false)
    }

    func testAWindowNeverSplitsACharacter() throws {
        // Each "é" is two bytes, and each "😀" four.
        let text = "aé😀bé😀c"
        _ = try write(text, to: "u.txt")
        var collected = ""
        var offset = 0
        for _ in 0 ..< 20 {
            let result = try read("Shared/u.txt", offset: offset, maxBytes: 3)
            collected += result["content"]?.stringValue ?? ""
            guard case .int(let next) = result["nextOffset"] ?? .null else { break }
            XCTAssertGreaterThan(next, offset)
            offset = next
        }
        XCTAssertEqual(collected, text)
    }

    func testDecodesTextWithAByteOrderMarkAndLegacyText() throws {
        let utf16 = Data([0xFF, 0xFE]) + (try XCTUnwrap("hi é".data(using: .utf16LittleEndian)))
        try utf16.write(to: shared.appendingPathComponent("u16.txt"))
        let decoded = try read("Shared/u16.txt")
        XCTAssertEqual(decoded["content"], "hi é")
        XCTAssertEqual(decoded["encoding"], "utf-16le")

        try Data([0x63, 0x61, 0x66, 0xE9]).write(to: shared.appendingPathComponent("legacy.txt"))
        let legacy = try read("Shared/legacy.txt")
        XCTAssertEqual(legacy["content"], "café")
        XCTAssertEqual(legacy["encoding"], "windows1252")
    }

    func testBinaryFilesAreReturnedAsBase64WithinTheCapAndRefusedBeyondIt() throws {
        let small = Data([0, 1, 2, 255, 0])
        try small.write(to: shared.appendingPathComponent("small.bin"))
        let result = try read("Shared/small.bin")
        XCTAssertEqual(result["format"], "base64")
        XCTAssertEqual(result["content"], .string(small.base64EncodedString()))

        try Data(count: FilesLimits.maximumBinaryBytes + 1).write(to: shared.appendingPathComponent("big.bin"))
        XCTAssertThrowsError(try read("Shared/big.bin")) {
            guard case FilesError.binaryFile(_, let size, let limit) = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual(size, FilesLimits.maximumBinaryBytes + 1)
            XCTAssertEqual(limit, FilesLimits.maximumBinaryBytes)
            XCTAssertTrue(($0 as? FilesError)?.errorDescription?.contains("base64") ?? false)
        }
        let piece = try read("Shared/big.bin", offset: FilesLimits.maximumBinaryBytes - 2, format: .base64)
        XCTAssertEqual(piece["bytesRead"], .int(3))
        XCTAssertEqual(piece["truncated"], false)
        XCTAssertThrowsError(try read("Shared/small.bin", format: .text))
    }

    // MARK: - Writing

    private func writeFile(
        _ path: String,
        _ content: String,
        overwrite: Bool = false,
        precondition: FilesOperations.Precondition = .init()
    ) throws -> [String: Value] {
        try FilesOperations.write(
            try access.resolve(path),
            content: content,
            overwrite: overwrite,
            precondition: precondition
        ).objectValue ?? [:]
    }

    func testWriteCreatesAFileAndRefusesToReplaceOneByDefault() throws {
        let created = try writeFile("Shared/new.txt", "one")
        XCTAssertEqual(created["created"], true)
        XCTAssertEqual(created["sha256"], .string(FilesHash.sha256(of: Data("one".utf8))))
        XCTAssertThrowsError(try writeFile("Shared/new.txt", "two")) {
            XCTAssertEqual($0 as? FilesError, .alreadyExists("Shared/new.txt"))
        }
        XCTAssertEqual(try text(at: shared.appendingPathComponent("new.txt")), "one")

        let replaced = try writeFile("Shared/new.txt", "two", overwrite: true)
        XCTAssertEqual(replaced["created"], false)
        XCTAssertEqual(try text(at: shared.appendingPathComponent("new.txt")), "two")
    }

    func testWriteChecksTheModifiedDate() throws {
        let url = try write("v1", to: "doc.txt")
        let stat = try FilesOperations.stat(
            try access.resolve("Shared/doc.txt"),
            linkItem: try access.resolve("Shared/doc.txt", followingFinalSymlink: false),
            includeHash: false
        )
        let modified = try XCTUnwrap(FilesDate.parse(try XCTUnwrap(stat.objectValue?["modified"]?.stringValue)))

        // Someone else edits the file after it was read.
        let later = modified.addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: url.path)
        XCTAssertThrowsError(try writeFile("Shared/doc.txt", "mine", precondition: .init(modified: modified))) {
            guard case FilesError.changedSinceRead = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try text(at: url), "v1")

        // With the date as it is now, the write goes through, and a date passed back from stat matches.
        _ = try writeFile("Shared/doc.txt", "mine", precondition: .init(modified: later))
        XCTAssertEqual(try text(at: url), "mine")
    }

    func testWriteChecksTheHash() throws {
        let url = try write("v1", to: "doc.txt")
        let stale = FilesHash.sha256(of: Data("v0".utf8))
        XCTAssertThrowsError(try writeFile("Shared/doc.txt", "mine", precondition: .init(sha256: stale)))
        XCTAssertEqual(try text(at: url), "v1")

        let current = try FilesHash.sha256(of: url)
        XCTAssertEqual(current, FilesHash.sha256(of: Data("v1".utf8)))
        _ = try writeFile("Shared/doc.txt", "mine", precondition: .init(sha256: current.uppercased().lowercased()))
        XCTAssertEqual(try text(at: url), "mine")
    }

    func testAPreconditionOnAMissingFileIsRefused() throws {
        XCTAssertThrowsError(
            try writeFile("Shared/gone.txt", "x", precondition: .init(sha256: FilesHash.sha256(of: Data())))
        ) {
            guard case FilesError.changedSinceRead = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("gone.txt").path))
    }

    func testWriteRefusesTooMuchAndMissingFolders() throws {
        let large = String(repeating: "x", count: FilesLimits.maximumWriteBytes + 1)
        XCTAssertThrowsError(try writeFile("Shared/large.txt", large)) {
            guard case FilesError.tooLarge = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try writeFile("Shared/missing/new.txt", "x")) {
            guard case FilesError.notFound = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try writeFile("Shared", "x", overwrite: true))
    }

    func testAppendAndMakeDirectory() throws {
        _ = try write("a", to: "log.txt")
        let result = try FilesOperations.append(
            try access.resolve("Shared/log.txt"),
            content: "b",
            createIfMissing: false
        )
        XCTAssertEqual(result.objectValue?["size"], .int(2))
        XCTAssertEqual(try text(at: shared.appendingPathComponent("log.txt")), "ab")
        XCTAssertThrowsError(
            try FilesOperations.append(try access.resolve("Shared/none.txt"), content: "b", createIfMissing: false)
        )
        _ = try FilesOperations.append(try access.resolve("Shared/none.txt"), content: "b", createIfMissing: true)

        let made = try FilesOperations.makeDirectory(try access.resolve("Shared/a/b/c"))
        XCTAssertEqual(made.objectValue?["created"], true)
        let again = try FilesOperations.makeDirectory(try access.resolve("Shared/a/b/c"))
        XCTAssertEqual(again.objectValue?["created"], false)
        XCTAssertThrowsError(try FilesOperations.makeDirectory(try access.resolve("Shared/log.txt")))
    }

    func testABinaryFileIsWrittenInPiecesAndARetriedPieceIsRefused() throws {
        var bytes = [UInt8](repeating: 0, count: 3 * 1_048_576 + 12_345)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 31 &+ index >> 8) }
        let whole = Data(bytes)
        let pieces = stride(from: 0, to: whole.count, by: 1_048_576).map {
            whole.subdata(in: $0 ..< min($0 + 1_048_576, whole.count))
        }

        let first = try FilesOperations.write(
            try access.resolve("Shared/big.bin"),
            content: pieces[0].base64EncodedString(),
            format: .base64,
            overwrite: false,
            precondition: .init()
        )
        XCTAssertEqual(first.objectValue?["size"], .int(pieces[0].count))
        var size = pieces[0].count
        for piece in pieces.dropFirst() {
            let result = try FilesOperations.append(
                try access.resolve("Shared/big.bin"),
                content: piece.base64EncodedString(),
                format: .base64,
                createIfMissing: false,
                expectedSize: size
            )
            size += piece.count
            XCTAssertEqual(result.objectValue?["size"], .int(size))
            // The same piece again, as a retry would send it, changes nothing.
            XCTAssertThrowsError(
                try FilesOperations.append(
                    try access.resolve("Shared/big.bin"),
                    content: piece.base64EncodedString(),
                    format: .base64,
                    createIfMissing: false,
                    expectedSize: size - piece.count
                )
            ) {
                guard case FilesError.changedSinceRead = $0 else { return XCTFail("\($0)") }
            }
        }
        let url = shared.appendingPathComponent("big.bin")
        XCTAssertEqual(try FilesHash.sha256(of: url), FilesHash.sha256(of: whole))
        XCTAssertEqual(try Data(contentsOf: url), whole)

        // A missing file has size 0, so only a first piece that expects 0 may create it.
        XCTAssertThrowsError(
            try FilesOperations.append(
                try access.resolve("Shared/other.bin"),
                content: "AAAA",
                format: .base64,
                createIfMissing: true,
                expectedSize: 4
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("other.bin").path))
        XCTAssertThrowsError(
            try FilesOperations.append(
                try access.resolve("Shared/big.bin"),
                content: "not base64!",
                format: .base64,
                createIfMissing: false
            )
        )
        XCTAssertEqual(try Data(contentsOf: url).count, whole.count)
    }

    func testAPieceOverTheLimitIsRefusedBeforeItIsDecoded() throws {
        let huge = String(repeating: "A", count: FilesLimits.maximumWriteBytes / 3 * 4 + 100)
        XCTAssertThrowsError(
            try FilesOperations.append(
                try access.resolve("Shared/x.bin"),
                content: huge,
                format: .base64,
                createIfMissing: true
            )
        ) {
            guard case FilesError.tooLarge = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("x.bin").path))
    }

    func testABigFileIsReadInPiecesOfTheLargerLimit() throws {
        let size = FilesLimits.maximumReadBytes + 10
        try Data(repeating: 7, count: size).write(to: shared.appendingPathComponent("blob.bin"))
        let piece = try read(
            "Shared/blob.bin",
            maxBytes: FilesLimits.maximumReadBytes,
            format: .base64
        )
        XCTAssertEqual(piece["bytesRead"], .int(FilesLimits.maximumReadBytes))
        XCTAssertEqual(piece["nextOffset"], .int(FilesLimits.maximumReadBytes))
        let rest = try read(
            "Shared/blob.bin",
            offset: FilesLimits.maximumReadBytes,
            maxBytes: FilesLimits.maximumReadBytes,
            format: .base64
        )
        XCTAssertEqual(rest["bytesRead"], .int(10))
        XCTAssertEqual(rest["truncated"], false)
    }

    // MARK: - Copying

    func testCopyClonesAFileAndNeverReplaces() throws {
        let data = Data((0 ..< 200_000).map { UInt8(truncatingIfNeeded: $0) })
        try data.write(to: shared.appendingPathComponent("a.bin"))
        let result = try FilesOperations.copy(
            try access.resolve("Shared/a.bin"),
            to: try access.resolve("Shared/b.bin", followingFinalSymlink: false)
        )
        XCTAssertEqual(result.objectValue?["size"], .int(data.count))
        XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("b.bin")), data)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.appendingPathComponent("a.bin").path))

        XCTAssertThrowsError(
            try FilesOperations.copy(
                try access.resolve("Shared/a.bin"),
                to: try access.resolve("Shared/b.bin", followingFinalSymlink: false)
            )
        ) { XCTAssertEqual($0 as? FilesError, .alreadyExists("Shared/b.bin")) }
        XCTAssertThrowsError(
            try FilesOperations.copy(
                try access.resolve("Shared/a.bin"),
                to: try access.resolve("Shared/missing/c.bin", followingFinalSymlink: false)
            )
        )
    }

    func testCopyStaysInsideTheSharedFolders() throws {
        _ = try write("secret", to: "secret.txt", in: sibling)
        try link("escape.txt", to: sibling.appendingPathComponent("secret.txt"))
        _ = try write("mine", to: "mine.txt")

        // A link to a place outside is refused at the source.
        XCTAssertThrowsError(try access.resolve("Shared/escape.txt")) {
            guard case FilesError.escapesFolder = $0 else { return XCTFail("\($0)") }
        }
        // A destination written through a link that points out is refused too.
        try link("outbound", to: sibling)
        XCTAssertThrowsError(try access.resolve("Shared/outbound/copy.txt"))
        // A link at the destination isn't followed: it is in the way, so the copy is refused.
        XCTAssertThrowsError(
            try FilesOperations.copy(
                try access.resolve("Shared/mine.txt"),
                to: try access.resolve("Shared/escape.txt", followingFinalSymlink: false)
            )
        )
        XCTAssertEqual(try text(at: sibling.appendingPathComponent("secret.txt")), "secret")
    }

    func testCopyRefusesAPhotosLibrary() throws {
        let library = shared.appendingPathComponent("Pics.photoslibrary")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        _ = try write("x", to: "a.txt", in: library)
        _ = try write("y", to: "ok.txt")
        XCTAssertThrowsError(try access.resolve("Shared/Pics.photoslibrary/a.txt"))
        XCTAssertThrowsError(try access.resolve("Shared/copy.photoslibrary", followingFinalSymlink: false))
        XCTAssertThrowsError(try access.resolve("Shared/Pics.photoslibrary/new.txt", followingFinalSymlink: false))
    }

    // MARK: - Copying folders

    /// Makes `Shared/dir` with `a.txt`, `.hidden`, `empty/`, `sub/b.bin` and `sub/deeper/c.txt`: 7 items.
    private func makeTree() throws -> URL {
        let root = shared.appendingPathComponent("dir")
        let manager = FileManager.default
        try manager.createDirectory(at: root.appendingPathComponent("sub/deeper"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("empty"), withIntermediateDirectories: true)
        _ = try write("alpha", to: "a.txt", in: root)
        _ = try write("hidden", to: ".hidden", in: root)
        try Data((0 ..< 5_000).map { UInt8(truncatingIfNeeded: $0) })
            .write(to: root.appendingPathComponent("sub/b.bin"))
        _ = try write("gamma", to: "c.txt", in: root.appendingPathComponent("sub/deeper"))
        return root
    }

    private let treeBytes = 5 + 6 + 5_000 + 5

    private func copyFolder(
        _ from: String,
        _ to: String,
        allowClone: Bool = true,
        maximumEntries: Int = FilesLimits.maximumCopyEntries,
        space: (FilesDirectory) -> FilesOperations.VolumeSpace? = { _ in nil },
        beforeCopying: (String) -> Void = { _ in }
    ) throws -> [String: Value] {
        let result = try FilesOperations.copy(
            try access.resolve(from),
            to: try access.resolve(to, followingFinalSymlink: false),
            roots: access.roots,
            allowClone: allowClone,
            maximumEntries: maximumEntries,
            space: space,
            beforeCopying: beforeCopying
        )
        return try XCTUnwrap(result.objectValue)
    }

    private func assertSameTree(_ copy: URL, _ original: URL, file: StaticString = #filePath, line: UInt = #line) {
        for path in [".hidden", "a.txt", "sub/b.bin", "sub/deeper/c.txt"] {
            XCTAssertEqual(
                try Data(contentsOf: copy.appendingPathComponent(path)),
                try Data(contentsOf: original.appendingPathComponent(path)),
                path,
                file: file,
                line: line
            )
        }
        var isDirectory: ObjCBool = false
        let empty = copy.appendingPathComponent("empty").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: empty, isDirectory: &isDirectory), file: file, line: line)
        XCTAssertTrue(isDirectory.boolValue, file: file, line: line)
    }

    private func mode(of url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func testCopyCopiesAFolderWithEverythingInIt() throws {
        let original = try makeTree()
        for (allowClone, name) in [(true, "cloned"), (false, "walked")] {
            let result = try copyFolder("Shared/dir", "Shared/\(name)", allowClone: allowClone)
            assertSameTree(shared.appendingPathComponent(name), original)
            XCTAssertEqual(result["type"], "directory")
            XCTAssertEqual(result["files"], .int(4))
            XCTAssertEqual(result["folders"], .int(3))
            XCTAssertEqual(result["bytes"], .int(treeBytes))
            XCTAssertEqual(result["skippedCount"], .int(0))
            XCTAssertNil(result["size"])
            if !allowClone { XCTAssertEqual(result["cloned"], false) }
        }
        // Nothing is ever replaced, not even an empty folder.
        let taken = shared.appendingPathComponent("taken")
        try FileManager.default.createDirectory(at: taken, withIntermediateDirectories: true)
        for allowClone in [true, false] {
            XCTAssertThrowsError(try copyFolder("Shared/dir", "Shared/taken", allowClone: allowClone)) {
                XCTAssertEqual($0 as? FilesError, .alreadyExists("Shared/taken"))
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: taken.path), [])
    }

    func testAFolderCopyKeepsTheSourcePermissions() throws {
        let original = try makeTree()
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o750], ofItemAtPath: original.appendingPathComponent("sub").path)
        try manager.setAttributes(
            [.posixPermissions: 0o640],
            ofItemAtPath: original.appendingPathComponent("a.txt").path
        )
        _ = try copyFolder("Shared/dir", "Shared/copy", allowClone: false)
        let copy = shared.appendingPathComponent("copy")
        XCTAssertEqual(try mode(of: copy.appendingPathComponent("sub")), 0o750)
        XCTAssertEqual(try mode(of: copy.appendingPathComponent("a.txt")), 0o640)
        XCTAssertEqual(try mode(of: copy), try mode(of: original))
    }

    func testAFolderCopyKeepsOnlyLinksThatPointIntoASharedFolder() throws {
        _ = try write("a", to: "a.txt")
        _ = try write("secret", to: "secret.txt", in: sibling)
        let original = shared.appendingPathComponent("x/dir")
        let manager = FileManager.default
        try manager.createDirectory(at: original, withIntermediateDirectories: true)
        _ = try write("in", to: "file.txt", in: original)
        func link(_ name: String, _ target: String) throws {
            try manager.createSymbolicLink(
                atPath: original.appendingPathComponent(name).path,
                withDestinationPath: target
            )
        }
        // These point into the shared folder from the original and from the copy.
        try link("absolute", shared.appendingPathComponent("a.txt").path)
        try link("beside", "file.txt")
        // This points out of it.
        try link("out", sibling.appendingPathComponent("secret.txt").path)
        // This points into it from Shared/x/dir, but out of it from Shared/copy.
        try link("climb", "../../a.txt")

        let result = try copyFolder("Shared/x/dir", "Shared/copy")
        XCTAssertEqual(result["cloned"], false)
        XCTAssertEqual(result["links"], .int(2))
        XCTAssertEqual(result["files"], .int(1))
        XCTAssertEqual(result["skippedCount"], .int(2))
        let skipped = (result["skipped"]?.arrayValue ?? []).compactMap { $0.objectValue?["path"]?.stringValue }
        XCTAssertEqual(Set(skipped), ["Shared/x/dir/out", "Shared/x/dir/climb"])

        let copy = shared.appendingPathComponent("copy")
        XCTAssertEqual(
            try manager.destinationOfSymbolicLink(atPath: copy.appendingPathComponent("beside").path),
            "file.txt"
        )
        XCTAssertEqual(try text(at: copy.appendingPathComponent("absolute")), "a")
        XCTAssertFalse(FilesAccess.lexists(copy.appendingPathComponent("out").path))
        XCTAssertFalse(FilesAccess.lexists(copy.appendingPathComponent("climb").path))
    }

    func testALinkTargetIsCheckedFromItsNewPlace() throws {
        let roots = access.roots
        let folder = shared.appendingPathComponent("x")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func points(_ text: String, from path: String = folder.path) -> Bool {
            FilesOperations.linkPointsIntoSharedFolder(text, from: path, roots: roots)
        }
        XCTAssertTrue(points("../a.txt"))
        XCTAssertTrue(points("later/file"))
        XCTAssertTrue(points(shared.path))
        XCTAssertFalse(points("../../a.txt"))
        XCTAssertFalse(points("/etc/hosts"))
        XCTAssertFalse(points(sibling.path))
        // `..` in a part that doesn't exist yet can't be judged, so it is refused.
        XCTAssertFalse(points("missing/../../x"))
        XCTAssertFalse(points(""))
        XCTAssertFalse(points("Pics.photoslibrary/a", from: shared.path))
    }

    func testAFolderCopyRefusesPhotosLibrariesItselfAndTheSharedFolder() throws {
        let original = try makeTree()
        let library = original.appendingPathComponent("sub/Pics.photoslibrary")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        _ = try write("x", to: "a.jpg", in: library)
        for allowClone in [true, false] {
            XCTAssertThrowsError(try copyFolder("Shared/dir", "Shared/copy", allowClone: allowClone)) {
                guard case FilesError.photosLibrary = $0 else { return XCTFail("\($0)") }
            }
            XCTAssertFalse(FilesAccess.lexists(shared.appendingPathComponent("copy").path))
        }
        try FileManager.default.removeItem(at: library)

        for (from, to) in [
            ("Shared/dir", "Shared/dir/sub/copy"), ("Shared/dir", "Shared/dir/copy"), ("Shared", "Shared/all"),
        ] {
            XCTAssertThrowsError(try copyFolder(from, to)) {
                guard case FilesError.invalidPath = $0 else { return XCTFail("\(from) to \(to): \($0)") }
            }
        }
        XCTAssertFalse(FilesAccess.lexists(shared.appendingPathComponent("all").path))
        XCTAssertFalse(FilesAccess.lexists(original.appendingPathComponent("copy").path))
        XCTAssertFalse(FilesAccess.lexists(original.appendingPathComponent("sub/copy").path))
    }

    func testAFolderCopyRefusesTooManyItems() throws {
        _ = try makeTree()
        _ = try write("d", to: "d.txt", in: shared.appendingPathComponent("dir"))
        // 8 items now.
        for allowClone in [true, false] {
            XCTAssertThrowsError(
                try copyFolder("Shared/dir", "Shared/copy", allowClone: allowClone, maximumEntries: 7)
            ) {
                guard case FilesError.tooLarge(let message) = $0 else { return XCTFail("\($0)") }
                XCTAssertTrue(message.contains("more than 7 items"), message)
            }
            XCTAssertFalse(FilesAccess.lexists(shared.appendingPathComponent("copy").path))
        }
        XCTAssertNoThrow(try copyFolder("Shared/dir", "Shared/copy", maximumEntries: 8))
    }

    func testAFullFolderCopyKeepsASpaceMargin() throws {
        _ = try makeTree()
        let total: Int64 = 1_000_000
        let needed = Int64(treeBytes) + FilesOperations.spaceMargin(total: total)
        let tight = FilesOperations.VolumeSpace(available: needed - 1, total: total)
        XCTAssertThrowsError(try copyFolder("Shared/dir", "Shared/copy", allowClone: false, space: { _ in tight })) {
            guard case FilesError.notEnoughSpace(path: "Shared/copy", _, _) = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(FilesAccess.lexists(shared.appendingPathComponent("copy").path))
        let enough = FilesOperations.VolumeSpace(available: needed, total: total)
        let result = try copyFolder("Shared/dir", "Shared/copy", allowClone: false, space: { _ in enough })
        XCTAssertEqual(result["bytes"], .int(treeBytes))
    }

    func testAFolderSwappedForALinkWhileCopyingStopsTheCopyAndRemovesWhatItMade() throws {
        let original = try makeTree()
        _ = try write("secret", to: "secret.txt", in: sibling)
        let copy = shared.appendingPathComponent("copy")
        let outside = sibling!
        XCTAssertThrowsError(
            try copyFolder(
                "Shared/dir",
                "Shared/copy",
                allowClone: false,
                beforeCopying: { name in
                    guard name == "sub" else { return }
                    // Another process puts a file in the copy, and swaps the folder for a link out.
                    try? Data("theirs".utf8).write(to: copy.appendingPathComponent("theirs.txt"))
                    try? FileManager.default.removeItem(at: original.appendingPathComponent("sub"))
                    try? FileManager.default.createSymbolicLink(
                        at: original.appendingPathComponent("sub"),
                        withDestinationURL: outside
                    )
                }
            )
        ) {
            XCTAssertEqual($0 as? FilesError, .changedWhileWorking("Shared/dir/sub"))
        }
        // What the copy made is gone. The other process's file is kept, so its folder stays.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copy.path), ["theirs.txt"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sibling.path), ["secret.txt"])
    }

    func testAFolderCopyThatFailsPartwayLeavesNothing() throws {
        let original = try makeTree()
        // Items added to a folder that the copy hasn't reached push it over its limit partway through.
        XCTAssertThrowsError(
            try copyFolder(
                "Shared/dir",
                "Shared/copy",
                allowClone: false,
                maximumEntries: 7,
                beforeCopying: { name in
                    guard name == ".hidden" else { return }
                    for index in 0 ..< 3 {
                        try? Data("x".utf8).write(to: original.appendingPathComponent("sub/zz\(index).txt"))
                    }
                }
            )
        ) {
            guard case FilesError.tooLarge = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(FilesAccess.lexists(shared.appendingPathComponent("copy").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.appendingPathComponent("a.txt").path))
    }

    // MARK: - Moving and trashing

    func testMoveStaysInsideTheSharedFoldersAndNeverReplaces() throws {
        let other = temporary.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let both = FilesAccess(roots: access.roots + [FilesRoot(name: "Other", url: other)])

        _ = try write("a", to: "a.txt")
        _ = try write("b", to: "b.txt")
        func move(_ from: String, _ to: String) throws -> Value {
            try FilesOperations.move(
                try both.resolve(from, followingFinalSymlink: false),
                to: try both.resolve(to, followingFinalSymlink: false)
            )
        }
        XCTAssertThrowsError(try move("Shared/a.txt", "Shared/b.txt")) {
            XCTAssertEqual($0 as? FilesError, .alreadyExists("Shared/b.txt"))
        }
        XCTAssertThrowsError(try move("Shared/a.txt", "Shared/../x.txt"))
        XCTAssertThrowsError(try move("Shared/a.txt", "Shared-private/a.txt"))
        XCTAssertThrowsError(try move("Shared", "Other/Shared"))
        XCTAssertThrowsError(try move("Shared/a.txt", "Shared/missing/a.txt"))

        _ = try move("Shared/a.txt", "Other/moved.txt")
        XCTAssertEqual(try text(at: other.appendingPathComponent("moved.txt")), "a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("a.txt").path))

        try FileManager.default.createDirectory(
            at: shared.appendingPathComponent("dir"),
            withIntermediateDirectories: true
        )
        XCTAssertThrowsError(try move("Shared/dir", "Shared/dir/inner"))
    }

    func testMovingALinkMovesTheLinkNotItsTarget() throws {
        let outside = try write("secret", to: "secret.txt", in: sibling)
        try link("to-file", to: outside)
        _ = try FilesOperations.move(
            try access.resolve("Shared/to-file", followingFinalSymlink: false),
            to: try access.resolve("Shared/renamed", followingFinalSymlink: false)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertNotNil(
            try? FileManager.default.destinationOfSymbolicLink(atPath: shared.appendingPathComponent("renamed").path)
        )
    }

    func testTrashRefusesASharedFolderAndAMissingItem() throws {
        XCTAssertThrowsError(try FilesOperations.trash(try access.resolve("Shared"))) {
            guard case FilesError.invalidPath = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try FilesOperations.trash(try access.resolve("Shared/none.txt"))) {
            XCTAssertEqual($0 as? FilesError, .notFound("Shared/none.txt"))
        }
    }

    // MARK: - Searching

    func testSearchFindsNamesAndContentWithLimits() throws {
        try FileManager.default.createDirectory(
            at: shared.appendingPathComponent("sub"),
            withIntermediateDirectories: true
        )
        _ = try write("alpha\nNeedle one\n", to: "a.txt")
        _ = try write("Needle two\nNeedle three", to: "b.txt", in: shared.appendingPathComponent("sub"))
        try Data([0, 1, 2]).write(to: shared.appendingPathComponent("blob.bin"))
        _ = try write("needle hidden", to: ".secret.txt")

        func search(name: String? = nil, content: String? = nil, limit: Int = 10, hidden: Bool = false) throws
            -> [String: Value]
        {
            try FilesOperations.search(
                in: [try access.resolve("Shared")],
                name: name,
                content: content,
                includeHidden: hidden,
                limit: limit,
                seconds: 5
            ).objectValue ?? [:]
        }
        func paths(_ result: [String: Value]) -> [String] {
            (result["matches"]?.arrayValue ?? []).compactMap { $0.objectValue?["path"]?.stringValue }.sorted()
        }

        XCTAssertEqual(paths(try search(name: "b")), ["Shared/blob.bin", "Shared/sub", "Shared/sub/b.txt"])
        XCTAssertEqual(paths(try search(name: "*.TXT")), ["Shared/a.txt", "Shared/sub/b.txt"])
        let content = try search(content: "needle")
        XCTAssertEqual(paths(content), ["Shared/a.txt", "Shared/sub/b.txt", "Shared/sub/b.txt"])
        XCTAssertEqual(content["truncated"], false)
        XCTAssertEqual(try search(content: "needle", hidden: true)["matches"]?.arrayValue?.count, 4)

        // truncated reports a match that was left out, not just that the limit was reached.
        XCTAssertEqual(try search(content: "needle", limit: 2)["truncated"], true)
        XCTAssertEqual(try search(content: "needle", limit: 3)["truncated"], false)
    }

    func testSearchReadsLargeFilesLineByLineAcrossPieces() throws {
        // About 3 MB, so the pieces of one read cut lines, and a cut can fall inside a match.
        let count = 250_000
        var text = ""
        text.reserveCapacity(count * 14)
        for number in 0 ..< count { text += "needle-\(String(format: "%05d", number % 100_000))\n" }
        text += "tail without a newline: LAST-NEEDLE"
        try Data(text.utf8).write(to: shared.appendingPathComponent("big.log"))
        XCTAssertGreaterThan(text.utf8.count, 2 * FilesLimits.streamChunkBytes)

        let result =
            try FilesOperations.search(
                in: [try access.resolve("Shared")],
                name: nil,
                content: "needle",
                includeHidden: false,
                limit: count + 10,
                seconds: 30
            ).objectValue ?? [:]
        let hits = result["matches"]?.arrayValue ?? []
        XCTAssertEqual(hits.count, count + 1)
        XCTAssertEqual(hits.last?.objectValue?["line"], .int(count + 1))
        XCTAssertEqual(result["truncated"], false)
        XCTAssertEqual(result["timedOut"], false)
    }

    func testSearchHandlesCarriageReturnsAndStopsAtTheLimitInALargeFile() throws {
        try Data("one\r\ntwo needle\rthree\nfour needle".utf8).write(to: shared.appendingPathComponent("mixed.txt"))
        let mixed =
            try FilesOperations.search(
                in: [try access.resolve("Shared")],
                name: nil,
                content: "needle",
                includeHidden: false,
                limit: 10,
                seconds: 5
            ).objectValue ?? [:]
        XCTAssertEqual(mixed["matches"]?.arrayValue?.compactMap { $0.objectValue?["line"] }, [.int(2), .int(4)])

        let big = String(repeating: "needle\n", count: 400_000)
        try Data(big.utf8).write(to: shared.appendingPathComponent("many.txt"))
        let limited =
            try FilesOperations.search(
                in: [try access.resolve("Shared")],
                name: "many.txt",
                content: "needle",
                includeHidden: false,
                limit: 5,
                seconds: 5
            ).objectValue ?? [:]
        XCTAssertEqual(limited["matches"]?.arrayValue?.count, 5)
        XCTAssertEqual(limited["truncated"], true)
    }

    func testLineScannerSkipsPiecesWithoutAMatchAndKeepsLineNumbers() {
        // Pieces without the needle only count lines; a match cut across two pieces, after a CR LF cut across
        // two pieces, still lands on the right line.
        var scanner = FilesLineScanner(needle: "needle", encoding: .utf8)
        scanner.feed(Data("one\r\ntwo\r".utf8))
        scanner.feed(Data("\nthree NEE".utf8))
        scanner.feed(Data("DLE here\nfour\n".utf8))
        scanner.feed(Data(String(repeating: "filler\n", count: 1000).utf8))
        scanner.feed(Data("last needle".utf8))
        scanner.finish()
        XCTAssertEqual(scanner.hits.map(\.line), [3, 1005])
        XCTAssertEqual(scanner.hits.first?.text, "three NEEDLE here")
    }

    func testSearchOfALargeFileWithOneMatchIsQuick() throws {
        var text = String(repeating: "lorem ipsum dolor sit amet, filler line\n", count: 600_000)
        text += "the needle is here\n"
        try Data(text.utf8).write(to: shared.appendingPathComponent("huge.txt"))
        let result =
            try FilesOperations.search(
                in: [try access.resolve("Shared")],
                name: nil,
                content: "needle",
                includeHidden: false,
                limit: 10,
                seconds: 30
            ).objectValue ?? [:]
        XCTAssertEqual(result["matches"]?.arrayValue?.first?.objectValue?["line"], .int(600_001))
        // Within the 30 s budget; a wall-clock bound would fail on a busy machine.
        XCTAssertEqual(result["timedOut"], false)
    }

    func testSearchStopsWhenItsTimeBudgetEnds() throws {
        for index in 0 ..< 5 { _ = try write("x", to: "f\(index).txt") }
        var ticks = 0
        let result = try FilesOperations.search(
            in: [try access.resolve("Shared")],
            name: "f",
            content: nil,
            includeHidden: false,
            limit: 100,
            seconds: 1,
            now: {
                ticks += 1
                return Date(timeIntervalSince1970: ticks <= 2 ? 0 : 100)
            }
        )
        XCTAssertEqual(result.objectValue?["timedOut"], true)
        XCTAssertLessThan(result.objectValue?["matches"]?.arrayValue?.count ?? 99, 5)
    }

    func testSearchDoesNotFollowLinksOutOfTheSharedFolder() throws {
        _ = try write("needle", to: "secret.txt", in: sibling)
        try link("out", to: sibling)
        let result = try FilesOperations.search(
            in: [try access.resolve("Shared")],
            name: nil,
            content: "needle",
            includeHidden: false,
            limit: 10,
            seconds: 5
        )
        XCTAssertEqual(result.objectValue?["matches"]?.arrayValue?.count, 0)
    }

    // MARK: - The setting

    private struct FixedFolders: FilesRootProviding {
        var access: FilesAccess
        func statuses() -> [FilesRootStatus] {
            access.roots.map { FilesRootStatus(name: $0.name, path: $0.url.path, state: .available) }
        }
        func withAccess<T>(_ body: (FilesAccess) throws -> T) throws -> T { try body(access) }
    }

    func testWriteToolsAreTheOnesTheGateHides() throws {
        let tools = FilesTools.tools(provider: FixedFolders(access: access), isEnabled: { false })
        XCTAssertEqual(Set(tools.map(\.name)), FilesTools.readToolNames.union(FilesTools.writeToolNames))
        XCTAssertEqual(Set(tools.filter(\.isWrite).map(\.name)), FilesTools.writeToolNames)
        XCTAssertEqual(Set(tools.filter { !$0.isWrite }.map(\.name)), FilesTools.readToolNames)
        XCTAssertEqual(tools.first { $0.name == "files_trash" }?.annotations.destructiveHint, true)

        // The service starts with its write tools off, so they aren't listed until the person allows them.
        let suite = "imcp-files-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(FilesService.shared.writesEnabledByDefault)
        XCTAssertFalse(FilesService.shared.areWritesEnabled(defaults: defaults))
        let listed = Set(FilesService.shared.listedTools(defaults: defaults).map(\.name))
        XCTAssertEqual(listed, FilesTools.readToolNames)
        ServiceWrites.setEnabled(true, serviceID: FilesService.shared.serviceID, defaults: defaults)
        XCTAssertEqual(
            Set(FilesService.shared.listedTools(defaults: defaults).map(\.name)),
            FilesTools.readToolNames.union(FilesTools.writeToolNames)
        )
    }

    func testAToolThatChangesFilesDoesNothingWhileTheSettingIsOff() async throws {
        let off = FilesTools.tools(provider: FixedFolders(access: access), isEnabled: { false })
        let write = try XCTUnwrap(off.first { $0.name == "files_write" })
        do {
            _ = try await write(["path": "Shared/new.txt", "content": "x"])
            XCTFail("The write should be refused")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "files_write"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("new.txt").path))

        let on = FilesTools.tools(provider: FixedFolders(access: access), isEnabled: { true })
        let enabled = try XCTUnwrap(on.first { $0.name == "files_write" })
        let result = try await enabled(["path": "Shared/new.txt", "content": "x"])
        XCTAssertEqual(result.objectValue?["created"], true)
        XCTAssertEqual(try text(at: shared.appendingPathComponent("new.txt")), "x")

        // Reading works either way.
        let list = try XCTUnwrap(off.first { $0.name == "files_list" })
        let listing = try await list(["path": "Shared"])
        XCTAssertEqual(listing.objectValue?["total"], .int(1))
    }

    // MARK: - Reading and writing through the tools

    /// Shares a folder through the bookmark store, then reads and changes it only through the tools,
    /// as a client does: every result is read back from the disk or through another tool.
    func testToolsReadWriteAndMoveThroughTheBookmarkStore() async throws {
        let suite = "imcp-files-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = FilesRootStore(defaults: defaults)
        let grant = try store.add(shared)
        XCTAssertEqual(grant.name, "Shared")

        let tools = FilesTools.tools(provider: store, isEnabled: { true })
        func call(_ name: String, _ arguments: [String: Value]) async throws -> [String: Value] {
            let tool = try XCTUnwrap(tools.first { $0.name == name }, name)
            return try await tool(arguments).objectValue ?? [:]
        }

        let roots = try await call("files_roots", [:])
        XCTAssertTrue("\(roots)".contains("available"), "\(roots)")

        // Write, then read the same text back, and check it on the disk.
        let text = "Hello, café.\nSecond line.\n"
        do {
            _ = try await call("files_write", ["path": "Shared/notes/a.txt", "content": .string(text)])
            XCTFail("A write doesn't create the folder it goes in")
        } catch {}
        _ = try await call("files_mkdir", ["path": "Shared/notes"])
        let created = try await call("files_write", ["path": "Shared/notes/a.txt", "content": .string(text)])
        XCTAssertEqual(created["created"], true)
        XCTAssertEqual(try self.text(at: shared.appendingPathComponent("notes/a.txt")), text)
        let read = try await call("files_read", ["path": "Shared/notes/a.txt"])
        XCTAssertEqual(read["content"]?.stringValue, text)
        XCTAssertEqual(read["truncated"], false)

        // A second write is refused unless it names what it replaces.
        do {
            _ = try await call("files_write", ["path": "Shared/notes/a.txt", "content": "other"])
            XCTFail("Replacing a file needs overwrite or a precondition")
        } catch {}
        XCTAssertEqual(try self.text(at: shared.appendingPathComponent("notes/a.txt")), text)
        let stat = try await call("files_stat", ["path": "Shared/notes/a.txt", "includeHash": true])
        let hash = try XCTUnwrap(stat["sha256"]?.stringValue)
        _ = try await call(
            "files_write",
            ["path": "Shared/notes/a.txt", "content": "Replaced.\n", "expectedSha256": .string(hash)]
        )
        XCTAssertEqual(try self.text(at: shared.appendingPathComponent("notes/a.txt")), "Replaced.\n")

        // Append keeps what is there.
        _ = try await call("files_append", ["path": "Shared/notes/a.txt", "content": "More.\n"])
        let appended = try await call("files_read", ["path": "Shared/notes/a.txt"])
        XCTAssertEqual(appended["content"]?.stringValue, "Replaced.\nMore.\n")

        // Search finds the file by name and by content.
        let byName = try await call("files_search", ["path": "Shared", "name": "a.txt"])
        XCTAssertEqual(byName["matches"]?.arrayValue?.count, 1, "\(byName)")
        let byContent = try await call("files_search", ["path": "Shared", "content": "More."])
        XCTAssertEqual(byContent["matches"]?.arrayValue?.count, 1, "\(byContent)")

        // Move, list, and trash.
        _ = try await call("files_move", ["from": "Shared/notes/a.txt", "to": "Shared/notes/b.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("notes/a.txt").path))
        let listing = try await call("files_list", ["path": "Shared/notes"])
        XCTAssertEqual(listing["total"], .int(1))
        XCTAssertTrue("\(listing)".contains("b.txt"))
        let trashed = try await call("files_trash", ["path": "Shared/notes/b.txt"])
        XCTAssertEqual(trashed["trashed"], true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("notes/b.txt").path))

        // A path outside the shared folder is refused through the store as well.
        do {
            _ = try await call("files_read", ["path": "Shared/../Shared-private/x.txt"])
            XCTFail("A parent component must be refused")
        } catch {}
    }

    // MARK: - Links swapped in after the check

    /// Replaces a folder with a link to `target`, as another process could between the check and the use.
    private func swapFolderForLink(_ name: String, to target: URL) throws {
        let url = shared.appendingPathComponent(name)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
    }

    func testAFolderSwappedForALinkAfterTheCheckIsNotWrittenThrough() throws {
        try FileManager.default.createDirectory(
            at: shared.appendingPathComponent("sub"),
            withIntermediateDirectories: true
        )
        let resolved = try access.resolve("Shared/sub/new.txt")
        try swapFolderForLink("sub", to: sibling)

        XCTAssertThrowsError(try FilesOperations.write(resolved, content: "x", overwrite: false, precondition: .init()))
        {
            XCTAssertEqual($0 as? FilesError, .changedWhileWorking("Shared/sub/new.txt"))
        }
        XCTAssertThrowsError(try FilesOperations.append(resolved, content: "x", createIfMissing: true))
        XCTAssertThrowsError(try FilesOperations.makeDirectory(try access.resolve("Shared/sub/made")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sibling.path), [])
    }

    func testAFolderSwappedForALinkAfterTheCheckIsNotReadListedOrCreatedThrough() throws {
        try FileManager.default.createDirectory(
            at: shared.appendingPathComponent("sub"),
            withIntermediateDirectories: true
        )
        _ = try write("secret", to: "secret.txt", in: sibling)
        _ = try write("inside", to: "secret.txt", in: shared.appendingPathComponent("sub"))
        let file = try access.resolve("Shared/sub/secret.txt")
        let folder = try access.resolve("Shared/sub")
        let deep = try access.resolve("Shared/sub/a/b")
        try swapFolderForLink("sub", to: sibling)

        XCTAssertThrowsError(try FilesOperations.read(file, offset: 0, maxBytes: 100, format: .auto))
        XCTAssertThrowsError(try FilesOperations.list(folder, glob: nil, includeHidden: false, offset: 0, limit: 10))
        XCTAssertThrowsError(
            try FilesOperations.search(
                in: [folder],
                name: nil,
                content: "secret",
                includeHidden: false,
                limit: 5,
                seconds: 5
            )
        )
        XCTAssertThrowsError(try FilesOperations.makeDirectory(deep))
        XCTAssertThrowsError(try FilesOperations.trash(file))
        XCTAssertThrowsError(
            try FilesOperations.move(file, to: try access.resolve("Shared/moved.txt", followingFinalSymlink: false))
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sibling.path), ["secret.txt"])
        XCTAssertEqual(try text(at: sibling.appendingPathComponent("secret.txt")), "secret")
    }

    func testAFileSwappedForALinkAfterTheCheckIsReplacedNotWrittenThrough() throws {
        let outside = try write("outside", to: "outside.txt", in: sibling)
        _ = try write("v1", to: "doc.txt")
        let resolved = try access.resolve("Shared/doc.txt")
        try FileManager.default.removeItem(at: shared.appendingPathComponent("doc.txt"))
        try link("doc.txt", to: outside)

        // The new link is refused when its content would be checked; the target is never written.
        XCTAssertThrowsError(
            try FilesOperations.write(resolved, content: "mine", overwrite: true, precondition: .init())
        )
        XCTAssertThrowsError(try FilesOperations.append(resolved, content: "mine", createIfMissing: false))
        XCTAssertThrowsError(try FilesOperations.read(resolved, offset: 0, maxBytes: 10, format: .auto))
        XCTAssertEqual(try text(at: outside), "outside")
    }

    func testANewFileIsNotCreatedThroughALinkPlacedAtItsName() throws {
        let outside = sibling.appendingPathComponent("target.txt")
        let resolved = try access.resolve("Shared/new.txt")
        try link("new.txt", to: outside)

        XCTAssertThrowsError(try FilesOperations.write(resolved, content: "x", overwrite: false, precondition: .init()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
    }

    // MARK: - Search, stat, and trash under swaps

    func testASearchDoesNotFollowAFolderSwappedForALinkWhileItRuns() throws {
        try FileManager.default.createDirectory(
            at: shared.appendingPathComponent("sub"),
            withIntermediateDirectories: true
        )
        _ = try write("needle", to: "a.txt", in: shared.appendingPathComponent("sub"))
        _ = try write("needle", to: "secret.txt", in: sibling)

        var swapped = false
        let result = try FilesOperations.search(
            in: [try access.resolve("Shared")],
            name: nil,
            content: "needle",
            includeHidden: false,
            limit: 10,
            seconds: 5,
            beforeOpening: { name in
                guard name == "sub", !swapped else { return }
                swapped = true
                try? self.swapFolderForLink("sub", to: self.sibling)
            }
        )
        XCTAssertTrue(swapped)
        XCTAssertEqual(result.objectValue?["matches"]?.arrayValue?.count, 0)
    }

    func testASearchDoesNotReadAFileSwappedForALinkWhileItRuns() throws {
        let outside = try write("needle", to: "secret.txt", in: sibling)
        _ = try write("needle", to: "f.txt")
        let result = try FilesOperations.search(
            in: [try access.resolve("Shared")],
            name: nil,
            content: "needle",
            includeHidden: false,
            limit: 10,
            seconds: 5,
            beforeOpening: { name in
                guard name == "f.txt" else { return }
                try? FileManager.default.removeItem(at: self.shared.appendingPathComponent("f.txt"))
                try? self.link("f.txt", to: outside)
            }
        )
        XCTAssertEqual(result.objectValue?["matches"]?.arrayValue?.count, 0)
    }

    func testStatRefusesAFolderSwappedForALinkAfterTheCheck() throws {
        try FileManager.default.createDirectory(
            at: shared.appendingPathComponent("sub"),
            withIntermediateDirectories: true
        )
        _ = try write("x", to: "f.txt", in: shared.appendingPathComponent("sub"))
        _ = try write("y", to: "f.txt", in: sibling)
        let item = try access.resolve("Shared/sub/f.txt")
        let link = try access.resolve("Shared/sub/f.txt", followingFinalSymlink: false)
        try swapFolderForLink("sub", to: sibling)
        XCTAssertThrowsError(try FilesOperations.stat(item, linkItem: link, includeHash: true))
    }

    /// A link to the shared root has an empty canonical path, which the old
    /// `canonicalComponents.last!` could not unwrap.
    func testStatHandlesALinkToTheSharedRoot() throws {
        try link("rootlink", to: shared)
        let item = try access.resolve("Shared/rootlink")
        let linkItem = try access.resolve("Shared/rootlink", followingFinalSymlink: false)
        XCTAssertFalse(item.isRoot, "the path as written is a link, not the root")
        XCTAssertTrue(item.canonicalComponents.isEmpty, "the canonical path is the root itself")
        let stat = try FilesOperations.stat(item, linkItem: linkItem, includeHash: false)
        XCTAssertEqual(stat.objectValue?["isSymlink"], true)
        XCTAssertEqual(stat.objectValue?["type"], "directory")
        XCTAssertEqual(stat.objectValue?["name"], "Shared")
    }

    func testStatReportsLinksAndHashesThroughTheDescriptor() throws {
        _ = try write("abc", to: "a.txt")
        try link("alias", to: shared.appendingPathComponent("a.txt"))
        let plain = try FilesOperations.stat(
            try access.resolve("Shared/a.txt"),
            linkItem: try access.resolve("Shared/a.txt", followingFinalSymlink: false),
            includeHash: true
        )
        XCTAssertEqual(plain.objectValue?["isSymlink"], false)
        XCTAssertEqual(plain.objectValue?["sha256"], .string(FilesHash.sha256(of: Data("abc".utf8))))
        let alias = try FilesOperations.stat(
            try access.resolve("Shared/alias"),
            linkItem: try access.resolve("Shared/alias", followingFinalSymlink: false),
            includeHash: false
        )
        XCTAssertEqual(alias.objectValue?["isSymlink"], true)
        XCTAssertEqual(alias.objectValue?["path"], "Shared/alias")
        let root = try FilesOperations.stat(
            try access.resolve("Shared"),
            linkItem: try access.resolve("Shared"),
            includeHash: false
        )
        XCTAssertEqual(root.objectValue?["type"], "directory")
    }

    func testAPipeInASharedFolderIsRefusedAndNeverBlocks() throws {
        let pipe = shared.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o644), 0)
        _ = try write("needle", to: "plain.txt")

        XCTAssertThrowsError(try read("Shared/pipe")) {
            XCTAssertEqual($0 as? FilesError, .notAFile("Shared/pipe"))
        }
        XCTAssertThrowsError(try writeFile("Shared/pipe", "x", overwrite: true))
        XCTAssertThrowsError(
            try FilesOperations.append(try access.resolve("Shared/pipe"), content: "x", createIfMissing: true)
        )
        let stat = try FilesOperations.stat(
            try access.resolve("Shared/pipe"),
            linkItem: try access.resolve("Shared/pipe", followingFinalSymlink: false),
            includeHash: false
        )
        XCTAssertEqual(stat.objectValue?["type"], "other")
        XCTAssertThrowsError(
            try FilesOperations.stat(
                try access.resolve("Shared/pipe"),
                linkItem: try access.resolve("Shared/pipe", followingFinalSymlink: false),
                includeHash: true
            )
        )
        let listing = try FilesOperations.list(
            try access.resolve("Shared"),
            glob: "pipe",
            includeHidden: false,
            offset: 0,
            limit: 10
        )
        XCTAssertEqual(listing.objectValue?["entries"]?.arrayValue?.first?.objectValue?["type"], "other")

        let found = try FilesOperations.search(
            in: [try access.resolve("Shared")],
            name: nil,
            content: "needle",
            includeHidden: false,
            limit: 10,
            seconds: 5
        )
        XCTAssertEqual(found.objectValue?["matches"]?.arrayValue?.count, 1)
    }

    private func removeFromTrash(_ name: String) {
        if let trash = try? FileManager.default.url(
            for: .trashDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) {
            try? FileManager.default.removeItem(at: trash.appendingPathComponent(name))
        }
    }

    func testTrashMovesThePinnedItem() throws {
        let name = "imcp-trash-\(UUID().uuidString).txt"
        defer { removeFromTrash(name) }
        let url = try write("x", to: name)
        let result = try FilesOperations.trash(try access.resolve("Shared/\(name)", followingFinalSymlink: false))
        XCTAssertEqual(result.objectValue?["trashed"], true)
        XCTAssertFalse(FilesAccess.lexists(url.path))
    }

    func testTrashPutsBackAnItemThatWasSwappedInAfterTheCheck() throws {
        let name = "imcp-trash-\(UUID().uuidString).txt"
        defer { removeFromTrash(name) }
        let outside = try write("outside", to: "outside.txt", in: sibling)
        let url = try write("original", to: name)
        let item = try access.resolve("Shared/\(name)", followingFinalSymlink: false)

        XCTAssertThrowsError(
            try FilesOperations.trash(
                item,
                afterCheck: {
                    // Another process moves the file away and puts a link to an outside file in its place
                    // right between the pin check and trashItem, exercising post-trash recovery.
                    try? FileManager.default.moveItem(at: url, to: self.shared.appendingPathComponent("moved-away.txt"))
                    try? self.link(name, to: outside)
                }
            )
        ) { XCTAssertEqual($0 as? FilesError, .changedWhileWorking("Shared/\(name)")) }

        // What was trashed is back where it was, and nothing outside was touched.
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: url.path))
        XCTAssertEqual(try text(at: outside), "outside")
        XCTAssertEqual(try text(at: shared.appendingPathComponent("moved-away.txt")), "original")
    }

    func testAppendRefusesAFileWithMoreThanOneHardLink() throws {
        let outside = try write("secret", to: "secret.txt", in: sibling)
        let linked = shared.appendingPathComponent("linked.txt")
        try FileManager.default.linkItem(at: outside, to: linked)
        XCTAssertThrowsError(
            try FilesOperations.append(
                try access.resolve("Shared/linked.txt"),
                content: "\nappended",
                createIfMissing: false
            )
        ) {
            XCTAssertEqual($0 as? FilesError, .hardLinked("Shared/linked.txt"))
        }
        XCTAssertEqual(try text(at: outside), "secret")
    }

    func testTrashRefusesAnItemSwappedBeforeThePinIsChecked() throws {
        let name = "imcp-trash-\(UUID().uuidString).txt"
        defer { removeFromTrash(name) }
        let url = try write("original", to: name)
        let item = try access.resolve("Shared/\(name)", followingFinalSymlink: false)
        XCTAssertThrowsError(
            try FilesOperations.trash(
                item,
                beforeMove: {
                    try? FileManager.default.removeItem(at: url)
                    _ = try? self.write("replacement", to: name)
                }
            )
        ) { XCTAssertEqual($0 as? FilesError, .changedWhileWorking("Shared/\(name)")) }
        XCTAssertEqual(try text(at: url), "replacement")
    }

    // MARK: - Spellings that the file system treats as the same name

    /// APFS folds "ſ" (long s) to "s", so this names the same folder as `<id>.photoslibrary`.
    private func photosLibrarySpelledWithLongS() throws -> (real: URL, name: String) {
        let id = UUID().uuidString
        let real = shared.appendingPathComponent("T-\(id).photoslibrary")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let name = "T-\(id).photo\u{17F}library"
        try XCTSkipUnless(
            FilesAccess.lexists(shared.appendingPathComponent(name).path),
            "This volume doesn't fold the long s, so the spelling can't reach the library."
        )
        return (real, name)
    }

    private func resolvedWithoutNameChecks(_ name: String) -> FilesAccess.Resolved {
        FilesAccess.Resolved(
            root: access.roots[0],
            url: shared.appendingPathComponent(name),
            relativeComponents: [name]
        )
    }

    func testAPhotosLibrarySpelledWithALongSIsRefused() throws {
        let (real, name) = try photosLibrarySpelledWithLongS()
        for follow in [true, false] {
            assertRefused(
                "Shared/\(name)",
                { if case .photosLibrary = $0 { true } else { false } },
                followingFinalSymlink: follow
            )
        }
        XCTAssertTrue(FilesAccess.lexists(real.path))
    }

    /// The name check isn't the only guard: trash and move look at where the item is on disk.
    func testTrashAndMoveRefuseALibraryWhoseSpellingPassesTheNameCheck() throws {
        let (real, name) = try photosLibrarySpelledWithLongS()
        let item = resolvedWithoutNameChecks(name)
        XCTAssertThrowsError(try FilesOperations.trash(item)) {
            guard case .photosLibrary = $0 as? FilesError else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(FilesAccess.lexists(real.path), "the library is still where it was")

        XCTAssertThrowsError(
            try FilesOperations.move(item, to: resolvedWithoutNameChecks("Elsewhere"))
        ) {
            guard case .photosLibrary = $0 as? FilesError else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(FilesAccess.lexists(real.path))
        XCTAssertFalse(FilesAccess.lexists(shared.appendingPathComponent("Elsewhere").path))
    }

    func testWriteKeepsExtendedAttributesAndTheNameOnDisk() throws {
        let url = try write("old", to: "Mixed Case.txt")
        let tags = Data("tag-data".utf8)
        let result = tags.withUnsafeBytes {
            setxattr(url.path, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, tags.count, 0, 0)
        }
        XCTAssertEqual(result, 0)
        chmod(url.path, 0o640)
        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)

        _ = try FilesOperations.write(
            try access.resolve("Shared/mixed case.TXT"),
            content: "new",
            overwrite: true,
            precondition: .init()
        )

        let names = try FileManager.default.contentsOfDirectory(atPath: shared.path)
        XCTAssertEqual(names, ["Mixed Case.txt"], "the name keeps the file system's spelling")
        XCTAssertEqual(try text(at: url), "new")
        var buffer = [UInt8](repeating: 0, count: 64)
        let length = getxattr(url.path, "com.apple.metadata:_kMDItemUserTags", &buffer, buffer.count, 0, 0)
        XCTAssertEqual(Data(buffer.prefix(max(length, 0))), tags)
        var info = stat()
        XCTAssertEqual(stat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o640)
        let modified = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        )
        XCTAssertGreaterThan(modified, old, "new content gets a new modification date")
    }

    // MARK: - Review gaps (#25)

    /// A file put at the name after the precondition was checked is not replaced.
    func testWriteDoesNotReplaceAFileSwappedInAfterTheCheck() throws {
        let url = try write("v1", to: "doc.txt")
        let hash = try FilesHash.sha256(of: url)
        XCTAssertThrowsError(
            try FilesOperations.write(
                try access.resolve("Shared/doc.txt"),
                content: "mine",
                overwrite: false,
                precondition: .init(sha256: hash),
                beforeReplace: {
                    try? FileManager.default.moveItem(at: url, to: self.shared.appendingPathComponent("old.txt"))
                    _ = try? self.write("theirs", to: "doc.txt")
                }
            )
        ) {
            guard case FilesError.changedSinceRead = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try text(at: url), "theirs")
        XCTAssertEqual(try text(at: shared.appendingPathComponent("old.txt")), "v1")
        let names = try FileManager.default.contentsOfDirectory(atPath: shared.path).sorted()
        XCTAssertEqual(names, ["doc.txt", "old.txt"], "no temporary file is left")
    }

    /// A file changed in place after the check is not replaced when the client gave a precondition.
    func testWriteDoesNotReplaceAFileChangedInPlaceAfterTheCheck() throws {
        let url = try write("v1", to: "doc.txt")
        let hash = try FilesHash.sha256(of: url)
        XCTAssertThrowsError(
            try FilesOperations.write(
                try access.resolve("Shared/doc.txt"),
                content: "mine",
                overwrite: false,
                precondition: .init(sha256: hash),
                beforeReplace: {
                    guard let handle = try? FileHandle(forWritingTo: url) else { return }
                    handle.seekToEndOfFile()
                    handle.write(Data(" and more".utf8))
                    try? handle.close()
                }
            )
        ) {
            guard case FilesError.changedSinceRead = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try text(at: url), "v1 and more")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shared.path), ["doc.txt"])
    }

    func testWriteRefusesWhenTheFileIsRemovedAfterTheCheck() throws {
        let url = try write("v1", to: "doc.txt")
        XCTAssertThrowsError(
            try FilesOperations.write(
                try access.resolve("Shared/doc.txt"),
                content: "mine",
                overwrite: true,
                precondition: .init(),
                beforeReplace: { try? FileManager.default.removeItem(at: url) }
            )
        ) {
            guard case FilesError.changedSinceRead = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shared.path), [])
    }

    /// The old check passed any item under a folder named `.Trash`. An item swapped out inside such a folder
    /// is now caught, and what was trashed in its place is put back.
    func testTrashIsNotFooledByAFolderNamedTrash() throws {
        let name = "imcp-trash-\(UUID().uuidString).txt"
        defer { removeFromTrash(name) }
        let fake = shared.appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        let url = try write("original", to: name, in: fake)
        let item = try access.resolve("Shared/.Trash/\(name)", followingFinalSymlink: false)
        XCTAssertThrowsError(
            try FilesOperations.trash(
                item,
                afterCheck: {
                    try? FileManager.default.moveItem(at: url, to: fake.appendingPathComponent("moved.txt"))
                    _ = try? self.write("replacement", to: name, in: fake)
                }
            )
        ) { XCTAssertEqual($0 as? FilesError, .changedWhileWorking("Shared/.Trash/\(name)")) }
        XCTAssertEqual(try text(at: url), "replacement", "what was trashed in its place is back")
        XCTAssertEqual(try text(at: fake.appendingPathComponent("moved.txt")), "original")
    }

    func testOnlyTheRealTrashCountsAsTheTrash() throws {
        let trashes = FilesOperations.trashDirectories(forItemIn: shared)
        let home = try XCTUnwrap(FilesAccess.realPath(NSHomeDirectoryForUser(NSUserName()) ?? NSHomeDirectory()))
        let userTrash = try XCTUnwrap(FilesAccess.realPath(home + "/.Trash"))
        XCTAssertTrue(trashes.contains(userTrash), "\(trashes)")
        XCTAssertTrue(FilesOperations.isInside(userTrash + "/a.txt", anyOf: trashes))
        XCTAssertFalse(FilesOperations.isInside(userTrash, anyOf: trashes), "the Trash itself isn't inside it")
        XCTAssertFalse(FilesOperations.isInside(shared.path + "/.Trash/a.txt", anyOf: trashes))
        XCTAssertFalse(FilesOperations.isInside(shared.path + "/.Trashes/501/a.txt", anyOf: trashes))
        XCTAssertFalse(FilesOperations.isInside(userTrash + "-other/a.txt", anyOf: trashes))
        let iCloudTrash = home + "/Library/Mobile Documents/.Trash"
        XCTAssertTrue(
            FilesOperations.isInside((FilesAccess.realPath(iCloudTrash) ?? iCloudTrash) + "/a.txt", anyOf: trashes),
            "iCloud Drive's Trash, where Desktop and Documents items go when they sync"
        )
        XCTAssertFalse(FilesOperations.isInside(home + "/Library/Mobile Documents/x/.Trash/a.txt", anyOf: trashes))
        XCTAssertTrue(FilesOperations.samePath(userTrash + "/A.txt", userTrash + "/./a.txt"))
        XCTAssertFalse(FilesOperations.samePath(userTrash + "/a.txt", userTrash + "/a.txt/b"))
    }

    func testAFullCopyKeepsASpaceMargin() throws {
        let data = Data((0 ..< 200_000).map { UInt8(truncatingIfNeeded: $0) })
        try data.write(to: shared.appendingPathComponent("a.bin"))
        let gigabyte: Int64 = 1_073_741_824
        XCTAssertEqual(FilesOperations.spaceMargin(total: 100 * gigabyte), gigabyte)
        XCTAssertEqual(FilesOperations.spaceMargin(total: 10 * gigabyte), gigabyte / 2)

        // Too little room: refused, and nothing is left at the destination.
        let total: Int64 = 1_000_000
        let tight = FilesOperations.VolumeSpace(
            available: Int64(data.count) + FilesOperations.spaceMargin(total: total) - 1,
            total: total
        )
        XCTAssertThrowsError(
            try FilesOperations.copy(
                try access.resolve("Shared/a.bin"),
                to: try access.resolve("Shared/b.bin", followingFinalSymlink: false),
                allowClone: false,
                space: { _ in tight }
            )
        ) {
            guard case FilesError.notEnoughSpace(path: "Shared/b.bin", _, _) = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(FilesAccess.lexists(shared.appendingPathComponent("b.bin").path))

        // Exactly enough: the full copy goes through.
        let enough = FilesOperations.VolumeSpace(available: tight.available + 1, total: total)
        let result = try FilesOperations.copy(
            try access.resolve("Shared/a.bin"),
            to: try access.resolve("Shared/b.bin", followingFinalSymlink: false),
            allowClone: false,
            space: { _ in enough }
        )
        XCTAssertEqual(result.objectValue?["cloned"], false)
        XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("b.bin")), data)

        // A clone takes no space, so the margin doesn't apply to it.
        do {
            let clone = try FilesOperations.copy(
                try access.resolve("Shared/a.bin"),
                to: try access.resolve("Shared/c.bin", followingFinalSymlink: false),
                space: { _ in .init(available: 0, total: total) }
            )
            XCTAssertEqual(clone.objectValue?["cloned"], true)
            XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("c.bin")), data)
        } catch FilesError.notEnoughSpace {
            throw XCTSkip("This volume can't clone, so the copy was a full one and was checked.")
        }
    }

    func testVolumeSpaceReadsTheDestinationVolume() throws {
        let folder = try FilesDirectory.open(access.roots[0], components: [], displayPath: "Shared")
        let space = try XCTUnwrap(FilesOperations.volumeSpace(of: folder))
        XCTAssertGreaterThan(space.total, 0)
        XCTAssertGreaterThan(space.available, 0)
    }

    // MARK: - A replaced file goes to the Trash

    func testAReplacedFileGoesToTheTrash() throws {
        _ = try write("v1", to: "doc.txt")
        let result = try writeFile("Shared/doc.txt", "v2", overwrite: true)
        // The other tests send replaced files to a temporary folder; this one checks where they go.
        XCTAssertTrue(result["replacedItemInTrash"]?.stringValue?.hasPrefix(replacedFiles.path) ?? false, "\(result)")
    }

    func testTheRealTrashTakesAReplacedFile() throws {
        FilesOperations.replacedFileTrash = FilesOperations.trashEntry
        _ = try write("v1", to: "doc.txt")
        let result = try writeFile("Shared/doc.txt", "v2", overwrite: true)
        defer {
            // Remove only the file this test sent to the Trash, by the path it reported.
            if let place = result["replacedItemInTrash"]?.stringValue {
                try? FileManager.default.removeItem(atPath: (place as NSString).expandingTildeInPath)
            }
        }
        let place = try XCTUnwrap(result["replacedItemInTrash"]?.stringValue, "\(result)")
        let trashed = URL(fileURLWithPath: (place as NSString).expandingTildeInPath)
        XCTAssertTrue(trashed.lastPathComponent.hasPrefix("doc (replaced "), trashed.lastPathComponent)
        XCTAssertEqual(trashed.pathExtension, "txt")
        XCTAssertEqual(try text(at: trashed), "v1")
        XCTAssertEqual(try text(at: shared.appendingPathComponent("doc.txt")), "v2")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shared.path), ["doc.txt"])
        XCTAssertNil(result["replacedItemKeptAt"])
    }

    func testAReplacedFileIsKeptNextToTheFileWhenTheTrashFails() throws {
        _ = try write("v1", to: "doc.txt")
        let result =
            try FilesOperations.write(
                try access.resolve("Shared/doc.txt"),
                content: "v2",
                overwrite: true,
                precondition: .init(),
                moveToTrash: { _, _, path, _ in throw FilesError.trashUnverified(path) }
            ).objectValue ?? [:]
        let kept = try XCTUnwrap(result["replacedItemKeptAt"]?.stringValue, "\(result)")
        XCTAssertTrue(kept.hasPrefix("Shared/doc (replaced "), kept)
        XCTAssertNotNil(result["replacedItemNote"])
        XCTAssertNil(result["replacedItemInTrash"])
        let keptName = String(kept.dropFirst("Shared/".count))
        XCTAssertEqual(try text(at: shared.appendingPathComponent(keptName)), "v1", "the old content is never lost")
        XCTAssertEqual(try text(at: shared.appendingPathComponent("doc.txt")), "v2")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shared.path).count, 2)
    }

    func testReplacedNamesSayWhatAndWhen() {
        let date = Date(timeIntervalSince1970: 0)
        let stamp = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
            return formatter.string(from: date)
        }()
        XCTAssertEqual(FilesOperations.replacedName(for: "notes.txt", at: date), "notes (replaced \(stamp)).txt")
        XCTAssertEqual(
            FilesOperations.replacedName(for: "notes.txt", at: date, attempt: 2),
            "notes (replaced \(stamp) 2).txt"
        )
        XCTAssertEqual(FilesOperations.replacedName(for: ".zshrc", at: date), ".zshrc (replaced \(stamp))")
        XCTAssertEqual(FilesOperations.replacedName(for: "Makefile", at: date), "Makefile (replaced \(stamp))")
        let long = FilesOperations.replacedName(for: String(repeating: "é", count: 200) + ".md", at: date)
        XCTAssertLessThanOrEqual(long.utf8.count, 255)
        XCTAssertTrue(long.hasSuffix("(replaced \(stamp)).md"))
    }
}
