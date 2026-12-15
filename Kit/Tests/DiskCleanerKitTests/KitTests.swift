import XCTest
@testable import DiskCleanerKit

/// Builds a small real folder tree, scans it, and checks everything on top of the scan.
final class KitTests: XCTestCase {
    var root: URL!
    var fakeTrash: URL!
    var logURL: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dck-" + UUID().uuidString)
        root = base.appendingPathComponent("root")
        fakeTrash = base.appendingPathComponent("trash")
        logURL = base.appendingPathComponent("log/deletions.jsonl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)

        try write("big.dmg", bytes: 400_000, modified: "2020-05-01")
        try write("notes.txt", bytes: 10_000, modified: "2024-02-01")
        try write("Photos/a.JPG", bytes: 120_000, modified: "2021-03-01")
        try write("Photos/b.jpg", bytes: 80_000, modified: "2023-03-01")
        try write("Photos/raw/c.cr2", bytes: 300_000, modified: "2019-01-01")
        try write("proj/node_modules/x/index.js", bytes: 50_000, modified: "2024-01-01")
        try write("proj/node_modules/x/node_modules/y/y.js", bytes: 20_000, modified: "2024-01-01")
        try write("proj/src/main.swift", bytes: 5_000, modified: "2024-06-01")
        try write(".hidden", bytes: 4_096, modified: "2024-06-01")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: root.appendingPathComponent("big.dmg"), to: root.appendingPathComponent("Photos/big-link.dmg"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link-to-photos"), withDestinationURL: root.appendingPathComponent("Photos"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private func write(_ relative: String, bytes: Int, modified: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: bytes).write(to: url)
        let date = try XCTUnwrap(Format.parseDate(modified))
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func scan() throws -> ScanIndex {
        try Scanner(path: root.path).run()
    }

    /// Bytes on disk according to the file system, the same thing `du` reports.
    private func allocated(_ relative: String) -> Int64 {
        var st = stat()
        lstat(root.appendingPathComponent(relative).path, &st)
        return Int64(st.st_blocks) * 512
    }

    private func makeEngine() -> DiskEngine {
        let engine = DiskEngine(auditLog: AuditLog(url: logURL), validator: .standard(ownPaths: []))
        let trash = fakeTrash!
        engine.trasher = { url in
            let destination = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        return engine
    }

    private func scanned(_ engine: DiskEngine) throws -> ScanIndex {
        try engine.startScan(path: root.path)
        XCTAssertEqual(engine.waitForScan(timeout: 20).phase, .ready)
        return try XCTUnwrap(engine.index)
    }

    // MARK: Scanner and index

    func testScanTotalsMatchTheFileSystem() throws {
        let index = try scan()
        let files = ["big.dmg", "notes.txt", "Photos/a.JPG", "Photos/b.jpg", "Photos/raw/c.cr2",
                     "proj/node_modules/x/index.js", "proj/node_modules/x/node_modules/y/y.js",
                     "proj/src/main.swift", ".hidden", "link-to-photos"]
        let expected = files.reduce(Int64(0)) { $0 + allocated($1) }
        XCTAssertEqual(index.root.allocSize, expected, "the hard link must be counted once")
        XCTAssertEqual(index.root.fileCount, files.count + 1, "ten names plus the hard link")
        XCTAssertEqual(index.unreadableCount, 0)

        let photos = try XCTUnwrap(index.lookup(path: root.path + "/Photos"))
        let info = index.info(photos)
        XCTAssertTrue(info.isDirectory)
        // Either name of the hard-linked file may have been counted, but never both.
        let linkedSize = allocated("big.dmg")
        let photosOwn = allocated("Photos/a.JPG") + allocated("Photos/b.jpg") + allocated("Photos/raw/c.cr2")
        XCTAssertTrue(info.allocSize == photosOwn || info.allocSize == photosOwn + linkedSize)
        XCTAssertEqual(index.path(of: photos), index.rootPath + "/Photos")
    }

    func testSymlinksAreNotFollowed() throws {
        let index = try scan()
        let link = try XCTUnwrap(index.lookup(path: index.rootPath + "/link-to-photos"))
        let info = index.info(link)
        XCTAssertTrue(info.flags.contains(.symlink))
        XCTAssertFalse(info.isDirectory)
        XCTAssertEqual(info.childCount, 0)
    }

    func testLookupAcceptsUnresolvedAndDifferentlyCasedPaths() throws {
        let index = try scan()
        // The temporary directory lives under /var, a symlink to /private/var.
        XCTAssertNotNil(index.lookup(path: root.path + "/Photos/raw/c.cr2"))
        XCTAssertNotNil(index.lookup(path: index.rootPath + "/photos/RAW/"))
        XCTAssertNil(index.lookup(path: index.rootPath + "/nope"))
        XCTAssertNil(index.lookup(path: "/usr"))
    }

    func testChildrenAreSortedBySizeAndPaged() throws {
        let index = try scan()
        let page = index.children(of: 0, limit: 2)
        XCTAssertEqual(page.total, 7)
        XCTAssertEqual(page.items.count, 2)
        XCTAssertGreaterThanOrEqual(page.items[0].allocSize, page.items[1].allocSize)
        XCTAssertEqual(page.items.reduce(0) { $0 + $1.allocSize } + page.remainingSize, index.root.allocSize)

        let byName = index.children(of: 0, sortBy: .name, ascending: true).items.map(\.name)
        XCTAssertEqual(byName, [".hidden", "big.dmg", "empty", "link-to-photos", "notes.txt", "Photos", "proj"])
    }

    func testSunburstCoversTheCircleWithoutOverlap() throws {
        let index = try scan()
        let segments = index.sunburst(root: 0, maxDepth: 6, minFraction: 0.0001)
        let first = segments.filter { $0.depth == 1 }.sorted { $0.start < $1.start }
        XCTAssertEqual(first.first?.start ?? 1, 0, accuracy: 1e-9)
        XCTAssertEqual(first.last?.end ?? 0, 1, accuracy: 1e-9)
        for (a, b) in zip(first, first.dropFirst()) {
            XCTAssertEqual(a.end, b.start, accuracy: 1e-9)
        }
        XCTAssertEqual(first.reduce(0) { $0 + $1.size }, index.root.allocSize)
        // Every deeper slice sits inside a slice one ring further in.
        for s in segments where s.depth > 1 {
            XCTAssertTrue(segments.contains { $0.depth == s.depth - 1 && $0.start <= s.start + 1e-9 && $0.end >= s.end - 1e-9 })
        }

        let coarse = index.sunburst(root: 0, maxDepth: 6, minFraction: 0.2)
        let aggregate = try XCTUnwrap(coarse.first { $0.depth == 1 && $0.isAggregate })
        XCTAssertGreaterThan(aggregate.itemCount, 1)
        XCTAssertEqual(coarse.filter { $0.depth == 1 }.reduce(0) { $0 + $1.size }, index.root.allocSize)
    }

    func testMarkDeletedUpdatesEveryAncestor() throws {
        let index = try scan()
        let before = index.root
        let raw = try XCTUnwrap(index.lookup(path: index.rootPath + "/Photos/raw"))
        let rawInfo = index.info(raw)
        let photos = try XCTUnwrap(index.lookup(path: index.rootPath + "/Photos"))
        let photosBefore = index.info(photos)

        index.markDeleted(raw)
        index.markDeleted(raw)

        XCTAssertEqual(index.root.allocSize, before.allocSize - rawInfo.allocSize)
        XCTAssertEqual(index.root.fileCount, before.fileCount - 1)
        XCTAssertEqual(index.info(photos).allocSize, photosBefore.allocSize - rawInfo.allocSize)
        XCTAssertNil(index.lookup(path: index.rootPath + "/Photos/raw/c.cr2"))
        XCTAssertEqual(index.revision, 1)
        XCTAssertEqual(try index.find(FileFilter().with { $0.extensions = ["cr2"] }).totalMatches, 0)
    }

    // MARK: Queries

    func testFindByExtensionIgnoresCaseAndSortsBySize() throws {
        let index = try scan()
        var filter = FileFilter()
        filter.extensions = ["JPG", ".jpg"]
        let result = try index.find(filter)
        XCTAssertEqual(result.items.map { ($0.path as NSString).lastPathComponent }, ["a.JPG", "b.jpg"])
        XCTAssertEqual(result.totalMatches, 2)
        XCTAssertEqual(result.totalSize, allocated("Photos/a.JPG") + allocated("Photos/b.jpg"))

        filter.extensions = ["doesnotexist"]
        XCTAssertEqual(try index.find(filter).totalMatches, 0)
    }

    func testFindByFolderSizeAndDates() throws {
        let index = try scan()
        var filter = FileFilter()
        filter.folder = root.path + "/Photos"
        filter.modifiedBefore = Format.parseDate("2022-01-01")
        let old = try index.find(filter, sortBy: .modified, ascending: true)
        XCTAssertEqual(old.items.map(\.info.name).filter { !$0.hasPrefix("big") }, ["c.cr2", "a.JPG"])

        var large = FileFilter()
        large.minSize = 250_000
        let names = Set(try index.find(large).items.map(\.info.name))
        XCTAssertTrue(names.contains("c.cr2"))
        XCTAssertFalse(names.contains("a.JPG"))

        var recent = FileFilter()
        recent.modifiedAfter = Format.parseDate("2024-05-01")
        recent.nameContains = "MAIN"
        XCTAssertEqual(try index.find(recent).items.map(\.info.name), ["main.swift"])

        var outside = FileFilter()
        outside.folder = "/usr"
        XCTAssertThrowsError(try index.find(outside))
    }

    func testFindPagesAreConsistent() throws {
        let index = try scan()
        let all = try index.find(FileFilter(), limit: 100).items.map(\.path)
        let firstTwo = try index.find(FileFilter(), limit: 2).items.map(\.path)
        let nextTwo = try index.find(FileFilter(), limit: 2, offset: 2).items.map(\.path)
        XCTAssertEqual(firstTwo + nextTwo, Array(all.prefix(4)))
    }

    func testFolderMatchesAreReportedWholeAndNotNested() throws {
        let index = try scan()
        var filter = FileFilter()
        filter.kind = .folder
        filter.nameEquals = "node_modules"
        let result = try index.find(filter)
        XCTAssertEqual(result.totalMatches, 1, "the nested node_modules is inside the first match")
        XCTAssertEqual(result.totalSize, allocated("proj/node_modules/x/index.js") + allocated("proj/node_modules/x/node_modules/y/y.js"))
        XCTAssertEqual(result.items.first?.info.fileCount, 2)
    }

    func testSummarizeByExtensionAndYear() throws {
        let index = try scan()
        var filter = FileFilter()
        filter.folder = root.path + "/Photos"
        let byExt = try index.summarize(filter, groupBy: .fileExtension)
        let jpg = try XCTUnwrap(byExt.groups.first { $0.key == "jpg" })
        XCTAssertEqual(jpg.count, 2)
        XCTAssertEqual(byExt.groups.reduce(0) { $0 + $1.size }, byExt.totalSize)

        let byYear = try index.summarize(FileFilter(), groupBy: .modifiedYear)
        XCTAssertEqual(byYear.groups.first { $0.key == "2019" }?.count, 1)
        XCTAssertEqual(byYear.groups.reduce(0) { $0 + $1.count }, byYear.totalMatches)
    }

    // MARK: Formatting

    func testFormatting() {
        XCTAssertEqual(Format.bytes(999), "999 B")
        XCTAssertEqual(Format.bytes(1_500_000), "1.50 MB")
        XCTAssertEqual(Format.bytes(287_100_000_000), "287 GB")
        XCTAssertEqual(Format.parseSize("500MB"), 500_000_000)
        XCTAssertEqual(Format.parseSize("1.5 gb"), 1_500_000_000)
        XCTAssertEqual(Format.parseSize("2GiB"), 2_147_483_648)
        XCTAssertNil(Format.parseSize("lots"))
        XCTAssertEqual(Format.parseDate("2024-03-01").map(Format.day), "2024-03-01")
        let now = Format.parseDate("2024-03-31")!
        XCTAssertEqual(Format.parseDate("30d", now: now).map(Format.day), "2024-03-01")
        XCTAssertEqual(Format.parseDate("2y", now: now).map(Format.day), "2022-03-31")
        XCTAssertNotNil(Format.parseDate("2024-03-01T10:00:00Z"))
        XCTAssertNil(Format.parseDate("yesterday"))
        XCTAssertEqual(normalizePath("/a/b/../c/./d/"), "/a/c/d")
    }

    // MARK: Validation and queue

    func testProtectedLocationsAreRefused() {
        let home = NSHomeDirectory()
        let validator = DeletionValidator.standard(home: home, ownPaths: ["/Applications/DiskCleaner.app"])
        for path in ["/", "/System", "/usr", "/Applications", home, home + "/Library", home + "/Documents", "/Users/Shared",
                     "/System/Library/CoreServices", "/usr/bin/swift", home + "/.ssh/id_ed25519", "/Applications/DiskCleaner.app"] {
            XCTAssertFalse(validator.validate(path).isAllowed, path)
        }
        XCTAssertEqual(validator.validate("relative/path").rejection, "Not an absolute path.")
        XCTAssertEqual(validator.validate("/definitely/not/here").rejection, "Does not exist.")
        XCTAssertTrue(validator.validate(root.path + "/big.dmg").isAllowed)
        XCTAssertFalse(validator.validate(root.path, context: DeletionContext(scanRoot: root.path)).isAllowed)
    }

    func testCloudSyncedPathsCarryAWarning() {
        let rule = CloudSyncRule(home: "/Users/someone")
        XCTAssertEqual(rule.check(path: "/Users/someone/Downloads/x", context: DeletionContext()), .allow)
        guard case .warn = rule.check(path: "/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/x", context: DeletionContext()) else {
            return XCTFail("expected a warning")
        }
    }

    func testQueueFoldsChildrenIntoParents() {
        let queue = DeletionQueue()
        func item(_ path: String, _ size: Int64) -> StagedItem {
            StagedItem(path: path, size: size, isDirectory: false, reason: nil, source: .agent, warnings: [], addedAt: Date())
        }
        XCTAssertEqual(queue.add(item("/a/b/one", 1)), .added(replaced: []))
        XCTAssertEqual(queue.add(item("/a/b/two", 2)), .added(replaced: []))
        XCTAssertEqual(queue.add(item("/a/bc", 4)), .added(replaced: []))
        XCTAssertEqual(queue.add(item("/a/b/one", 1)), .alreadyStaged)
        XCTAssertEqual(queue.add(item("/a/b", 3)), .added(replaced: ["/a/b/one", "/a/b/two"]))
        XCTAssertEqual(queue.add(item("/a/b/three", 1)), .coveredBy("/a/b"))
        XCTAssertEqual(queue.items.map(\.path), ["/a/bc", "/a/b"])
        XCTAssertEqual(queue.totalSize, 7)
    }

    // MARK: Engine

    func testStagingDeletesNothingAndTrashingUpdatesTheIndex() throws {
        let engine = makeEngine()
        let index = try scanned(engine)
        let total = index.root.allocSize
        let dmg = root.appendingPathComponent("big.dmg")
        let raw = root.appendingPathComponent("Photos/raw")

        let staged = engine.stage(path: raw.path, reason: "old raw files", source: .agent)
        XCTAssertEqual(staged.status, .staged)
        XCTAssertEqual(staged.size, allocated("Photos/raw/c.cr2"))
        XCTAssertEqual(engine.stage(path: raw.path + "/c.cr2", reason: nil, source: .agent).status, .covered)
        XCTAssertEqual(engine.stage(path: root.path, reason: nil, source: .agent).status, .rejected)
        XCTAssertEqual(engine.stage(path: root.path + "/missing", reason: nil, source: .agent).status, .rejected)
        XCTAssertEqual(engine.stage(path: dmg.path, reason: nil, source: .user).status, .staged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: raw.path), "staging must not delete")
        XCTAssertEqual(index.root.allocSize, total)

        XCTAssertEqual(engine.unstage(paths: [dmg.path], source: .user).count, 1)
        XCTAssertEqual(engine.queue.items.count, 1)

        let outcomes = engine.trashStaged(paths: engine.queue.items.map(\.path))
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertTrue(outcomes[0].succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dmg.path), "unstaged items stay")
        XCTAssertEqual(index.root.allocSize, total - staged.size)
        XCTAssertTrue(engine.queue.items.isEmpty)

        let events = engine.auditLog.recent().map(\.event)
        XCTAssertEqual(events, [.trashed, .unstaged, .staged, .rejected, .rejected, .staged])
        let trashed = try XCTUnwrap(engine.auditLog.recent().first)
        XCTAssertEqual(trashed.reason, "old raw files")
        XCTAssertEqual(trashed.source, .agent)
        XCTAssertNotNil(trashed.trashPath)
    }

    /// An assistant can stage items while the user is looking at the confirmation.
    func testOnlyConfirmedItemsAreTrashed() throws {
        let engine = makeEngine()
        _ = try scanned(engine)
        let dmg = root.appendingPathComponent("big.dmg")
        let notes = root.appendingPathComponent("notes.txt")
        let raw = root.appendingPathComponent("Photos/raw")
        XCTAssertEqual(engine.stage(path: dmg.path, reason: nil, source: .user).status, .staged)
        XCTAssertEqual(engine.stage(path: raw.path, reason: nil, source: .user).status, .staged)
        let confirmed = engine.queue.items.map(\.path)

        // Arrives late, and one of the late items swallows a confirmed one.
        XCTAssertEqual(engine.stage(path: notes.path, reason: "late", source: .agent).status, .staged)
        XCTAssertEqual(engine.stage(path: root.path + "/Photos", reason: "late", source: .agent).status, .staged)

        let outcomes = engine.trashStaged(paths: confirmed)
        XCTAssertEqual(outcomes.map(\.succeeded), [true])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dmg.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: notes.path), "never confirmed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: raw.path), "its folder was never confirmed")
        XCTAssertEqual(engine.queue.items.map { ($0.path as NSString).lastPathComponent }, ["notes.txt", "Photos"])
        XCTAssertTrue(engine.trashStaged(paths: []).isEmpty)
    }

    // MARK: Access token

    func testAccessTokenIsPrivateAndStable() throws {
        let url = logURL.deletingLastPathComponent().appendingPathComponent("mcp-token")
        func mode() throws -> Int? {
            (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        }
        let first = try AccessToken.load(from: url)
        XCTAssertEqual(first.value.count, 64)
        XCTAssertEqual(try mode(), 0o600)
        XCTAssertEqual(try AccessToken.load(from: url).value, first.value)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try AccessToken.load(from: url).value, first.value)
        XCTAssertEqual(try mode(), 0o600, "permissions are tightened again")

        let second = try AccessToken.regenerate(at: url)
        XCTAssertNotEqual(second.value, first.value)
        XCTAssertEqual(try AccessToken.load(from: url).value, second.value)

        try Data().write(to: url)
        XCTAssertEqual(try AccessToken.load(from: url).value.count, 64, "an empty file must not mean an empty token")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["mcp-token"])
        XCTAssertThrowsError(try AccessToken.load(from: URL(fileURLWithPath: "/dev/null/mcp-token")))
    }

    /// Uses the real Trash. Off by default so that test runs leave the user's Trash alone.
    func testRealTrash() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DCK_REAL_TRASH"] == "1", "set DCK_REAL_TRASH=1 to run")
        let engine = DiskEngine(auditLog: AuditLog(url: logURL), validator: .standard(ownPaths: []))
        let index = try scanned(engine)
        let before = index.root.allocSize
        let notes = root.appendingPathComponent("notes.txt")
        let size = allocated("notes.txt")
        XCTAssertEqual(engine.stage(path: notes.path, reason: "real trash test", source: .user).status, .staged)
        let outcome = try XCTUnwrap(engine.trashStaged(paths: engine.queue.items.map(\.path)).first)
        XCTAssertTrue(outcome.succeeded, outcome.error ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: notes.path))
        XCTAssertEqual(index.root.allocSize, before - size)
        let trashPath = try XCTUnwrap(engine.auditLog.recent().first?.trashPath)
        XCTAssertTrue(trashPath.contains("/.Trash/"), trashPath)
        print("TRASHED_TO \(trashPath)")
        // Take the test file back out of the Trash.
        try? FileManager.default.removeItem(atPath: trashPath)
        print("STILL_IN_TRASH \(FileManager.default.fileExists(atPath: trashPath))")
    }

    func testItemsThatVanishAreReportedAndCleared() throws {
        let engine = makeEngine()
        _ = try scanned(engine)
        let notes = root.appendingPathComponent("notes.txt")
        XCTAssertEqual(engine.stage(path: notes.path, reason: nil, source: .user).status, .staged)
        try FileManager.default.removeItem(at: notes)
        let outcomes = engine.trashStaged(paths: engine.queue.items.map(\.path))
        XCTAssertEqual(outcomes.first?.succeeded, false)
        XCTAssertTrue(engine.queue.items.isEmpty)
    }

    func testCancelAndRescan() throws {
        let engine = makeEngine()
        XCTAssertThrowsError(try engine.startScan(path: root.path + "/notes.txt"))
        XCTAssertThrowsError(try engine.startScan(path: "/definitely/not/here"))
        XCTAssertEqual(engine.status().phase, .idle)
        _ = try scanned(engine)
        _ = try scanned(engine)
        XCTAssertEqual(engine.status().rootPath, engine.index?.rootPath)
    }
}

private extension FileFilter {
    func with(_ change: (inout FileFilter) -> Void) -> FileFilter {
        var copy = self
        change(&copy)
        return copy
    }
}
