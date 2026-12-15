import Foundation

public typealias NodeID = UInt32

public struct NodeFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let directory = NodeFlags(rawValue: 1 << 0)
    public static let symlink = NodeFlags(rawValue: 1 << 1)
    /// Could not be read, usually for lack of permission.
    public static let unreadable = NodeFlags(rawValue: 1 << 2)
    /// Deliberately not descended into: another volume, or a cloud-only folder.
    public static let skipped = NodeFlags(rawValue: 1 << 3)
    /// Moved to the Trash after the scan.
    public static let deleted = NodeFlags(rawValue: 1 << 4)
    /// Another name for a file that was already counted.
    public static let hardLinkDuplicate = NodeFlags(rawValue: 1 << 5)
}

/// One file or folder. Stored flat, 56 bytes each, so that millions fit in memory.
/// A folder's children are a contiguous block and always have higher indices than the folder.
struct Node {
    var allocSize: Int64 = 0
    var logicalSize: Int64 = 0
    var created: UInt32 = 0
    var modified: UInt32 = 0
    var accessed: UInt32 = 0
    var parent: UInt32 = 0
    var firstChild: UInt32 = 0
    var childCount: UInt32 = 0
    var nameOffset: UInt32 = 0
    var fileCount: UInt32 = 0
    var nameLength: UInt16 = 0
    var ext: UInt16 = 0
    var flags: UInt8 = 0

    var isDirectory: Bool { flags & NodeFlags.directory.rawValue != 0 }
    var isDeleted: Bool { flags & NodeFlags.deleted.rawValue != 0 }
}

public struct NodeInfo: Identifiable, Sendable, Hashable {
    public let id: NodeID
    public let name: String
    /// Space taken on disk. For folders, the total of everything inside.
    public let allocSize: Int64
    public let logicalSize: Int64
    public let created: Date?
    public let modified: Date?
    public let accessed: Date?
    public let flags: NodeFlags
    /// Files contained, at any depth. 0 for files.
    public let fileCount: Int
    public let childCount: Int
    /// Lowercased, without the dot. Empty when there is none.
    public let ext: String

    public var isDirectory: Bool { flags.contains(.directory) }
}

public enum SortKey: String, Sendable, CaseIterable {
    case size, name, created, modified, accessed
}

public struct SunburstSegment: Sendable, Hashable {
    /// The file or folder drawn. For an aggregate, the folder whose small items it sums.
    public let node: NodeID
    /// 1 for the innermost ring.
    public let depth: Int
    /// Position as fractions of the full circle, 0 ..< 1.
    public let start: Double
    public let end: Double
    public let isDirectory: Bool
    /// True for the "small items" slice that sums items too small to draw.
    public let isAggregate: Bool
    public let size: Int64
    public let itemCount: Int
}

public final class ScanIndex: @unchecked Sendable {
    public let rootPath: String
    public let scanDate: Date
    public let duration: TimeInterval
    /// Folders that could not be opened.
    public let unreadableCount: Int
    /// Folders left out on purpose (other volumes, cloud-only folders).
    public let skippedCount: Int

    var nodes: ContiguousArray<Node>
    let names: ContiguousArray<UInt8>
    let extensions: [String]
    let extensionIDs: [String: UInt16]
    let lock = RWLock()
    private var _revision = 0

    init(
        rootPath: String,
        nodes: ContiguousArray<Node>,
        names: ContiguousArray<UInt8>,
        extensions: [String],
        scanDate: Date,
        duration: TimeInterval,
        unreadableCount: Int,
        skippedCount: Int
    ) {
        self.rootPath = rootPath
        self.nodes = nodes
        self.names = names
        self.extensions = extensions
        var ids: [String: UInt16] = [:]
        for (i, e) in extensions.enumerated() where i > 0 { ids[e] = UInt16(i) }
        self.extensionIDs = ids
        self.scanDate = scanDate
        self.duration = duration
        self.unreadableCount = unreadableCount
        self.skippedCount = skippedCount

        // Children always sit after their parent, so one backwards pass totals every folder.
        self.nodes.withUnsafeMutableBufferPointer { buf in
            var i = buf.count - 1
            while i > 0 {
                let n = buf[i]
                let p = Int(n.parent)
                buf[p].allocSize += n.allocSize
                buf[p].logicalSize += n.logicalSize
                buf[p].fileCount &+= n.isDirectory ? n.fileCount : 1
                i -= 1
            }
        }
    }

    // MARK: - Public, locked

    public static let rootID: NodeID = 0

    /// Goes up every time something is marked deleted.
    public var revision: Int { lock.read { _revision } }
    public var nodeCount: Int { lock.read { nodes.count } }
    public var root: NodeInfo { info(0) }

    public func info(_ id: NodeID) -> NodeInfo { lock.read { _info(id) } }
    public func path(of id: NodeID) -> String { lock.read { _path(id) } }
    public func lookup(path: String) -> NodeID? { lock.read { _lookup(path) } }

    public func parent(of id: NodeID) -> NodeID? {
        lock.read { id == 0 ? nil : nodes[Int(id)].parent }
    }

    /// From the scan root down to `id`, both included.
    public func ancestors(of id: NodeID) -> [NodeInfo] {
        lock.read {
            var chain: [NodeID] = [id]
            var cur = id
            while cur != 0 {
                cur = nodes[Int(cur)].parent
                chain.append(cur)
            }
            return chain.reversed().map { _info($0) }
        }
    }

    public struct ChildPage: Sendable {
        public let items: [NodeInfo]
        /// Children that exist, before `offset` and `limit`.
        public let total: Int
        /// Space used by the children that did not fit in `items`.
        public let remainingSize: Int64
    }

    public func children(
        of id: NodeID,
        sortBy: SortKey = .size,
        ascending: Bool = false,
        limit: Int = .max,
        offset: Int = 0
    ) -> ChildPage {
        lock.read {
            let n = nodes[Int(id)]
            var ids: [NodeID] = []
            ids.reserveCapacity(Int(n.childCount))
            var totalSize: Int64 = 0
            if n.childCount > 0 {
                for c in n.firstChild ..< n.firstChild + n.childCount where !nodes[Int(c)].isDeleted {
                    ids.append(c)
                    totalSize += nodes[Int(c)].allocSize
                }
            }
            ids.sort(by: _ordering(sortBy, ascending: ascending))
            let page = ids.dropFirst(max(offset, 0)).prefix(max(limit, 0))
            var shown: Int64 = 0
            let items = page.map { c -> NodeInfo in
                shown += nodes[Int(c)].allocSize
                return _info(c)
            }
            return ChildPage(items: items, total: ids.count, remainingSize: totalSize - shown)
        }
    }

    /// Lays out the rings of the chart for the folder `root`.
    /// Items narrower than `minFraction` of the circle are summed into one aggregate slice.
    public func sunburst(root: NodeID, maxDepth: Int = 6, minFraction: Double = 0.0015) -> [SunburstSegment] {
        lock.read {
            var out: [SunburstSegment] = []
            func layout(_ id: NodeID, depth: Int, start: Double, end: Double) {
                let n = nodes[Int(id)]
                let span = end - start
                guard n.childCount > 0, n.allocSize > 0, span > 0 else { return }
                let total = Double(n.allocSize)
                let minSize = Int64((minFraction / span * total).rounded(.up))
                var big: [NodeID] = []
                var restSize: Int64 = 0
                var restCount = 0
                for c in n.firstChild ..< n.firstChild + n.childCount {
                    let cn = nodes[Int(c)]
                    if cn.isDeleted || cn.allocSize <= 0 { continue }
                    if cn.allocSize >= minSize {
                        big.append(c)
                    } else {
                        restSize += cn.allocSize
                        restCount += 1
                    }
                }
                big.sort { a, b in
                    let sa = nodes[Int(a)].allocSize, sb = nodes[Int(b)].allocSize
                    return sa != sb ? sa > sb : a < b
                }
                var cursor = start
                for c in big {
                    let cn = nodes[Int(c)]
                    let e = min(end, cursor + span * Double(cn.allocSize) / total)
                    out.append(SunburstSegment(
                        node: c, depth: depth, start: cursor, end: e,
                        isDirectory: cn.isDirectory, isAggregate: false, size: cn.allocSize, itemCount: 1
                    ))
                    if cn.isDirectory, depth < maxDepth {
                        layout(c, depth: depth + 1, start: cursor, end: e)
                    }
                    cursor = e
                }
                if restCount > 0 {
                    let e = min(end, cursor + span * Double(restSize) / total)
                    if e - cursor >= minFraction / 8 {
                        out.append(SunburstSegment(
                            node: id, depth: depth, start: cursor, end: e,
                            isDirectory: false, isAggregate: true, size: restSize, itemCount: restCount
                        ))
                    }
                }
            }
            layout(root, depth: 1, start: 0, end: 1)
            return out
        }
    }

    /// Removes a file or folder from the totals after it has been moved to the Trash.
    public func markDeleted(_ id: NodeID) {
        lock.write {
            guard id != 0, Int(id) < nodes.count, !nodes[Int(id)].isDeleted else { return }
            let n = nodes[Int(id)]
            let files: UInt32 = n.isDirectory ? n.fileCount : 1

            var stack: [NodeID] = [id]
            while let cur = stack.popLast() {
                nodes[Int(cur)].flags |= NodeFlags.deleted.rawValue
                let cn = nodes[Int(cur)]
                if cn.childCount > 0 {
                    for c in cn.firstChild ..< cn.firstChild + cn.childCount where !nodes[Int(c)].isDeleted {
                        stack.append(c)
                    }
                }
            }

            var cur = n.parent
            while true {
                nodes[Int(cur)].allocSize -= n.allocSize
                nodes[Int(cur)].logicalSize -= n.logicalSize
                nodes[Int(cur)].fileCount &-= files
                if cur == 0 { break }
                cur = nodes[Int(cur)].parent
            }
            _revision += 1
        }
    }

    // MARK: - Internal, caller holds the lock

    func _name(_ n: Node) -> String {
        let start = Int(n.nameOffset)
        return String(decoding: names[start ..< start + Int(n.nameLength)], as: UTF8.self)
    }

    func _info(_ id: NodeID) -> NodeInfo {
        let n = nodes[Int(id)]
        func date(_ t: UInt32) -> Date? { t == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(t)) }
        return NodeInfo(
            id: id,
            name: id == 0 ? rootPath : _name(n),
            allocSize: n.allocSize,
            logicalSize: n.logicalSize,
            created: date(n.created),
            modified: date(n.modified),
            accessed: date(n.accessed),
            flags: NodeFlags(rawValue: n.flags),
            fileCount: n.isDirectory ? Int(n.fileCount) : 0,
            childCount: Int(n.childCount),
            ext: extensions[Int(n.ext)]
        )
    }

    func _path(_ id: NodeID) -> String {
        var chain: [NodeID] = []
        var cur = id
        while cur != 0 {
            chain.append(cur)
            cur = nodes[Int(cur)].parent
        }
        var bytes = Array(rootPath.utf8)
        for c in chain.reversed() {
            if bytes.last != UInt8(ascii: "/") { bytes.append(UInt8(ascii: "/")) }
            let n = nodes[Int(c)]
            let start = Int(n.nameOffset)
            bytes.append(contentsOf: names[start ..< start + Int(n.nameLength)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func _lookup(_ rawPath: String) -> NodeID? {
        let path = normalizePath(rawPath)
        if let id = _lookupExact(path) { return id }
        // The scan root is a resolved path, so "/tmp/x" has to become "/private/tmp/x".
        if let real = resolvedPath(path), real != path { return _lookupExact(real) }
        return nil
    }

    private func _lookupExact(_ path: String) -> NodeID? {
        if path == rootPath { return 0 }
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        var cur: NodeID = 0
        for component in path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: true) {
            let n = nodes[Int(cur)]
            guard n.childCount > 0 else { return nil }
            let wanted = Array(component.utf8)
            var found: NodeID?
            var loose: NodeID?
            for c in n.firstChild ..< n.firstChild + n.childCount {
                let cn = nodes[Int(c)]
                if cn.isDeleted { continue }
                let start = Int(cn.nameOffset)
                let slice = names[start ..< start + Int(cn.nameLength)]
                if slice.elementsEqual(wanted) {
                    found = c
                    break
                }
                // The file system ignores case and Unicode normalisation; so does this fallback.
                if loose == nil, String(decoding: slice, as: UTF8.self).compare(String(component), options: .caseInsensitive) == .orderedSame {
                    loose = c
                }
            }
            guard let next = found ?? loose else { return nil }
            cur = next
        }
        return cur
    }

    func _compareNames(_ a: Node, _ b: Node) -> Bool {
        let ao = Int(a.nameOffset), bo = Int(b.nameOffset)
        let al = Int(a.nameLength), bl = Int(b.nameLength)
        var i = 0
        while i < al, i < bl {
            var x = names[ao + i], y = names[bo + i]
            if x >= 65, x <= 90 { x += 32 }
            if y >= 65, y <= 90 { y += 32 }
            if x != y { return x < y }
            i += 1
        }
        return al < bl
    }

    /// True when the first node comes earlier in the requested order. Ties fall back to the index.
    func _ordering(_ key: SortKey, ascending: Bool) -> (NodeID, NodeID) -> Bool {
        func value(_ n: Node) -> Int64 {
            switch key {
            case .size: return n.allocSize
            case .created: return Int64(n.created)
            case .modified: return Int64(n.modified)
            case .accessed: return Int64(n.accessed)
            case .name: return 0
            }
        }
        if key == .name {
            return { [unowned self] a, b in
                let na = self.nodes[Int(a)], nb = self.nodes[Int(b)]
                if self._compareNames(na, nb) { return ascending }
                if self._compareNames(nb, na) { return !ascending }
                return a < b
            }
        }
        return { [unowned self] a, b in
            let va = value(self.nodes[Int(a)]), vb = value(self.nodes[Int(b)])
            if va != vb { return ascending ? va < vb : va > vb }
            return a < b
        }
    }
}
