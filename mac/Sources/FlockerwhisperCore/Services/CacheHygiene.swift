import Foundation
import OSLog

/// Keeps Flockerwhisper's CoreML E5RT compilation cache (`~/Library/Caches/<bundle-id>/com.apple.e5rt.e5bundlecache`)
/// and shared `URLCache` bounded across app rebuilds, updates, and macOS upgrades.
///
/// Safety: Flockerwhisper runs unsandboxed on macOS, so `~/Library/Caches/com.apple.e5rt.e5bundlecache` is shared
/// with other processes. This manager strictly scopes cleanup to `~/Library/Caches/<bundle-id>/com.apple.e5rt.e5bundlecache`
/// and never touches sibling cache directories.
public final class CacheHygiene: @unchecked Sendable {
    public static let shared = CacheHygiene()

    public static let e5CacheDirName = "com.apple.e5rt.e5bundlecache"
    public static let trashPrefix = ".e5bundlecache-trash-"
    public static let defaultFingerprintKey = "Flockerwhisper.cacheHygiene.buildFingerprint"

    /// 1.5 GB comfortably holds two warm WhisperKit CoreML pipelines (e.g. Large v3 Turbo + Base/Tiny)
    /// while preventing multi-gigabyte accumulation over repeated rebuilds or model switches.
    public static let defaultMaxCoreMLCacheBytes: Int64 = 1_500 * 1024 * 1024
    public static let defaultMaxCoreMLEntryAge: TimeInterval = 30 * 24 * 60 * 60

    private static let urlCacheMemoryBytes = 20 * 1024 * 1024
    private static let urlCacheDiskBytes = 50 * 1024 * 1024
    private static let logger = Logger(subsystem: "com.flockerwhisper.app", category: "CacheHygiene")

    private let fileManager: FileManager
    private let userDefaults: UserDefaults
    private let fingerprintKey: String
    private let cachesBaseURLProvider: @Sendable () -> URL?
    private let bundleIdentifierProvider: @Sendable () -> String?
    private let fingerprintProvider: @Sendable () -> String
    private let osVersionStringProvider: @Sendable () -> String
    private let nowProvider: @Sendable () -> Date
    private let maxCoreMLCacheBytes: Int64
    private let maxCoreMLEntryAge: TimeInterval
    private let configureSharedURLCache: Bool

    private let lock = NSLock()
    private var prepared = false
    private var coreMLHygieneTask: Task<Void, Never>?
    private var backgroundCleanupTask: Task<Void, Never>?

    public init(
        fileManager: FileManager = .default,
        userDefaults: UserDefaults = .standard,
        fingerprintKey: String = CacheHygiene.defaultFingerprintKey,
        cachesBaseURL: URL? = nil,
        bundleIdentifier: String? = nil,
        fingerprintProvider: (@Sendable () -> String)? = nil,
        osVersionStringProvider: (@Sendable () -> String)? = nil,
        nowProvider: (@Sendable () -> Date)? = nil,
        maxCoreMLCacheBytes: Int64 = CacheHygiene.defaultMaxCoreMLCacheBytes,
        maxCoreMLEntryAge: TimeInterval = CacheHygiene.defaultMaxCoreMLEntryAge,
        configureSharedURLCache: Bool = true
    ) {
        self.fileManager = fileManager
        self.userDefaults = userDefaults
        self.fingerprintKey = fingerprintKey
        self.cachesBaseURLProvider = {
            if let cachesBaseURL { return cachesBaseURL }
            return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        }
        self.bundleIdentifierProvider = {
            if let bundleIdentifier { return bundleIdentifier }
            return Bundle.main.bundleIdentifier
        }
        self.fingerprintProvider = fingerprintProvider ?? { CacheHygiene.currentBuildFingerprint() }
        self.osVersionStringProvider = osVersionStringProvider ?? { ProcessInfo.processInfo.operatingSystemVersionString }
        self.nowProvider = nowProvider ?? { Date() }
        self.maxCoreMLCacheBytes = maxCoreMLCacheBytes
        self.maxCoreMLEntryAge = maxCoreMLEntryAge
        self.configureSharedURLCache = configureSharedURLCache
    }

    /// Run synchronously at app launch before WhisperEngine starts preloading models. Idempotent.
    public func prepareAtLaunch() {
        lock.lock()
        if prepared {
            lock.unlock()
            return
        }
        prepared = true
        lock.unlock()

        if configureSharedURLCache {
            URLCache.shared = URLCache(
                memoryCapacity: Self.urlCacheMemoryBytes,
                diskCapacity: Self.urlCacheDiskBytes
            )
        }

        let currentFingerprint = fingerprintProvider()
        let previousFingerprint = userDefaults.string(forKey: fingerprintKey)
        let buildChanged = previousFingerprint != currentFingerprint

        let cacheDir = bundleCoreMLCacheDirectory()
        var stagedTrash: [URL] = []

        if buildChanged {
            if let cacheDir, let staged = stageForDeletion(cacheDir) {
                stagedTrash.append(staged)
            }
            userDefaults.set(currentFingerprint, forKey: fingerprintKey)
            if configureSharedURLCache {
                URLCache.shared.removeAllCachedResponses()
            }
            if !stagedTrash.isEmpty {
                Self.logger.info("Build fingerprint changed; rotated CoreML E5RT cache before model load.")
            }
        }

        let currentOSBuild = Self.extractOSBuild(from: osVersionStringProvider())
        let now = nowProvider()
        let maxBytes = maxCoreMLCacheBytes
        let maxAge = maxCoreMLEntryAge
        let fm = fileManager

        let coreMLTask = Task.detached(priority: .utility) { [cacheDir, buildChanged, currentOSBuild, now, maxBytes, maxAge, fm] in
            guard !buildChanged, let cacheDir else { return }
            Self.pruneCoreMLCacheDirectory(
                cacheDir,
                currentOSBuild: currentOSBuild,
                maxBytes: maxBytes,
                maxEntryAge: maxAge,
                now: now,
                fileManager: fm
            )
        }

        let parentDir = cacheDir?.deletingLastPathComponent()
        let bgTask = Task.detached(priority: .utility) { [stagedTrash, parentDir, fm] in
            for url in stagedTrash {
                try? fm.removeItem(at: url)
            }
            if let parentDir {
                Self.deleteLeftoverTrash(in: parentDir, fileManager: fm)
            }
        }

        lock.lock()
        coreMLHygieneTask = coreMLTask
        backgroundCleanupTask = bgTask
        lock.unlock()
    }

    /// Awaits completion of CoreML cache pruning before WhisperKit loads `.mlmodelc` files.
    public func waitForCoreMLHygiene() async {
        prepareAtLaunch()
        let task: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            return coreMLHygieneTask
        }()
        await task?.value
    }

    /// Awaits asynchronous deletion of staged trash directories (useful in tests).
    public func waitForBackgroundCleanup() async {
        let task: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            return backgroundCleanupTask
        }()
        await task?.value
    }

    /// Returns `<caches>/<bundle-id>/com.apple.e5rt.e5bundlecache`, or `nil` if bundle ID is empty.
    public func bundleCoreMLCacheDirectory() -> URL? {
        guard let bundleId = bundleIdentifierProvider(), !bundleId.isEmpty,
              let caches = cachesBaseURLProvider() else {
            return nil
        }
        return caches
            .appendingPathComponent(bundleId, isDirectory: true)
            .appendingPathComponent(Self.e5CacheDirName, isDirectory: true)
    }

    // MARK: - Build Fingerprint

    public static func currentBuildFingerprint(
        bundle: Bundle = .main,
        processInfo: ProcessInfo = .processInfo,
        fileManager: FileManager = .default
    ) -> String {
        let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let buildVersion = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        let execStamp: String = {
            guard let exeURL = bundle.executableURL,
                  let attrs = try? fileManager.attributesOfItem(atPath: exeURL.path) else {
                return "no-exe"
            }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            return "\(size):\(mtime)"
        }()
        return [bundle.bundlePath, shortVersion, buildVersion, execStamp, processInfo.operatingSystemVersionString]
            .joined(separator: "|")
    }

    public static func extractOSBuild(from versionString: String) -> String? {
        guard let buildRange = versionString.range(of: "Build ") else { return nil }
        let suffix = versionString[buildRange.upperBound...]
        let token = suffix.prefix { $0.isLetter || $0.isNumber }
        return token.isEmpty ? nil : String(token)
    }

    // MARK: - CoreML Cache Rotation & Bounded Pruning

    private func stageForDeletion(_ dir: URL) -> URL? {
        guard fileManager.fileExists(atPath: dir.path) else { return nil }
        let trash = dir.deletingLastPathComponent()
            .appendingPathComponent(Self.trashPrefix + UUID().uuidString, isDirectory: true)
        do {
            try fileManager.moveItem(at: dir, to: trash)
            return trash
        } catch {
            try? fileManager.removeItem(at: dir)
            return nil
        }
    }

    private static func deleteLeftoverTrash(in parentDir: URL, fileManager fm: FileManager) {
        guard let items = try? fm.contentsOfDirectory(at: parentDir, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent.hasPrefix(trashPrefix) {
            try? fm.removeItem(at: item)
        }
    }

    public static func pruneCoreMLCacheDirectory(
        _ cacheRoot: URL,
        currentOSBuild: String?,
        maxBytes: Int64,
        maxEntryAge: TimeInterval,
        now: Date = Date(),
        fileManager fm: FileManager = .default
    ) {
        guard fm.fileExists(atPath: cacheRoot.path) else { return }
        guard let topEntries = try? fm.contentsOfDirectory(
            at: cacheRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .contentAccessDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var osBuildBuckets: [URL] = []
        var directLeafEntries: [URL] = []

        for entry in topEntries {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDir && isOSBuildBucketName(entry.lastPathComponent) {
                osBuildBuckets.append(entry)
            } else {
                directLeafEntries.append(entry)
            }
        }

        var leafEntries = directLeafEntries
        if !osBuildBuckets.isEmpty {
            let activeBucket: URL?
            if let currentOSBuild,
               let matching = osBuildBuckets.first(where: { $0.lastPathComponent == currentOSBuild }) {
                activeBucket = matching
            } else {
                activeBucket = osBuildBuckets.max {
                    lastTouchedDate(of: $0, fileManager: fm) < lastTouchedDate(of: $1, fileManager: fm)
                }
            }

            for bucket in osBuildBuckets where bucket != activeBucket {
                try? fm.removeItem(at: bucket)
            }

            if let activeBucket,
               let children = try? fm.contentsOfDirectory(
                at: activeBucket,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .contentAccessDateKey],
                options: [.skipsHiddenFiles]
               ) {
                leafEntries.append(contentsOf: children)
            }
        }

        guard !leafEntries.isEmpty else { return }

        struct EntryStat {
            let url: URL
            let bytes: Int64
            let lastTouched: Date
        }

        let cutoff = now.addingTimeInterval(-maxEntryAge)
        var kept: [EntryStat] = []
        var totalBytes: Int64 = 0

        for url in leafEntries {
            let touched = lastTouchedDate(of: url, fileManager: fm)
            if touched < cutoff {
                try? fm.removeItem(at: url)
                continue
            }
            let size = recursiveByteSize(of: url, fileManager: fm)
            kept.append(EntryStat(url: url, bytes: size, lastTouched: touched))
            totalBytes += size
        }

        if totalBytes > maxBytes {
            kept.sort { $0.lastTouched < $1.lastTouched }
            for entry in kept where totalBytes > maxBytes {
                try? fm.removeItem(at: entry.url)
                totalBytes -= entry.bytes
            }
        }
    }

    private static func isOSBuildBucketName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count < 24, !name.contains(".") else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    private static func lastTouchedDate(of url: URL, fileManager fm: FileManager) -> Date {
        var latest = dateFromResourceValues(url) ?? .distantPast
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
           let children = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.contentModificationDateKey, .contentAccessDateKey],
            options: [.skipsHiddenFiles]
           ) {
            for child in children {
                if let d = dateFromResourceValues(child), d > latest {
                    latest = d
                }
            }
        }
        return latest
    }

    private static func dateFromResourceValues(_ url: URL) -> Date? {
        let v = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        return v?.contentModificationDate
    }

    private static func recursiveByteSize(of url: URL, fileManager fm: FileManager) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            return Int64(v?.fileSize ?? v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? 0)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let v = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]),
                  v.isRegularFile == true else { continue }
            total += Int64(v.fileSize ?? v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
        }
        return total
    }
}
