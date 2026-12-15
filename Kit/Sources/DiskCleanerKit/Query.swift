import Foundation

public struct FileFilter: Sendable {
    public enum Kind: String, Sendable {
        case file, folder, any
    }

    /// Only look inside this folder (at any depth). Nil means the whole scan.
    public var folder: String?
    public var kind: Kind = .file
    /// Without the dot; case does not matter. Empty means any.
    public var extensions: [String] = []
    public var nameContains: String?
    public var nameEquals: String?
    public var minSize: Int64?
    public var maxSize: Int64?
    public var createdAfter: Date?
    public var createdBefore: Date?
    public var modifiedAfter: Date?
    public var modifiedBefore: Date?
    public var accessedAfter: Date?
    public var accessedBefore: Date?

    public init() {}
}

public struct FoundItem: Sendable {
    public let path: String
    public let info: NodeInfo
}

public struct FindResult: Sendable {
    public let items: [FoundItem]
    public let totalMatches: Int
    public let totalSize: Int64
}

public enum GroupKey: String, Sendable, CaseIterable {
    case fileExtension = "extension"
    case modifiedYear = "modified_year"
    case createdYear = "created_year"
    case accessedYear = "accessed_year"
}

public struct GroupRow: Sendable {
    public let key: String
    public let count: Int
    public let size: Int64
}

public struct SummaryResult: Sendable {
    public let groups: [GroupRow]
    public let totalMatches: Int
    public let totalSize: Int64
}

public enum QueryError: Error, LocalizedError {
    case folderNotInScan(String, root: String)
    case notAFolder(String)

    public var errorDescription: String? {
        switch self {
        case .folderNotInScan(let p, let root):
            return "\(p) is not part of the current scan (which covers \(root)), or no longer exists."
        case .notAFolder(let p):
            return "\(p) is a file, not a folder."
        }
    }
}

/// Keeps the best `k` nodes seen so far without sorting everything.
private struct TopK {
    private(set) var items: [NodeID] = []
    let k: Int
    let before: (NodeID, NodeID) -> Bool

    mutating func offer(_ x: NodeID) {
        guard k > 0 else { return }
        if items.count < k {
            items.append(x)
            var i = items.count - 1
            while i > 0 {
                let p = (i - 1) / 2
                guard before(items[p], items[i]) else { break }
                items.swapAt(p, i)
                i = p
            }
        } else if before(x, items[0]) {
            items[0] = x
            var i = 0
            while true {
                let l = 2 * i + 1, r = l + 1
                var worst = i
                if l < items.count, before(items[worst], items[l]) { worst = l }
                if r < items.count, before(items[worst], items[r]) { worst = r }
                if worst == i { break }
                items.swapAt(i, worst)
                i = worst
            }
        }
    }
}

extension ScanIndex {
    /// Files (or folders) matching `filter`, best first. A folder that matches is
    /// reported whole and not searched further, so nested matches are not counted twice.
    public func find(
        _ filter: FileFilter,
        sortBy: SortKey = .size,
        ascending: Bool = false,
        limit: Int = 50,
        offset: Int = 0
    ) throws -> FindResult {
        try lock.read {
            let offset = max(offset, 0)
            let limit = max(limit, 0)
            var top = TopK(k: min(offset + limit, 200_000), before: _ordering(sortBy, ascending: ascending))
            var count = 0
            var size: Int64 = 0
            try _forEachMatch(filter) { id, node in
                count += 1
                size += node.allocSize
                top.offer(id)
            }
            let sorted = top.items.sorted(by: _ordering(sortBy, ascending: ascending))
            let items = sorted.dropFirst(offset).prefix(limit).map { FoundItem(path: _path($0), info: _info($0)) }
            return FindResult(items: Array(items), totalMatches: count, totalSize: size)
        }
    }

    /// Totals of the matching items per extension or per year, largest group first.
    public func summarize(_ filter: FileFilter, groupBy: GroupKey) throws -> SummaryResult {
        try lock.read {
            var buckets: [Int: (count: Int, size: Int64)] = [:]
            var count = 0
            var size: Int64 = 0
            let years = YearTable()
            try _forEachMatch(filter) { _, node in
                count += 1
                size += node.allocSize
                let key: Int
                switch groupBy {
                case .fileExtension: key = Int(node.ext)
                case .modifiedYear: key = years.year(of: node.modified)
                case .createdYear: key = years.year(of: node.created)
                case .accessedYear: key = years.year(of: node.accessed)
                }
                var bucket = buckets[key] ?? (0, 0)
                bucket.count += 1
                bucket.size += node.allocSize
                buckets[key] = bucket
            }
            let rows = buckets.map { key, value -> GroupRow in
                let label: String
                if groupBy == .fileExtension {
                    label = key == 0 ? "(none)" : extensions[key]
                } else {
                    label = key == 0 ? "(unknown)" : String(key)
                }
                return GroupRow(key: label, count: value.count, size: value.size)
            }
            .sorted { $0.size != $1.size ? $0.size > $1.size : $0.key < $1.key }
            return SummaryResult(groups: rows, totalMatches: count, totalSize: size)
        }
    }

    /// Caller holds the lock.
    private func _forEachMatch(_ filter: FileFilter, _ body: (NodeID, Node) -> Void) throws {
        var start: NodeID = 0
        if let folder = filter.folder {
            guard let id = _lookup(folder) else { throw QueryError.folderNotInScan(normalizePath(folder), root: rootPath) }
            guard nodes[Int(id)].isDirectory else { throw QueryError.notAFolder(normalizePath(folder)) }
            start = id
        }

        var extIDs = Set<UInt16>()
        if !filter.extensions.isEmpty {
            for raw in filter.extensions {
                var e = raw.lowercased().trimmingCharacters(in: .whitespaces)
                while e.hasPrefix(".") { e.removeFirst() }
                if let id = extensionIDs[e] { extIDs.insert(id) }
            }
            // None of the requested extensions exists anywhere in the scan.
            if extIDs.isEmpty { return }
        }

        func bound(_ date: Date?) -> UInt32? {
            guard let date else { return nil }
            return UInt32(min(max(date.timeIntervalSince1970, 1), Double(UInt32.max)))
        }
        let createdAfter = bound(filter.createdAfter), createdBefore = bound(filter.createdBefore)
        let modifiedAfter = bound(filter.modifiedAfter), modifiedBefore = bound(filter.modifiedBefore)
        let accessedAfter = bound(filter.accessedAfter), accessedBefore = bound(filter.accessedBefore)
        let needle = filter.nameContains.map { Array($0.lowercased().utf8) }.flatMap { $0.isEmpty ? nil : $0 }
        let exact = filter.nameEquals.map { Array($0.lowercased().utf8) }.flatMap { $0.isEmpty ? nil : $0 }
        let minSize = filter.minSize, maxSize = filter.maxSize

        func lower(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b + 32 : b }

        func inRange(_ value: UInt32, _ after: UInt32?, _ before: UInt32?) -> Bool {
            if after == nil, before == nil { return true }
            if value == 0 { return false }
            if let after, value < after { return false }
            if let before, value >= before { return false }
            return true
        }

        func matches(_ n: Node) -> Bool {
            if !extIDs.isEmpty, !extIDs.contains(n.ext) { return false }
            if let minSize, n.allocSize < minSize { return false }
            if let maxSize, n.allocSize > maxSize { return false }
            if !inRange(n.created, createdAfter, createdBefore) { return false }
            if !inRange(n.modified, modifiedAfter, modifiedBefore) { return false }
            if !inRange(n.accessed, accessedAfter, accessedBefore) { return false }
            let offset = Int(n.nameOffset), length = Int(n.nameLength)
            if let exact {
                guard exact.count == length else { return false }
                for i in 0 ..< length where lower(names[offset + i]) != exact[i] { return false }
            }
            if let needle {
                guard needle.count <= length else { return false }
                var found = false
                var i = 0
                while i <= length - needle.count {
                    var j = 0
                    while j < needle.count, lower(names[offset + i + j]) == needle[j] { j += 1 }
                    if j == needle.count {
                        found = true
                        break
                    }
                    i += 1
                }
                if !found { return false }
            }
            return true
        }

        var stack: [NodeID] = [start]
        while let dir = stack.popLast() {
            let d = nodes[Int(dir)]
            guard d.childCount > 0 else { continue }
            for c in d.firstChild ..< d.firstChild + d.childCount {
                let n = nodes[Int(c)]
                if n.isDeleted { continue }
                if n.isDirectory {
                    if filter.kind != .file, matches(n) {
                        body(c, n)
                        continue
                    }
                    if n.childCount > 0 { stack.append(c) }
                } else if filter.kind != .folder, matches(n) {
                    body(c, n)
                }
            }
        }
    }
}

/// Turns timestamps into local calendar years by binary search instead of a calendar call per file.
private struct YearTable {
    private let starts: [UInt32]
    private let firstYear = 1970

    init() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var list: [UInt32] = []
        for year in firstYear ... 2105 {
            let date = calendar.date(from: DateComponents(year: year, month: 1, day: 1)) ?? .distantPast
            list.append(UInt32(min(max(date.timeIntervalSince1970, 0), Double(UInt32.max))))
        }
        starts = list
    }

    /// 0 when the timestamp is missing.
    func year(of timestamp: UInt32) -> Int {
        guard timestamp != 0 else { return 0 }
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= timestamp { lo = mid } else { hi = mid - 1 }
        }
        return firstYear + lo
    }
}
