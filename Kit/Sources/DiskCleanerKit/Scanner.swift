import Darwin
import Foundation

public struct ScanProgress: Sendable, Equatable {
    public var files = 0
    public var directories = 0
    public var bytes: Int64 = 0
    public var unreadable = 0
    public var currentPath = ""

    public init() {}
}

public enum ScanError: Error, LocalizedError {
    case notFound(String)
    case notADirectory(String)
    case cannotOpen(String, Int32)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notFound(let p): return "\(p) does not exist."
        case .notADirectory(let p): return "\(p) is not a folder."
        case .cannotOpen(let p, let code): return "Cannot read \(p): \(String(cString: strerror(code)))."
        case .cancelled: return "The scan was cancelled."
        }
    }
}

/// Up to 16 bytes of a lowercased file extension, packed so it hashes cheaply.
struct ExtKey: Hashable {
    var a: UInt64 = 0
    var b: UInt64 = 0

    /// The extension of a file name, or nil when it has none worth grouping by.
    static func from(_ name: UnsafePointer<UInt8>, length: Int) -> ExtKey? {
        var i = length - 1
        // A leading dot marks a hidden file, not an extension.
        while i >= 1, length - 1 - i <= 16 {
            let c = name[i]
            if c == UInt8(ascii: ".") {
                let n = length - 1 - i
                guard n >= 1 else { return nil }
                var key = ExtKey()
                for j in 0 ..< n {
                    var ch = name[i + 1 + j]
                    if ch >= 65, ch <= 90 { ch += 32 }
                    if j < 8 {
                        key.a |= UInt64(ch) << UInt64(8 * j)
                    } else {
                        key.b |= UInt64(ch) << UInt64(8 * (j - 8))
                    }
                }
                return key
            }
            let isAlnum = (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
            guard isAlnum || c == UInt8(ascii: "_") || c == UInt8(ascii: "-") || c == UInt8(ascii: "+") else { return nil }
            i -= 1
        }
        return nil
    }

    var string: String {
        var bytes: [UInt8] = []
        for j in 0 ..< 16 {
            let ch = UInt8(truncatingIfNeeded: (j < 8 ? a >> UInt64(8 * j) : b >> UInt64(8 * (j - 8))))
            if ch == 0 { break }
            bytes.append(ch)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Walks a folder tree with `getattrlistbulk`, several folders at a time,
/// and produces a `ScanIndex`. It never follows symlinks, never leaves the
/// starting volume, and never downloads cloud-only files.
public final class Scanner: @unchecked Sendable {
    private struct DirTask {
        let node: NodeID
        let path: String
    }

    private struct FileKey: Hashable {
        let dev: Int32
        let ino: UInt64
    }

    private struct DirResult {
        var nodes: [Node] = []
        var names: [UInt8] = []
        var subdirs: [(index: Int, path: String)] = []
        var links: [(index: Int, key: FileKey)] = []
        var files = 0
        var bytes: Int64 = 0
        var unreadable = false
        var skipped = false
    }

    public let rootPath: String

    private let cond = NSCondition()
    private var nodes = ContiguousArray<Node>()
    private var names = ContiguousArray<UInt8>()
    private var extTable: [ExtKey: UInt16] = [:]
    private var extensions: [String] = [""]
    private var stack: [DirTask] = []
    private var active = 0
    private var cancelled = false
    private var progress = ScanProgress()
    private var seenLinks = Set<FileKey>()
    private var seenDirectories = Set<FileKey>()
    private var skippedCount = 0
    private var rootError: Int32 = 0
    private let allowedDevices: Set<Int32>
    private let excludedPaths: Set<String>

    public init(path: String) throws {
        let expanded = normalizePath(path)
        guard let real = resolvedPath(expanded) else { throw ScanError.notFound(expanded) }
        var st = stat()
        guard stat(real, &st) == 0 else { throw ScanError.cannotOpen(real, errno) }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw ScanError.notADirectory(real) }
        rootPath = real

        var devices: Set<Int32> = [st.st_dev]
        var excluded: Set<String> = []
        if real == "/" {
            // The startup disk is two volumes: a sealed system volume at "/" and the data
            // volume, whose folders (/Users, /Applications, ...) appear under "/" as firmlinks.
            // Follow those, and skip the data volume's own mount point so nothing counts twice.
            var data = stat()
            if stat("/System/Volumes/Data", &data) == 0 { devices.insert(data.st_dev) }
            excluded.insert("/System/Volumes/Data")
        }
        allowedDevices = devices
        excludedPaths = excluded
    }

    public func cancel() {
        cond.lock()
        cancelled = true
        cond.broadcast()
        cond.unlock()
    }

    public func currentProgress() -> ScanProgress {
        cond.lock()
        defer { cond.unlock() }
        return progress
    }

    /// Blocks until the whole tree has been read.
    public func run() throws -> ScanIndex {
        let started = Date()
        var rootNode = Node()
        rootNode.flags = NodeFlags.directory.rawValue
        nodes.append(rootNode)
        stack.append(DirTask(node: 0, path: rootPath))

        let workers = min(max(ProcessInfo.processInfo.activeProcessorCount, 2), 8)
        let group = DispatchGroup()
        for _ in 0 ..< workers {
            group.enter()
            let thread = Thread { [self] in
                workerLoop()
                group.leave()
            }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        group.wait()

        if cancelled { throw ScanError.cancelled }
        if rootError != 0 { throw ScanError.cannotOpen(rootPath, rootError) }

        return ScanIndex(
            rootPath: rootPath,
            nodes: nodes,
            names: names,
            extensions: extensions,
            scanDate: started,
            duration: Date().timeIntervalSince(started),
            unreadableCount: progress.unreadable,
            skippedCount: skippedCount
        )
    }

    // MARK: - Workers

    private func workerLoop() {
        // Listing a cloud-only folder would otherwise make the system download it.
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)

        let bufferSize = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var extCache: [ExtKey: UInt16] = [:]

        while true {
            cond.lock()
            while stack.isEmpty, active > 0, !cancelled { cond.wait() }
            if cancelled || stack.isEmpty {
                cond.broadcast()
                cond.unlock()
                return
            }
            let task = stack.removeLast()
            active += 1
            cond.unlock()

            let result = readDirectory(task, buffer: buffer, bufferSize: bufferSize, extCache: &extCache)

            cond.lock()
            commit(task, result)
            active -= 1
            if !result.subdirs.isEmpty || active == 0 { cond.broadcast() }
            cond.unlock()
        }
    }

    /// Caller holds `cond`.
    private func commit(_ task: DirTask, _ result: DirResult) {
        if result.unreadable {
            nodes[Int(task.node)].flags |= NodeFlags.unreadable.rawValue
            progress.unreadable += 1
            if task.node == 0, rootError == 0 { rootError = EACCES }
            return
        }
        if result.skipped {
            nodes[Int(task.node)].flags |= NodeFlags.skipped.rawValue
            skippedCount += 1
            return
        }
        guard !result.nodes.isEmpty else {
            progress.directories += 1
            return
        }
        guard nodes.count + result.nodes.count < Int(UInt32.max), names.count + result.names.count < Int(UInt32.max) else {
            // More than four billion entries or 4 GB of names: stop adding rather than corrupt the index.
            nodes[Int(task.node)].flags |= NodeFlags.skipped.rawValue
            skippedCount += 1
            return
        }

        let base = nodes.count
        let nameBase = UInt32(names.count)
        names.append(contentsOf: result.names)
        nodes.reserveCapacity(base + result.nodes.count)
        for var n in result.nodes {
            n.nameOffset += nameBase
            n.parent = task.node
            nodes.append(n)
        }
        var bytes = result.bytes
        for (i, key) in result.links where !seenLinks.insert(key).inserted {
            bytes -= nodes[base + i].allocSize
            nodes[base + i].allocSize = 0
            nodes[base + i].logicalSize = 0
            nodes[base + i].flags |= NodeFlags.hardLinkDuplicate.rawValue
        }
        nodes[Int(task.node)].firstChild = UInt32(base)
        nodes[Int(task.node)].childCount = UInt32(result.nodes.count)

        progress.files += result.files
        progress.directories += 1
        progress.bytes += bytes
        progress.currentPath = task.path

        for sub in result.subdirs {
            stack.append(DirTask(node: UInt32(base + sub.index), path: sub.path))
        }
    }

    private func internExtension(_ key: ExtKey, cache: inout [ExtKey: UInt16]) -> UInt16 {
        if let id = cache[key] { return id }
        cond.lock()
        var id = extTable[key] ?? 0
        if id == 0, extensions.count < Int(UInt16.max) {
            id = UInt16(extensions.count)
            extensions.append(key.string)
            extTable[key] = id
        }
        cond.unlock()
        cache[key] = id
        return id
    }

    private static let commonAttrs: UInt32 =
        UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_ERROR) | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_CRTIME) | UInt32(ATTR_CMN_MODTIME) | UInt32(ATTR_CMN_ACCTIME) | UInt32(ATTR_CMN_FLAGS)
            | UInt32(ATTR_CMN_FILEID)
    private static let fileAttrs: UInt32 =
        UInt32(ATTR_FILE_LINKCOUNT) | UInt32(ATTR_FILE_TOTALSIZE) | UInt32(ATTR_FILE_ALLOCSIZE)

    private func readDirectory(
        _ task: DirTask,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        extCache: inout [ExtKey: UInt16]
    ) -> DirResult {
        var result = DirResult()

        let fd = open(task.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            result.unreadable = true
            return result
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            result.unreadable = true
            return result
        }
        // A different device means another volume is mounted here.
        guard allowedDevices.contains(st.st_dev) else {
            result.skipped = true
            return result
        }
        let device = st.st_dev
        // Never read the same folder twice, whatever route leads to it.
        cond.lock()
        let firstVisit = seenDirectories.insert(FileKey(dev: device, ino: UInt64(st.st_ino))).inserted
        cond.unlock()
        guard firstVisit else {
            result.skipped = true
            return result
        }

        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = Self.commonAttrs
        request.fileattr = Self.fileAttrs

        let prefix = task.path == "/" ? "/" : task.path + "/"
        var first = true

        while true {
            let count = getattrlistbulk(fd, &request, buffer, bufferSize, 0)
            if count < 0 {
                if errno == EINTR { continue }
                if first { result.unreadable = true }
                break
            }
            if count == 0 { break }
            first = false

            var entry = UnsafeRawPointer(buffer)
            for _ in 0 ..< count {
                let entryLength = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += entryLength }
                var field = entry + 4
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size

                var entryError: UInt32 = 0
                if returned.commonattr & UInt32(ATTR_CMN_ERROR) != 0 {
                    entryError = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }

                var namePtr: UnsafePointer<UInt8>?
                var nameLength = 0
                if returned.commonattr & UInt32(ATTR_CMN_NAME) != 0 {
                    let ref = field.loadUnaligned(as: attrreference_t.self)
                    namePtr = (field + Int(ref.attr_dataoffset)).assumingMemoryBound(to: UInt8.self)
                    nameLength = max(Int(ref.attr_length) - 1, 0)
                    field += MemoryLayout<attrreference_t>.size
                }
                var objType: UInt32 = 0
                if returned.commonattr & UInt32(ATTR_CMN_OBJTYPE) != 0 {
                    objType = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                func readTime() -> UInt32 {
                    let seconds = field.loadUnaligned(as: Int.self)
                    field += MemoryLayout<timespec>.size
                    return seconds <= 0 ? 0 : UInt32(min(seconds, Int(UInt32.max)))
                }
                var created: UInt32 = 0, modified: UInt32 = 0, accessed: UInt32 = 0
                if returned.commonattr & UInt32(ATTR_CMN_CRTIME) != 0 { created = readTime() }
                if returned.commonattr & UInt32(ATTR_CMN_MODTIME) != 0 { modified = readTime() }
                if returned.commonattr & UInt32(ATTR_CMN_ACCTIME) != 0 { accessed = readTime() }
                var bsdFlags: UInt32 = 0
                if returned.commonattr & UInt32(ATTR_CMN_FLAGS) != 0 {
                    bsdFlags = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var fileID: UInt64 = 0
                if returned.commonattr & UInt32(ATTR_CMN_FILEID) != 0 {
                    fileID = field.loadUnaligned(as: UInt64.self)
                    field += 8
                }
                var linkCount: UInt32 = 1
                var totalSize: Int64 = 0, allocSize: Int64 = 0
                if returned.fileattr & UInt32(ATTR_FILE_LINKCOUNT) != 0 {
                    linkCount = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                if returned.fileattr & UInt32(ATTR_FILE_TOTALSIZE) != 0 {
                    totalSize = field.loadUnaligned(as: Int64.self)
                    field += 8
                }
                if returned.fileattr & UInt32(ATTR_FILE_ALLOCSIZE) != 0 {
                    allocSize = field.loadUnaligned(as: Int64.self)
                    field += 8
                }

                guard let name = namePtr, nameLength > 0, nameLength <= Int(UInt16.max) else { continue }

                var node = Node()
                node.nameOffset = UInt32(result.names.count)
                node.nameLength = UInt16(nameLength)
                node.created = created
                node.modified = modified
                node.accessed = accessed
                result.names.append(contentsOf: UnsafeBufferPointer(start: name, count: nameLength))
                if let key = ExtKey.from(name, length: nameLength) {
                    node.ext = internExtension(key, cache: &extCache)
                }

                let index = result.nodes.count
                if entryError != 0 {
                    node.flags = NodeFlags.unreadable.rawValue
                } else if objType == VDIR.rawValue {
                    node.flags = NodeFlags.directory.rawValue
                    let childPath = prefix + String(decoding: UnsafeBufferPointer(start: name, count: nameLength), as: UTF8.self)
                    if bsdFlags & UInt32(SF_DATALESS) != 0 || excludedPaths.contains(childPath) {
                        node.flags |= NodeFlags.skipped.rawValue
                    } else {
                        result.subdirs.append((index, childPath))
                    }
                } else {
                    if objType == VLNK.rawValue { node.flags = NodeFlags.symlink.rawValue }
                    node.allocSize = max(allocSize, 0)
                    node.logicalSize = max(totalSize, 0)
                    result.files += 1
                    result.bytes += node.allocSize
                    if linkCount > 1 {
                        result.links.append((index, FileKey(dev: device, ino: fileID)))
                    }
                }
                result.nodes.append(node)
            }
        }
        return result
    }
}
