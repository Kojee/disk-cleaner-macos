import Foundation

public struct VolumeInfo: Sendable, Equatable {
    public var name: String
    public var mountPath: String
    public var total: Int64
    /// Free right now.
    public var available: Int64
    /// Free once the system has purged what it can (caches, local snapshots).
    public var availableWithPurgeable: Int64

    public var used: Int64 { max(total - available, 0) }

    public static func forPath(_ path: String) -> VolumeInfo? {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeURLKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys), let total = values.volumeTotalCapacity else { return nil }
        let available = Int64(values.volumeAvailableCapacity ?? 0)
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        return VolumeInfo(
            name: values.volumeName ?? path,
            mountPath: values.volume?.path ?? "/",
            total: Int64(total),
            available: available,
            availableWithPurgeable: max(important, available)
        )
    }
}

public struct StageOutcome: Sendable {
    public enum Status: String, Sendable {
        case staged
        case alreadyStaged = "already_staged"
        case covered
        case rejected
    }

    public var path: String
    public var status: Status
    public var message: String?
    public var size: Int64
    public var warnings: [String]
}

public struct TrashOutcome: Sendable {
    public var path: String
    public var size: Int64
    public var succeeded: Bool
    public var error: String?
}

public enum EngineError: Error, LocalizedError {
    case scanInProgress(String)

    public var errorDescription: String? {
        switch self {
        case .scanInProgress(let root): return "A scan of \(root) is already running."
        }
    }
}

/// Everything the app does that is not user interface: scanning, the current index,
/// the deletion queue and the deletion trail. The window and the MCP server both drive it.
public final class DiskEngine: @unchecked Sendable {
    public enum Phase: String, Sendable {
        case idle, scanning, ready, failed
    }

    public struct Status: Sendable {
        public var phase: Phase
        /// The folder being scanned, or the one the current index covers.
        public var rootPath: String?
        public var progress: ScanProgress
        public var error: String?
    }

    public enum Event: Sendable {
        case scanChanged
        case indexMutated
        case stagedChanged(byAgent: Bool)
        case reveal(path: String)
    }

    /// Called on an arbitrary thread.
    public var onEvent: (@Sendable (Event) -> Void)?
    public let queue = DeletionQueue()
    public let auditLog: AuditLog
    public var validator: DeletionValidator
    /// Moves one item to the Trash and returns where it ended up. Replaceable in tests.
    public var trasher: @Sendable (URL) throws -> URL? = { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }

    private let cond = NSCondition()
    private var phase: Phase = .idle
    private var scanner: Scanner?
    private var currentIndex: ScanIndex?
    private var scanningRoot: String?
    private var lastError: String?

    public init(auditLog: AuditLog = AuditLog(), validator: DeletionValidator? = nil) {
        self.auditLog = auditLog
        self.validator = validator ?? .standard(ownPaths: [
            Bundle.main.bundlePath.hasSuffix(".app") ? Bundle.main.bundlePath : "",
            auditLog.url.deletingLastPathComponent().path,
        ].filter { !$0.isEmpty })
    }

    // MARK: - Scanning

    public var index: ScanIndex? {
        cond.lock()
        defer { cond.unlock() }
        return currentIndex
    }

    public func status() -> Status {
        cond.lock()
        defer { cond.unlock() }
        return Status(
            phase: phase,
            rootPath: phase == .scanning ? scanningRoot : currentIndex?.rootPath ?? scanningRoot,
            progress: scanner?.currentProgress() ?? ScanProgress(),
            error: lastError
        )
    }

    /// Starts a scan in the background and returns the resolved folder path.
    @discardableResult
    public func startScan(path: String) throws -> String {
        let newScanner = try Scanner(path: path)
        cond.lock()
        if phase == .scanning {
            let root = scanningRoot ?? ""
            cond.unlock()
            throw EngineError.scanInProgress(root)
        }
        phase = .scanning
        scanner = newScanner
        scanningRoot = newScanner.rootPath
        lastError = nil
        cond.unlock()
        onEvent?(.scanChanged)

        let thread = Thread { [self] in
            let result = Result { try newScanner.run() }
            cond.lock()
            scanner = nil
            switch result {
            case .success(let index):
                currentIndex = index
                phase = .ready
            case .failure(ScanError.cancelled):
                phase = currentIndex == nil ? .idle : .ready
            case .failure(let error):
                lastError = error.localizedDescription
                phase = currentIndex == nil ? .failed : .ready
            }
            cond.broadcast()
            cond.unlock()
            onEvent?(.scanChanged)
        }
        thread.qualityOfService = .userInitiated
        thread.start()
        return newScanner.rootPath
    }

    public func cancelScan() {
        cond.lock()
        let running = scanner
        cond.unlock()
        running?.cancel()
    }

    /// Waits until no scan is running, or until the timeout.
    public func waitForScan(timeout: TimeInterval) -> Status {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock()
        while phase == .scanning {
            if !cond.wait(until: deadline) { break }
        }
        cond.unlock()
        return status()
    }

    /// Drops the current index, returning the app to its start screen.
    public func closeScan() {
        cond.lock()
        guard phase != .scanning else {
            cond.unlock()
            return
        }
        currentIndex = nil
        phase = .idle
        lastError = nil
        cond.unlock()
        onEvent?(.scanChanged)
    }

    // MARK: - Deletion queue

    /// Validates a path and puts it in the deletion queue. Nothing is deleted.
    public func stage(path rawPath: String, reason: String?, source: DeletionSource) -> StageOutcome {
        let index = self.index
        var path = normalizePath(rawPath)
        var node: NodeID?
        if let index, let id = index.lookup(path: path) {
            node = id
            path = index.path(of: id)
        } else if let parent = resolvedPath((path as NSString).deletingLastPathComponent) {
            // Resolve the folder but keep the last component: a symlink is deleted, not its target.
            path = parent == "/" ? "/" + (path as NSString).lastPathComponent : parent + "/" + (path as NSString).lastPathComponent
        }

        let verdict = validator.validate(path, context: DeletionContext(scanRoot: index?.rootPath, source: source))
        if let rejection = verdict.rejection {
            auditLog.append(AuditEntry(event: .rejected, path: path, source: source, reason: reason, detail: rejection))
            return StageOutcome(path: path, status: .rejected, message: rejection, size: 0, warnings: [])
        }

        var size: Int64 = 0
        var isDirectory = false
        if let index, let node {
            let info = index.info(node)
            size = info.allocSize
            isDirectory = info.isDirectory
        } else {
            var st = stat()
            if lstat(path, &st) == 0 {
                isDirectory = (st.st_mode & S_IFMT) == S_IFDIR
                size = isDirectory ? 0 : Int64(st.st_blocks) * 512
            }
        }

        let item = StagedItem(
            path: path, size: size, isDirectory: isDirectory, reason: reason, source: source,
            warnings: verdict.warnings, addedAt: Date()
        )
        switch queue.add(item) {
        case .added(let replaced):
            auditLog.append(AuditEntry(event: .staged, path: path, size: size, source: source, reason: reason))
            onEvent?(.stagedChanged(byAgent: source == .agent))
            let note = replaced.isEmpty ? nil : "Replaces \(replaced.count) item(s) inside it that were already staged."
            return StageOutcome(path: path, status: .staged, message: note, size: size, warnings: verdict.warnings)
        case .alreadyStaged:
            onEvent?(.stagedChanged(byAgent: false))
            return StageOutcome(path: path, status: .alreadyStaged, message: nil, size: size, warnings: verdict.warnings)
        case .coveredBy(let parent):
            return StageOutcome(path: path, status: .covered, message: "Already covered by staged folder \(parent).", size: size, warnings: verdict.warnings)
        }
    }

    /// Takes items back out of the deletion queue. Returns the paths that were actually there.
    @discardableResult
    public func unstage(paths: [String], source: DeletionSource) -> [String] {
        let index = self.index
        let wanted = paths.map { raw -> String in
            let p = normalizePath(raw)
            if let index, let id = index.lookup(path: p) { return index.path(of: id) }
            return p
        }
        let removed = queue.remove(paths: wanted + paths)
        for item in removed {
            auditLog.append(AuditEntry(event: .unstaged, path: item.path, size: item.size, source: source, reason: item.reason))
        }
        if !removed.isEmpty { onEvent?(.stagedChanged(byAgent: false)) }
        return removed.map(\.path)
    }

    // MARK: - Deletion

    /// Moves the given staged items to the Trash. Only the app's own window calls this, after
    /// the user has confirmed; it is deliberately not reachable through the MCP server.
    ///
    /// `paths` is what the user confirmed. An assistant can stage more at any moment, so anything
    /// else in the queue is left there, and so is a path that is no longer staged.
    public func trashStaged(paths: [String]) -> [TrashOutcome] {
        let index = self.index
        let wanted = Set(paths)
        var outcomes: [TrashOutcome] = []

        for item in queue.items where wanted.contains(item.path) {
            let verdict = validator.validate(item.path, context: DeletionContext(scanRoot: index?.rootPath, source: .user))
            if let rejection = verdict.rejection {
                // Vanished since it was staged: nothing left to delete, so just tidy up.
                if !FileManager.default.fileExists(atPath: item.path), (try? FileManager.default.destinationOfSymbolicLink(atPath: item.path)) == nil {
                    queue.remove(paths: [item.path])
                    if let index, let id = index.lookup(path: item.path) { index.markDeleted(id) }
                }
                auditLog.append(AuditEntry(event: .failed, path: item.path, size: item.size, source: item.source, reason: item.reason, detail: rejection))
                outcomes.append(TrashOutcome(path: item.path, size: item.size, succeeded: false, error: rejection))
                continue
            }
            do {
                let node = index?.lookup(path: item.path)
                let destination = try trasher(URL(fileURLWithPath: item.path))
                if let index, let node { index.markDeleted(node) }
                queue.remove(paths: [item.path])
                auditLog.append(AuditEntry(
                    event: .trashed, path: item.path, size: item.size, source: item.source, reason: item.reason,
                    trashPath: destination?.path
                ))
                outcomes.append(TrashOutcome(path: item.path, size: item.size, succeeded: true, error: nil))
            } catch {
                auditLog.append(AuditEntry(
                    event: .failed, path: item.path, size: item.size, source: item.source, reason: item.reason,
                    detail: error.localizedDescription
                ))
                outcomes.append(TrashOutcome(path: item.path, size: item.size, succeeded: false, error: error.localizedDescription))
            }
        }
        onEvent?(.indexMutated)
        onEvent?(.stagedChanged(byAgent: false))
        return outcomes
    }

    public func requestReveal(path: String) {
        onEvent?(.reveal(path: path))
    }
}
