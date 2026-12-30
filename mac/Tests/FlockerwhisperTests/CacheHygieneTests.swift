import Foundation
import XCTest
@testable import FlockerwhisperCore

final class CacheHygieneTests: XCTestCase {
    private var tempRoot: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FlockerwhisperCacheHygieneTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "CacheHygieneTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        super.tearDown()
    }

    func testBuildFingerprintChangeRotatesStaleE5BundleCacheAndLeavesSharedRootUntouched() async throws {
        let bundleId = "com.flockerwhisper.app"
        let bundleE5 = tempRoot
            .appendingPathComponent(bundleId, isDirectory: true)
            .appendingPathComponent(CacheHygiene.e5CacheDirName, isDirectory: true)
        let sharedE5 = tempRoot
            .appendingPathComponent(CacheHygiene.e5CacheDirName, isDirectory: true)

        let staleEntry = try makeHashEntry(in: bundleE5, osBuild: "24F74", hash: String(repeating: "a", count: 64), bytes: 1024)
        let sharedEntry = try makeHashEntry(in: sharedE5, osBuild: "24F74", hash: String(repeating: "b", count: 64), bytes: 1024)

        defaults.set("old-fingerprint", forKey: "fp")

        let hygiene = CacheHygiene(
            userDefaults: defaults,
            fingerprintKey: "fp",
            cachesBaseURL: tempRoot,
            bundleIdentifier: bundleId,
            fingerprintProvider: { "new-fingerprint" },
            osVersionStringProvider: { "Version 15.5 (Build 24F74)" },
            configureSharedURLCache: false
        )

        hygiene.prepareAtLaunch()
        // Synchronous rotation must remove the active e5bundlecache path immediately before CoreML loads.
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundleE5.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleEntry.path))
        XCTAssertEqual(defaults.string(forKey: "fp"), "new-fingerprint")

        // Wait for async deletion of staged trash directory.
        await hygiene.waitForCoreMLHygiene()
        await hygiene.waitForBackgroundCleanup()

        let parentContents = try FileManager.default.contentsOfDirectory(
            at: tempRoot.appendingPathComponent(bundleId, isDirectory: true),
            includingPropertiesForKeys: nil
        )
        XCTAssertTrue(parentContents.isEmpty, "Staged trash directory should be deleted asynchronously")

        // Non-sandboxed safety: shared ~/Library/Caches/com.apple.e5rt.e5bundlecache must NEVER be touched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedEntry.path))
    }

    func testSameBuildFingerprintPreservesWarmCacheEntries() async throws {
        let bundleId = "com.flockerwhisper.app"
        let bundleE5 = tempRoot
            .appendingPathComponent(bundleId, isDirectory: true)
            .appendingPathComponent(CacheHygiene.e5CacheDirName, isDirectory: true)

        let now = Date()
        let warmEntry = try makeHashEntry(in: bundleE5, osBuild: "24F74", hash: String(repeating: "c", count: 64), bytes: 2048, modifiedAt: now)
        defaults.set("same-fingerprint", forKey: "fp")

        let hygiene = CacheHygiene(
            userDefaults: defaults,
            fingerprintKey: "fp",
            cachesBaseURL: tempRoot,
            bundleIdentifier: bundleId,
            fingerprintProvider: { "same-fingerprint" },
            osVersionStringProvider: { "Version 15.5 (Build 24F74)" },
            nowProvider: { now },
            maxCoreMLCacheBytes: 10_000,
            maxCoreMLEntryAge: 14 * 86_400,
            configureSharedURLCache: false
        )

        await hygiene.waitForCoreMLHygiene()
        XCTAssertTrue(FileManager.default.fileExists(atPath: warmEntry.path))
    }

    func testPrunesOldOSBuildOldEntriesAndEvictsLRUOverSizeCap() async throws {
        let bundleId = "com.flockerwhisper.app"
        let bundleE5 = tempRoot
            .appendingPathComponent(bundleId, isDirectory: true)
            .appendingPathComponent(CacheHygiene.e5CacheDirName, isDirectory: true)

        let now = Date()
        let oldOSDir = bundleE5.appendingPathComponent("24E00", isDirectory: true)
        _ = try makeHashEntry(in: bundleE5, osBuild: "24E00", hash: String(repeating: "1", count: 64), bytes: 1000, modifiedAt: now)

        let expiredEntry = try makeHashEntry(
            in: bundleE5,
            osBuild: "24F74",
            hash: String(repeating: "2", count: 64),
            bytes: 1000,
            modifiedAt: now.addingTimeInterval(-20 * 86_400)
        )
        let olderKeptEntry = try makeHashEntry(
            in: bundleE5,
            osBuild: "24F74",
            hash: String(repeating: "3", count: 64),
            bytes: 4000,
            modifiedAt: now.addingTimeInterval(-3600)
        )
        let newestKeptEntry = try makeHashEntry(
            in: bundleE5,
            osBuild: "24F74",
            hash: String(repeating: "4", count: 64),
            bytes: 4000,
            modifiedAt: now.addingTimeInterval(-60)
        )

        // Also drop a leftover trash directory from an interrupted previous launch.
        let leftoverTrash = tempRoot
            .appendingPathComponent(bundleId, isDirectory: true)
            .appendingPathComponent(CacheHygiene.trashPrefix + "leftover", isDirectory: true)
        try FileManager.default.createDirectory(at: leftoverTrash, withIntermediateDirectories: true)

        defaults.set("same-fp", forKey: "fp")

        let hygiene = CacheHygiene(
            userDefaults: defaults,
            fingerprintKey: "fp",
            cachesBaseURL: tempRoot,
            bundleIdentifier: bundleId,
            fingerprintProvider: { "same-fp" },
            osVersionStringProvider: { "Version 15.5 (Build 24F74)" },
            nowProvider: { now },
            maxCoreMLCacheBytes: 5000, // fits newestKeptEntry (4000) but not both 4000-byte entries
            maxCoreMLEntryAge: 14 * 86_400,
            configureSharedURLCache: false
        )

        await hygiene.waitForCoreMLHygiene()
        await hygiene.waitForBackgroundCleanup()

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldOSDir.path), "Old OS build folder should be pruned")
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredEntry.path), "Entry older than 14 days should be pruned")
        XCTAssertFalse(FileManager.default.fileExists(atPath: olderKeptEntry.path), "Older entry should be LRU-evicted to fit size cap")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newestKeptEntry.path), "Newest warm entry must remain")
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftoverTrash.path), "Leftover trash folder should be removed")
    }

    func testExtractOSBuildParsesVersionStrings() {
        XCTAssertEqual(CacheHygiene.extractOSBuild(from: "Version 15.5 (Build 24F74)"), "24F74")
        XCTAssertEqual(CacheHygiene.extractOSBuild(from: "Version 26.2 (Build 24B8117)"), "24B8117")
        XCTAssertNil(CacheHygiene.extractOSBuild(from: "Version 15.5"))
    }

    func testEmptyBundleIdentifierSkipsCoreMLPath() {
        let hygiene = CacheHygiene(
            userDefaults: defaults,
            cachesBaseURL: tempRoot,
            bundleIdentifier: "",
            configureSharedURLCache: false
        )
        XCTAssertNil(hygiene.bundleCoreMLCacheDirectory())
    }

    // MARK: - Helpers

    @discardableResult
    private func makeHashEntry(
        in e5Root: URL,
        osBuild: String,
        hash: String,
        bytes: Int,
        modifiedAt: Date = Date()
    ) throws -> URL {
        let entryDir = e5Root
            .appendingPathComponent(osBuild, isDirectory: true)
            .appendingPathComponent(hash, isDirectory: true)
        let bundleDir = entryDir.appendingPathComponent("\(hash).bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        let payload = bundleDir.appendingPathComponent("model.bin")
        try Data(repeating: 0x42, count: bytes).write(to: payload)
        let attrs: [FileAttributeKey: Any] = [.modificationDate: modifiedAt]
        try FileManager.default.setAttributes(attrs, ofItemAtPath: payload.path)
        try FileManager.default.setAttributes(attrs, ofItemAtPath: bundleDir.path)
        try FileManager.default.setAttributes(attrs, ofItemAtPath: entryDir.path)
        return entryDir
    }
}
