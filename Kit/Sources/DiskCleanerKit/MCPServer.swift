import Foundation

/// Model Context Protocol server (Streamable HTTP transport, JSON responses) in front of a `DiskEngine`.
public final class MCPServer: @unchecked Sendable {
    public static let defaultPort: UInt16 = 47821
    public static let serverVersion = "0.1.0"
    static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    public let engine: DiskEngine
    public private(set) var http: HTTPServer!

    private let token: AccessToken

    public init(engine: DiskEngine, token: AccessToken, port: UInt16 = MCPServer.defaultPort) {
        self.engine = engine
        self.token = token
        http = HTTPServer(port: port) { [unowned self] request in
            self.handle(request)
        }
    }

    public func start() { http.start() }
    public func stop() { http.stop() }

    // MARK: - HTTP

    func handle(_ request: HTTPServer.Request) -> HTTPServer.Response {
        // Web pages must not be able to reach this server: a page can post to localhost, and a
        // hostile DNS name can resolve to 127.0.0.1. Refuse anything that carries a foreign
        // Origin or Host, and anything that is not JSON (which a page can send without a preflight).
        if let origin = request.headers["origin"], !Self.isLocal(origin: origin) {
            return .text(403, "Forbidden origin")
        }
        if let host = request.headers["host"], !Self.isLocal(host: host) {
            return .text(403, "Forbidden host")
        }
        guard request.path == "/mcp" || request.path == "/" else {
            return .text(404, "Not found")
        }
        switch request.method {
        case "POST":
            break
        case "OPTIONS":
            return HTTPServer.Response(status: 204)
        default:
            return HTTPServer.Response(status: 405, headers: ["Allow": "POST"])
        }
        guard token.matches(authorization: request.headers["authorization"]) else {
            return HTTPServer.Response(
                status: 401,
                headers: ["WWW-Authenticate": "Bearer", "Content-Type": "text/plain; charset=utf-8"],
                body: Data("Missing or wrong access token. Copy the registration command from DiskCleaner and run it again.".utf8)
            )
        }
        guard (request.headers["content-type"] ?? "").lowercased().contains("application/json") else {
            return .text(415, "Content-Type must be application/json")
        }
        guard let payload = try? JSONSerialization.jsonObject(with: request.body, options: [.fragmentsAllowed]) else {
            return Self.json(Self.errorObject(id: NSNull(), code: -32700, message: "Parse error"))
        }

        if let batch = payload as? [Any] {
            let replies = batch.compactMap { ($0 as? [String: Any]).flatMap(handleMessage) }
            return replies.isEmpty ? HTTPServer.Response(status: 202) : Self.json(replies)
        }
        guard let message = payload as? [String: Any] else {
            return Self.json(Self.errorObject(id: NSNull(), code: -32600, message: "Invalid request"))
        }
        guard let reply = handleMessage(message) else {
            return HTTPServer.Response(status: 202)
        }
        return Self.json(reply)
    }

    private static func isLocal(origin: String) -> Bool {
        guard let host = URLComponents(string: origin)?.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    private static func isLocal(host: String) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix("[") {
            name = String(name.prefix { $0 != "]" }) + "]"
        } else if let colon = name.lastIndex(of: ":") {
            name = String(name[..<colon])
        }
        return name == "localhost" || name == "127.0.0.1" || name == "[::1]"
    }

    private static func json(_ object: Any) -> HTTPServer.Response {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return HTTPServer.Response(status: 200, headers: ["Content-Type": "application/json"], body: data)
    }

    private static func errorObject(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    // MARK: - JSON-RPC

    /// Returns the reply, or nil for notifications and for replies sent by the client.
    func handleMessage(_ message: [String: Any]) -> [String: Any]? {
        guard let method = message["method"] as? String else { return nil }
        guard let id = message["id"], !(id is NSNull) else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]

        func result(_ value: [String: Any]) -> [String: Any] {
            ["jsonrpc": "2.0", "id": id, "result": value]
        }

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let version = Self.supportedProtocolVersions.contains(requested) ? requested : Self.supportedProtocolVersions[1]
            return result([
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "disk-cleaner", "title": "DiskCleaner", "version": Self.serverVersion],
                "instructions": Self.instructions,
            ])
        case "ping":
            return result([:])
        case "tools/list":
            return result(["tools": MCPTools.definitions])
        case "tools/call":
            guard let name = params["name"] as? String else {
                return Self.errorObject(id: id, code: -32602, message: "Missing tool name")
            }
            guard MCPTools.names.contains(name) else {
                return Self.errorObject(id: id, code: -32602, message: "Unknown tool: \(name)")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let output = try MCPTools(engine: engine).call(name, ToolArguments(arguments))
                return result(["content": [["type": "text", "text": Self.render(output)]], "isError": false])
            } catch {
                let text = (error as? ToolError)?.message ?? error.localizedDescription
                return result(["content": [["type": "text", "text": text]], "isError": true])
            }
        case "resources/list":
            return result(["resources": []])
        case "prompts/list":
            return result(["prompts": []])
        default:
            return Self.errorObject(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func render(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes, .sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    static let instructions = """
    DiskCleaner is a macOS app that scans a disk or folder and shows what takes up space. \
    Start with scan_status; if nothing is scanned call start_scan (then scan_status with wait_seconds). \
    Explore with list_folder (one level, largest first), find_files (filter by folder, extension, size, dates) \
    and summarize (totals per extension or year). \
    request_deletion does not delete: it puts items in the app's deletion queue with your reason, and the user \
    confirms there. Sizes are bytes on disk; *_h fields are the same value in human units.
    """
}

struct ToolError: Error {
    let message: String
}

struct ToolArguments {
    let values: [String: Any]

    init(_ values: [String: Any]) {
        self.values = values
    }

    private func present(_ key: String) -> Any? {
        guard let value = values[key], !(value is NSNull) else { return nil }
        return value
    }

    func string(_ key: String) -> String? {
        guard let value = present(key) else { return nil }
        if let s = value as? String { return s.isEmpty ? nil : s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    func int(_ key: String) throws -> Int? {
        guard let value = present(key) else { return nil }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String, let n = Int(s) { return n }
        throw ToolError(message: "\(key) must be a whole number.")
    }

    func bool(_ key: String) -> Bool? {
        guard let value = present(key) else { return nil }
        if let b = value as? Bool { return b }
        if let s = value as? String { return ["true", "yes", "1"].contains(s.lowercased()) }
        return nil
    }

    func size(_ key: String) throws -> Int64? {
        guard let value = present(key) else { return nil }
        if let s = value as? String {
            guard let parsed = Format.parseSize(s) else {
                throw ToolError(message: "\(key): cannot read \"\(s)\" as a size. Use bytes or a value like \"500MB\" or \"1.5GB\".")
            }
            return parsed
        }
        if let n = value as? NSNumber { return n.int64Value }
        throw ToolError(message: "\(key) must be a number of bytes or a string like \"500MB\".")
    }

    func date(_ key: String) throws -> Date? {
        guard let value = present(key) else { return nil }
        guard let s = value as? String, let parsed = Format.parseDate(s) else {
            throw ToolError(message: "\(key): use a date like \"2024-03-01\" or an age like \"90d\", \"6m\", \"2y\".")
        }
        return parsed
    }

    func strings(_ key: String) -> [String] {
        guard let value = present(key) else { return [] }
        if let list = value as? [Any] { return list.compactMap { $0 as? String }.filter { !$0.isEmpty } }
        if let s = value as? String {
            return s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        return []
    }
}

struct MCPTools {
    let engine: DiskEngine

    static let names: Set<String> = Set(definitions.compactMap { $0["name"] as? String })

    func call(_ name: String, _ args: ToolArguments) throws -> [String: Any] {
        switch name {
        case "scan_status": return try scanStatus(args)
        case "start_scan": return try startScan(args)
        case "list_folder": return try listFolder(args)
        case "find_files": return try findFiles(args)
        case "summarize": return try summarize(args)
        case "request_deletion": return try requestDeletion(args)
        case "list_staged": return listStaged()
        case "unstage": return try unstage(args)
        case "deletion_log": return try deletionLog(args)
        case "show_in_app": return try showInApp(args)
        default: throw ToolError(message: "Unknown tool: \(name)")
        }
    }

    // MARK: Scan

    private func statusObject(_ status: DiskEngine.Status) -> [String: Any] {
        var out: [String: Any] = ["state": status.phase.rawValue]
        if let root = status.rootPath { out["root"] = root }
        if let error = status.error { out["error"] = error }
        if status.phase == .scanning {
            out["progress"] = [
                "files": status.progress.files,
                "folders": status.progress.directories,
                "size": status.progress.bytes,
                "size_h": Format.bytes(status.progress.bytes),
            ]
            if engine.index != nil { out["note"] = "The previous scan stays available for queries until this one finishes." }
        }
        if let index = engine.index, status.phase != .scanning || index.rootPath != status.rootPath {
            let root = index.root
            var scan: [String: Any] = [
                "root": index.rootPath,
                "size": root.allocSize,
                "size_h": Format.bytes(root.allocSize),
                "files": root.fileCount,
                "scanned_at": Format.timestamp(index.scanDate),
                "took_seconds": NSDecimalNumber(string: String(format: "%.1f", index.duration)),
            ]
            if index.unreadableCount > 0 {
                scan["unreadable_folders"] = index.unreadableCount
                scan["unreadable_note"] = "Some folders could not be read, so totals are low. The user can grant DiskCleaner Full Disk Access in System Settings > Privacy & Security, then rescan."
            }
            out["scan"] = scan
            if let volume = VolumeInfo.forPath(index.rootPath) {
                out["volume"] = [
                    "name": volume.name,
                    "total": volume.total,
                    "total_h": Format.bytes(volume.total),
                    "free": volume.available,
                    "free_h": Format.bytes(volume.available),
                    "free_with_purgeable_h": Format.bytes(volume.availableWithPurgeable),
                ]
            }
        }
        if status.phase == .idle { out["hint"] = "Nothing scanned yet. Call start_scan, for example with path \"~\"." }
        let staged = engine.queue.items
        if !staged.isEmpty {
            out["staged"] = ["count": staged.count, "size_h": Format.bytes(staged.reduce(0) { $0 + $1.size })]
        }
        return out
    }

    private func scanStatus(_ args: ToolArguments) throws -> [String: Any] {
        let wait = min(max(try args.int("wait_seconds") ?? 0, 0), 55)
        let status = wait > 0 ? engine.waitForScan(timeout: TimeInterval(wait)) : engine.status()
        return statusObject(status)
    }

    private func startScan(_ args: ToolArguments) throws -> [String: Any] {
        let path = args.string("path") ?? "~"
        do {
            let root = try engine.startScan(path: path)
            return ["state": "scanning", "root": root, "next": "Call scan_status with wait_seconds (up to 55) until state is \"ready\"."]
        } catch {
            throw ToolError(message: error.localizedDescription)
        }
    }

    private func requireIndex() throws -> ScanIndex {
        guard let index = engine.index else {
            let scanning = engine.status().phase == .scanning
            throw ToolError(message: scanning
                ? "The first scan is still running. Call scan_status with wait_seconds until state is \"ready\"."
                : "Nothing has been scanned yet. Call start_scan first, for example with path \"~\".")
        }
        return index
    }

    // MARK: Browse

    private func describe(_ info: NodeInfo, into out: inout [String: Any]) {
        out["size"] = info.allocSize
        out["size_h"] = Format.bytes(info.allocSize)
        out["kind"] = info.isDirectory ? "folder" : (info.flags.contains(.symlink) ? "symlink" : "file")
        if let d = info.created { out["created"] = Format.day(d) }
        if let d = info.modified { out["modified"] = Format.day(d) }
        if let d = info.accessed { out["accessed"] = Format.day(d) }
        if info.isDirectory { out["files"] = info.fileCount }
        if info.flags.contains(.unreadable) { out["note"] = "could not be read (no permission), size unknown" }
        if info.flags.contains(.skipped) { out["note"] = "not scanned: another volume or a cloud-only folder" }
        if info.flags.contains(.hardLinkDuplicate) { out["note"] = "hard link to a file already counted elsewhere" }
    }

    private func sortKey(_ args: ToolArguments, default fallback: SortKey = .size) throws -> (SortKey, Bool) {
        var key = fallback
        if let raw = args.string("sort_by") {
            guard let parsed = SortKey(rawValue: raw.lowercased()) else {
                throw ToolError(message: "sort_by must be one of: size, name, created, modified, accessed.")
            }
            key = parsed
        }
        var ascending = key == .name
        if let raw = args.string("order") {
            switch raw.lowercased() {
            case "asc", "ascending": ascending = true
            case "desc", "descending": ascending = false
            default: throw ToolError(message: "order must be \"asc\" or \"desc\".")
            }
        }
        return (key, ascending)
    }

    private func listFolder(_ args: ToolArguments) throws -> [String: Any] {
        let index = try requireIndex()
        let requested = args.string("path") ?? index.rootPath
        guard let id = index.lookup(path: requested) else {
            throw ToolError(message: QueryError.folderNotInScan(normalizePath(requested), root: index.rootPath).localizedDescription)
        }
        let info = index.info(id)
        guard info.isDirectory else { throw ToolError(message: "\(requested) is a file, not a folder.") }
        let (key, ascending) = try sortKey(args)
        let limit = min(max(try args.int("limit") ?? 40, 1), 500)
        let offset = max(try args.int("offset") ?? 0, 0)
        let page = index.children(of: id, sortBy: key, ascending: ascending, limit: limit, offset: offset)

        var out: [String: Any] = ["path": index.path(of: id)]
        describe(info, into: &out)
        out["children_total"] = page.total
        out["children"] = page.items.map { child -> [String: Any] in
            var row: [String: Any] = ["name": child.name]
            describe(child, into: &row)
            return row
        }
        let notShown = page.total - offset - page.items.count
        if notShown > 0 {
            out["not_shown"] = notShown
            if offset == 0 { out["not_shown_size_h"] = Format.bytes(page.remainingSize) }
        }
        return out
    }

    private func filter(from args: ToolArguments) throws -> FileFilter {
        var filter = FileFilter()
        filter.folder = args.string("folder")
        if let raw = args.string("kind") {
            guard let kind = FileFilter.Kind(rawValue: raw.lowercased()) else {
                throw ToolError(message: "kind must be \"file\", \"folder\" or \"any\".")
            }
            filter.kind = kind
        }
        filter.extensions = args.strings("extensions")
        filter.nameContains = args.string("name_contains")
        filter.nameEquals = args.string("name")
        filter.minSize = try args.size("min_size")
        filter.maxSize = try args.size("max_size")
        filter.createdAfter = try args.date("created_after")
        filter.createdBefore = try args.date("created_before")
        filter.modifiedAfter = try args.date("modified_after")
        filter.modifiedBefore = try args.date("modified_before")
        filter.accessedAfter = try args.date("accessed_after")
        filter.accessedBefore = try args.date("accessed_before")
        return filter
    }

    private func findFiles(_ args: ToolArguments) throws -> [String: Any] {
        let index = try requireIndex()
        let filter = try filter(from: args)
        let (key, ascending) = try sortKey(args)
        let limit = min(max(try args.int("limit") ?? 50, 1), 500)
        let offset = max(try args.int("offset") ?? 0, 0)
        let result: FindResult
        do {
            result = try index.find(filter, sortBy: key, ascending: ascending, limit: limit, offset: offset)
        } catch {
            throw ToolError(message: error.localizedDescription)
        }
        return [
            "total_matches": result.totalMatches,
            "total_size": result.totalSize,
            "total_size_h": Format.bytes(result.totalSize),
            "offset": offset,
            "items": result.items.map { item -> [String: Any] in
                var row: [String: Any] = ["path": item.path]
                describe(item.info, into: &row)
                return row
            },
        ]
    }

    private func summarize(_ args: ToolArguments) throws -> [String: Any] {
        let index = try requireIndex()
        let filter = try filter(from: args)
        let rawGroup = args.string("group_by") ?? GroupKey.fileExtension.rawValue
        guard let group = GroupKey(rawValue: rawGroup.lowercased()) else {
            throw ToolError(message: "group_by must be one of: \(GroupKey.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        let limit = min(max(try args.int("limit") ?? 30, 1), 500)
        let result: SummaryResult
        do {
            result = try index.summarize(filter, groupBy: group)
        } catch {
            throw ToolError(message: error.localizedDescription)
        }
        var out: [String: Any] = [
            "group_by": group.rawValue,
            "total_matches": result.totalMatches,
            "total_size": result.totalSize,
            "total_size_h": Format.bytes(result.totalSize),
            "groups": result.groups.prefix(limit).map { row -> [String: Any] in
                ["key": row.key, "count": row.count, "size": row.size, "size_h": Format.bytes(row.size)]
            },
        ]
        if result.groups.count > limit {
            let rest = result.groups.dropFirst(limit)
            out["other_groups"] = rest.count
            out["other_size_h"] = Format.bytes(rest.reduce(0) { $0 + $1.size })
        }
        return out
    }

    // MARK: Deletion

    private func stagedObject(_ item: StagedItem) -> [String: Any] {
        var row: [String: Any] = [
            "path": item.path,
            "size": item.size,
            "size_h": Format.bytes(item.size),
            "kind": item.isDirectory ? "folder" : "file",
            "proposed_by": item.source == .agent ? "assistant" : "user",
        ]
        if let reason = item.reason { row["reason"] = reason }
        if !item.warnings.isEmpty { row["warnings"] = item.warnings }
        return row
    }

    private func requestDeletion(_ args: ToolArguments) throws -> [String: Any] {
        guard let rawItems = args.values["items"] as? [Any], !rawItems.isEmpty else {
            throw ToolError(message: "items must be a non-empty list of {\"path\": ..., \"reason\": ...}.")
        }
        guard rawItems.count <= 500 else { throw ToolError(message: "At most 500 items per call.") }
        var results: [[String: Any]] = []
        var stagedCount = 0
        for raw in rawItems {
            let path: String?
            var reason: String?
            if let object = raw as? [String: Any] {
                path = object["path"] as? String
                reason = object["reason"] as? String
            } else {
                path = raw as? String
            }
            guard let path, !path.isEmpty else {
                results.append(["status": "rejected", "message": "Missing path."])
                continue
            }
            if reason?.isEmpty ?? true { reason = args.string("reason") }
            let outcome = engine.stage(path: path, reason: reason, source: .agent)
            if outcome.status == .staged { stagedCount += 1 }
            var row: [String: Any] = ["path": outcome.path, "status": outcome.status.rawValue]
            if outcome.status != .rejected { row["size_h"] = Format.bytes(outcome.size) }
            if let message = outcome.message { row["message"] = message }
            if !outcome.warnings.isEmpty { row["warnings"] = outcome.warnings }
            results.append(row)
        }
        let staged = engine.queue.items
        return [
            "results": results,
            "newly_staged": stagedCount,
            "queue": ["count": staged.count, "size_h": Format.bytes(staged.reduce(0) { $0 + $1.size })],
            "next": "Nothing has been deleted. The items wait in DiskCleaner's deletion queue; ask the user to review them there and click Move to Trash. Use list_staged or deletion_log afterwards to see what they did.",
        ]
    }

    private func listStaged() -> [String: Any] {
        let staged = engine.queue.items
        let total = staged.reduce(0) { $0 + $1.size }
        return [
            "count": staged.count,
            "total_size": total,
            "total_size_h": Format.bytes(total),
            "items": staged.map(stagedObject),
        ]
    }

    private func unstage(_ args: ToolArguments) throws -> [String: Any] {
        let paths = args.strings("paths")
        guard !paths.isEmpty else { throw ToolError(message: "paths must be a non-empty list.") }
        let removed = engine.unstage(paths: paths, source: .agent)
        return ["removed": removed, "still_staged": engine.queue.items.count]
    }

    private func deletionLog(_ args: ToolArguments) throws -> [String: Any] {
        let limit = min(max(try args.int("limit") ?? 50, 1), 500)
        let entries = engine.auditLog.recent(limit: limit)
        return [
            "log_file": engine.auditLog.url.path,
            "entries": entries.map { entry -> [String: Any] in
                var row: [String: Any] = [
                    "time": Format.timestamp(entry.time),
                    "event": entry.event.rawValue,
                    "path": entry.path,
                    "proposed_by": entry.source == .agent ? "assistant" : "user",
                ]
                if let size = entry.size { row["size_h"] = Format.bytes(size) }
                if let reason = entry.reason { row["reason"] = reason }
                if let detail = entry.detail { row["detail"] = detail }
                if let trash = entry.trashPath { row["trash_path"] = trash }
                return row
            },
        ]
    }

    private func showInApp(_ args: ToolArguments) throws -> [String: Any] {
        let index = try requireIndex()
        guard let path = args.string("path") else { throw ToolError(message: "path is required.") }
        guard let id = index.lookup(path: path) else {
            throw ToolError(message: QueryError.folderNotInScan(normalizePath(path), root: index.rootPath).localizedDescription)
        }
        let resolved = index.path(of: id)
        engine.requestReveal(path: resolved)
        return ["shown": resolved]
    }

    // MARK: Definitions

    private static func tool(
        _ name: String, _ title: String, _ description: String,
        properties: [String: Any] = [:], required: [String] = [], readOnly: Bool
    ) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return [
            "name": name,
            "title": title,
            "description": description,
            "inputSchema": schema,
            "annotations": ["readOnlyHint": readOnly, "destructiveHint": false, "openWorldHint": false],
        ]
    }

    private static let sizeType: [String: Any] = ["type": ["integer", "string"]]
    private static let dateHelp = "A date \"YYYY-MM-DD\" or an age: \"90d\", \"8w\", \"6m\", \"2y\" (that long ago)."

    private static let filterProperties: [String: Any] = [
        "folder": ["type": "string", "description": "Only look inside this folder, at any depth. Defaults to everything scanned. \"~\" is the home folder."],
        "kind": ["type": "string", "enum": ["file", "folder", "any"], "description": "Default \"file\". With \"folder\", a matching folder is reported whole (with the total size of its contents) and not searched further; combine with name, e.g. name \"node_modules\"."],
        "extensions": ["type": "array", "items": ["type": "string"], "description": "File extensions without the dot, e.g. [\"dmg\", \"zip\"]. Case does not matter."],
        "name": ["type": "string", "description": "Exact file or folder name, ignoring case."],
        "name_contains": ["type": "string", "description": "Text the name must contain, ignoring case."],
        "min_size": sizeType.merging(["description": "Smallest size to include: bytes, or a string like \"500MB\", \"1.5GB\"."]) { a, _ in a },
        "max_size": sizeType.merging(["description": "Largest size to include."]) { a, _ in a },
        "created_after": ["type": "string", "description": "Created on or after. " + dateHelp],
        "created_before": ["type": "string", "description": "Created before. " + dateHelp],
        "modified_after": ["type": "string", "description": "Last edited on or after. " + dateHelp],
        "modified_before": ["type": "string", "description": "Last edited before. E.g. \"1y\" finds things untouched for over a year. " + dateHelp],
        "accessed_after": ["type": "string", "description": "Last opened on or after. " + dateHelp],
        "accessed_before": ["type": "string", "description": "Last opened before. macOS updates this lazily, so treat it as a hint. " + dateHelp],
    ]

    static let definitions: [[String: Any]] = [
        tool(
            "scan_status", "Scan status",
            "What DiskCleaner has scanned: state (idle, scanning, ready, failed), the scanned folder, its total size, free space on the volume, and how much is staged for deletion. Call this first.",
            properties: ["wait_seconds": ["type": "integer", "description": "Wait up to this many seconds (max 55) for a running scan to finish before answering."]],
            readOnly: true
        ),
        tool(
            "start_scan", "Start a scan",
            "Scan a folder or a whole volume, replacing the previous scan when it finishes. Returns at once; poll scan_status with wait_seconds. A home folder takes roughly 10 to 60 seconds.",
            properties: ["path": ["type": "string", "description": "Folder to scan. Default \"~\" (the home folder). Use \"/\" for the whole startup disk."]],
            readOnly: false
        ),
        tool(
            "list_folder", "List a folder",
            "The direct contents of one folder with the total size of each item, largest first. Use it to walk down from the top and find where the space goes.",
            properties: [
                "path": ["type": "string", "description": "Folder to list. Defaults to the scanned folder."],
                "sort_by": ["type": "string", "enum": ["size", "name", "created", "modified", "accessed"], "description": "Default \"size\"."],
                "order": ["type": "string", "enum": ["asc", "desc"], "description": "Default \"desc\" (\"asc\" for name)."],
                "limit": ["type": "integer", "description": "Default 40, max 500."],
                "offset": ["type": "integer"],
            ],
            readOnly: true
        ),
        tool(
            "find_files", "Find files",
            "Search the scan for files (or folders) at any depth, filtered by folder, extension, name, size, creation date, last-edit date and last-opened date, sorted by size or date. Also returns the count and total size of everything that matched, not just the page returned.",
            properties: filterProperties.merging([
                "sort_by": ["type": "string", "enum": ["size", "name", "created", "modified", "accessed"], "description": "Default \"size\"."],
                "order": ["type": "string", "enum": ["asc", "desc"], "description": "Default \"desc\": largest or newest first."],
                "limit": ["type": "integer", "description": "Default 50, max 500."],
                "offset": ["type": "integer"],
            ]) { a, _ in a },
            readOnly: true
        ),
        tool(
            "summarize", "Summarize by extension or year",
            "Totals (file count and size) of the matching files grouped by extension or by the year they were created, last edited or last opened. Takes the same filters as find_files. Good for questions like \"what kinds of files fill Downloads\" or \"how much is older than 2022\".",
            properties: filterProperties.merging([
                "group_by": ["type": "string", "enum": GroupKey.allCases.map(\.rawValue), "description": "Default \"extension\"."],
                "limit": ["type": "integer", "description": "Groups to return, largest first. Default 30."],
            ]) { a, _ in a },
            readOnly: true
        ),
        tool(
            "request_deletion", "Propose items for deletion",
            "Propose files or folders for deletion. This does NOT delete anything: each item is checked against the app's safety rules and placed in DiskCleaner's deletion queue, where the user reviews it and confirms; confirmed items go to the Trash. Every request, refusal and deletion is recorded in the deletion log. Give a short, specific reason per item; the user sees it.",
            properties: [
                "items": [
                    "type": "array",
                    "description": "Up to 500 items.",
                    "items": [
                        "type": "object",
                        "properties": [
                            "path": ["type": "string", "description": "Absolute path of the file or folder."],
                            "reason": ["type": "string", "description": "Why it is safe or sensible to delete, in one sentence."],
                        ],
                        "required": ["path"],
                    ] as [String: Any],
                ] as [String: Any],
                "reason": ["type": "string", "description": "Reason applied to items that have none of their own."],
            ],
            required: ["items"],
            readOnly: false
        ),
        tool(
            "list_staged", "List the deletion queue",
            "What is currently waiting in the deletion queue for the user's confirmation, with sizes and reasons.",
            readOnly: true
        ),
        tool(
            "unstage", "Withdraw proposals",
            "Take items back out of the deletion queue without deleting them.",
            properties: ["paths": ["type": "array", "items": ["type": "string"]]],
            required: ["paths"],
            readOnly: false
        ),
        tool(
            "deletion_log", "Deletion log",
            "The audit trail, newest first: what was staged, refused by a safety rule, withdrawn, moved to the Trash, or failed. Use it to learn what the user did with your proposals.",
            properties: ["limit": ["type": "integer", "description": "Default 50, max 500."]],
            readOnly: true
        ),
        tool(
            "show_in_app", "Show in the app",
            "Bring DiskCleaner to the front with its chart opened on this folder (or on the folder containing this file), so the user can see what you are talking about.",
            properties: ["path": ["type": "string"]],
            required: ["path"],
            readOnly: false
        ),
    ]
}
