import Foundation

// MARK: - Validation

public enum RuleVerdict: Sendable, Equatable {
    case allow
    case warn(String)
    case reject(String)
}

public struct DeletionContext: Sendable {
    public var scanRoot: String?
    public var source: DeletionSource

    public init(scanRoot: String? = nil, source: DeletionSource = .user) {
        self.scanRoot = scanRoot
        self.source = source
    }
}

/// One check a path has to pass before it can be queued or trashed.
/// Add new checks by appending to `DeletionValidator.rules`.
public protocol DeletionRule: Sendable {
    var name: String { get }
    func check(path: String, context: DeletionContext) -> RuleVerdict
}

public struct ValidationResult: Sendable, Equatable {
    /// Why the path may not be deleted. Nil when it may.
    public var rejection: String?
    public var warnings: [String] = []

    public var isAllowed: Bool { rejection == nil }
}

public struct DeletionValidator: Sendable {
    public var rules: [any DeletionRule]

    public init(rules: [any DeletionRule]) {
        self.rules = rules
    }

    public static func standard(home: String = NSHomeDirectory(), ownPaths: [String] = []) -> DeletionValidator {
        DeletionValidator(rules: [
            ExistingAbsolutePathRule(),
            ProtectedLocationRule(home: home),
            OwnFilesRule(paths: ownPaths),
            CloudSyncRule(home: home),
        ])
    }

    public func validate(_ path: String, context: DeletionContext = DeletionContext()) -> ValidationResult {
        var result = ValidationResult()
        for rule in rules {
            switch rule.check(path: path, context: context) {
            case .allow: continue
            case .warn(let message): result.warnings.append(message)
            case .reject(let message):
                result.rejection = message
                return result
            }
        }
        return result
    }
}

public struct ExistingAbsolutePathRule: DeletionRule {
    public let name = "existing-absolute-path"
    public init() {}

    public func check(path: String, context: DeletionContext) -> RuleVerdict {
        guard path.hasPrefix("/") else { return .reject("Not an absolute path.") }
        var st = stat()
        guard lstat(path, &st) == 0 else { return .reject("Does not exist.") }
        return .allow
    }
}

/// Refuses the folders macOS and the user account are built on. Their contents can
/// still be deleted item by item; only the containers themselves are off limits.
public struct ProtectedLocationRule: DeletionRule {
    public let name = "protected-location"
    private let exact: Set<String>
    private let subtrees: [String]

    public init(home: String) {
        var exact: Set<String> = [
            "/", "/Applications", "/Library", "/System", "/Users", "/Users/Shared", "/Volumes", "/cores",
            "/bin", "/sbin", "/usr", "/usr/local", "/opt", "/opt/homebrew",
            "/private", "/private/etc", "/private/var", "/private/tmp", "/etc", "/var", "/tmp",
            home,
        ]
        for sub in [
            "Applications", "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public", ".Trash",
            "Library", "Library/Application Support", "Library/Caches", "Library/Preferences", "Library/Containers",
            "Library/Group Containers", "Library/Mobile Documents", "Library/CloudStorage", "Library/Keychains",
            "Library/Mail", "Library/Messages", ".ssh",
        ] {
            exact.insert(home + "/" + sub)
        }
        self.exact = exact
        self.subtrees = [
            "/System/", "/bin/", "/sbin/", "/usr/bin/", "/usr/lib/", "/usr/libexec/", "/usr/sbin/", "/usr/share/",
            "/private/etc/", "/private/var/db/", "/Library/Apple/",
            home + "/Library/Keychains/", home + "/.ssh/",
        ]
    }

    public func check(path: String, context: DeletionContext) -> RuleVerdict {
        if exact.contains(path) {
            return .reject("Protected folder. Its contents can be deleted individually, the folder itself cannot.")
        }
        for prefix in subtrees where path.hasPrefix(prefix) {
            return .reject("Inside \(String(prefix.dropLast())), which is protected.")
        }
        let parts = path.split(separator: "/")
        if parts.count == 2, parts[0] == "Users" || parts[0] == "Volumes" {
            return .reject(parts[0] == "Users" ? "A user's home folder cannot be deleted." : "A whole volume cannot be deleted.")
        }
        if let root = context.scanRoot, path == root {
            return .reject("This is the folder being scanned.")
        }
        return .allow
    }
}

/// Keeps the app from deleting itself or its own deletion log.
public struct OwnFilesRule: DeletionRule {
    public let name = "own-files"
    private let paths: [String]

    public init(paths: [String]) {
        self.paths = paths
    }

    public func check(path: String, context: DeletionContext) -> RuleVerdict {
        for own in paths where path == own || path.hasPrefix(own + "/") || own.hasPrefix(path + "/") {
            return .reject("Belongs to DiskCleaner itself.")
        }
        return .allow
    }
}

/// Deleting inside a synced folder deletes the item on every device, so say so.
public struct CloudSyncRule: DeletionRule {
    public let name = "cloud-sync"
    private let prefixes: [String]

    public init(home: String) {
        prefixes = [home + "/Library/Mobile Documents/", home + "/Library/CloudStorage/"]
    }

    public func check(path: String, context: DeletionContext) -> RuleVerdict {
        for prefix in prefixes where path.hasPrefix(prefix) {
            return .warn("Synced with a cloud service: deleting it here also removes it from the cloud and from other devices.")
        }
        return .allow
    }
}

// MARK: - Deletion queue

public enum DeletionSource: String, Codable, Sendable {
    case user
    case agent
}

/// Something waiting in the deletion queue for the user to confirm.
public struct StagedItem: Codable, Identifiable, Sendable, Hashable {
    public var path: String
    public var size: Int64
    public var isDirectory: Bool
    public var reason: String?
    public var source: DeletionSource
    public var warnings: [String]
    public var addedAt: Date

    public var id: String { path }
}

public final class DeletionQueue: @unchecked Sendable {
    public enum AddResult: Equatable, Sendable {
        case added(replaced: [String])
        case alreadyStaged
        case coveredBy(String)
    }

    private let lock = NSLock()
    private var list: [StagedItem] = []

    public init() {}

    public var items: [StagedItem] {
        lock.lock()
        defer { lock.unlock() }
        return list
    }

    public var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }

    public func add(_ item: StagedItem) -> AddResult {
        lock.lock()
        defer { lock.unlock() }
        if let i = list.firstIndex(where: { $0.path == item.path }) {
            if let reason = item.reason, !reason.isEmpty { list[i].reason = reason }
            return .alreadyStaged
        }
        if let parent = list.first(where: { item.path.hasPrefix($0.path + "/") }) {
            return .coveredBy(parent.path)
        }
        let inside = list.filter { $0.path.hasPrefix(item.path + "/") }.map(\.path)
        list.removeAll { inside.contains($0.path) }
        list.append(item)
        return .added(replaced: inside)
    }

    @discardableResult
    public func remove(paths: [String]) -> [StagedItem] {
        lock.lock()
        defer { lock.unlock() }
        let wanted = Set(paths)
        let removed = list.filter { wanted.contains($0.path) }
        list.removeAll { wanted.contains($0.path) }
        return removed
    }

    @discardableResult
    public func removeAll() -> [StagedItem] {
        lock.lock()
        defer { lock.unlock() }
        let removed = list
        list.removeAll()
        return removed
    }
}

// MARK: - Audit trail

/// One line of the deletion log.
public struct AuditEntry: Codable, Sendable, Identifiable {
    public enum Event: String, Codable, Sendable {
        /// Added to the deletion queue.
        case staged
        /// Refused by a validation rule.
        case rejected
        /// Taken out of the deletion queue without deleting.
        case unstaged
        /// Moved to the Trash.
        case trashed
        /// The move to the Trash failed.
        case failed
    }

    public var id = UUID()
    public var time: Date
    public var event: Event
    public var path: String
    public var size: Int64?
    public var source: DeletionSource
    public var reason: String?
    public var detail: String?
    public var trashPath: String?

    enum CodingKeys: String, CodingKey {
        case time, event, path, size, source, reason, detail
        case trashPath = "trash_path"
    }

    public init(
        time: Date = Date(), event: Event, path: String, size: Int64? = nil, source: DeletionSource,
        reason: String? = nil, detail: String? = nil, trashPath: String? = nil
    ) {
        self.time = time
        self.event = event
        self.path = path
        self.size = size
        self.source = source
        self.reason = reason
        self.detail = detail
        self.trashPath = trashPath
    }
}

/// Append-only JSON Lines file recording everything that was proposed, refused or deleted.
public final class AuditLog: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("DiskCleaner/deletion-log.jsonl")
    }

    public init(url: URL = AuditLog.defaultURL) {
        self.url = url
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    public func append(_ entry: AuditEntry) {
        lock.lock()
        defer { lock.unlock() }
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A)
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    /// The latest entries, newest first.
    public func recent(limit: Int = 50) -> [AuditEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 1_048_576
        let start = size > window ? size - window : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return [] }
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        var out: [AuditEntry] = []
        for line in lines.reversed() {
            if out.count >= limit { break }
            if let entry = try? decoder.decode(AuditEntry.self, from: Data(line)) { out.append(entry) }
        }
        return out
    }
}
