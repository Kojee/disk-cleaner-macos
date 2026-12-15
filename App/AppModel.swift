import AppKit
import DiskCleanerKit
import SwiftUI

struct Crumb: Identifiable, Hashable {
    let id: NodeID
    let name: String
}

/// Everything the window needs to draw one folder, computed once per navigation.
struct FolderSnapshot {
    var info: NodeInfo
    var path: String
    var crumbs: [Crumb]
    var children: [NodeInfo]
    var totalChildren: Int
    var remainingSize: Int64
    var segments: [SunburstSegment]
    /// Angular position of each child that is large enough to have its own slice in the first ring.
    var spans: [NodeID: SunburstSegment]
}

enum HoverTarget: Equatable {
    case segment(SunburstSegment)
    case row(NodeID)
    case center
}

struct TrashReport: Identifiable {
    let id = UUID()
    var moved: Int
    var freed: Int64
    var failures: [TrashOutcome]
}

@MainActor
final class AppModel: ObservableObject {
    static let childLimit = 250
    static let portKey = "mcpPort"
    static let enabledKey = "mcpEnabled"

    let engine = DiskEngine()
    private var server: MCPServer?
    private var progressTimer: Timer?
    private var backStack: [NodeID] = []
    private var forwardStack: [NodeID] = []

    @Published private(set) var phase: DiskEngine.Phase = .idle
    @Published private(set) var progress = ScanProgress()
    @Published private(set) var scanningRoot: String?
    @Published private(set) var scanningVolume: VolumeInfo?
    @Published var scanError: String?
    @Published private(set) var index: ScanIndex?
    @Published private(set) var volume: VolumeInfo?
    @Published private(set) var folder: FolderSnapshot?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published var hover: HoverTarget?
    @Published var showStart = false
    @Published var showAllChildren = false
    @Published private(set) var staged: [StagedItem] = []
    @Published var showReview = false
    @Published var newAgentProposals = 0
    @Published var trashReport: TrashReport?
    @Published private(set) var isTrashing = false
    @Published private(set) var serverState: HTTPServer.State = .stopped

    init() {
        UserDefaults.standard.register(defaults: [Self.portKey: Int(MCPServer.defaultPort), Self.enabledKey: true])
        engine.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        restartServer()
    }

    // MARK: - MCP server

    var mcpPort: UInt16 {
        UInt16(clamping: UserDefaults.standard.integer(forKey: Self.portKey))
    }

    var mcpURL: String { "http://127.0.0.1:\(mcpPort)/mcp" }

    /// Registers the server with Claude Code, replacing an earlier registration. It reads the token
    /// from its file, which keeps it out of the clipboard and the shell history.
    var registerCommand: String {
        let tokenFile = "$HOME/Library/Application Support/DiskCleaner/mcp-token"
        return "claude mcp remove --scope user disk-cleaner 2>/dev/null; "
            + "claude mcp add --transport http --scope user disk-cleaner \(mcpURL) "
            + "--header \"Authorization: Bearer $(cat \"\(tokenFile)\")\""
    }

    func copyToken() {
        do {
            copyToPasteboard(try AccessToken.load().value)
        } catch {
            scanError = error.localizedDescription
        }
    }

    func regenerateToken() {
        do {
            _ = try AccessToken.regenerate()
            restartServer()
        } catch {
            scanError = error.localizedDescription
        }
    }

    func restartServer() {
        server?.stop()
        server = nil
        guard UserDefaults.standard.bool(forKey: Self.enabledKey) else {
            serverState = .stopped
            return
        }
        let token: AccessToken
        do {
            token = try AccessToken.load()
        } catch {
            serverState = .failed(error.localizedDescription)
            return
        }
        let server = MCPServer(engine: engine, token: token, port: mcpPort)
        server.http.onStateChange = { [weak self] state in
            Task { @MainActor in self?.serverState = state }
        }
        self.server = server
        server.start()
    }

    // MARK: - Scanning

    func startScan(_ path: String) {
        do {
            scanError = nil
            try engine.startScan(path: path)
        } catch {
            scanError = error.localizedDescription
        }
    }

    func chooseFolderAndScan() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan"
        panel.message = "Choose a folder to scan"
        if panel.runModal() == .OK, let url = panel.url {
            startScan(url.path)
        }
    }

    func rescan() {
        guard let root = index?.rootPath else { return }
        startScan(root)
    }

    func cancelScan() {
        engine.cancelScan()
    }

    /// Estimated share of the scan that is done, when scanning a whole volume. Nil when unknown.
    var scanFraction: Double? {
        guard let volume = scanningVolume, let root = scanningRoot, root == volume.mountPath, volume.used > 0 else { return nil }
        return min(Double(progress.bytes) / Double(volume.used), 0.99)
    }

    private func handle(_ event: DiskEngine.Event) {
        switch event {
        case .scanChanged:
            syncScanState()
        case .indexMutated:
            refreshFolder()
        case .stagedChanged(let byAgent):
            staged = engine.queue.items
            if byAgent {
                newAgentProposals += 1
                NSApp.requestUserAttention(.informationalRequest)
            }
            if staged.isEmpty { newAgentProposals = 0 }
        case .reveal(let path):
            reveal(path: path)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func syncScanState() {
        let status = engine.status()
        phase = status.phase
        scanError = status.error
        if status.phase == .scanning {
            scanningRoot = status.rootPath
            scanningVolume = status.rootPath.flatMap(VolumeInfo.forPath)
            progress = status.progress
            if progressTimer == nil {
                progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.phase == .scanning else { return }
                        self.progress = self.engine.status().progress
                    }
                }
            }
        } else {
            progressTimer?.invalidate()
            progressTimer = nil
            scanningRoot = nil
        }
        let current = engine.index
        if current !== index {
            index = current
            volume = current.flatMap { VolumeInfo.forPath($0.rootPath) }
            backStack = []
            forwardStack = []
            showStart = false
            showAllChildren = false
            hover = nil
            show(ScanIndex.rootID)
        }
    }

    // MARK: - Navigation

    private func show(_ id: NodeID) {
        guard let index else {
            folder = nil
            return
        }
        let limit = showAllChildren ? 5000 : Self.childLimit
        let page = index.children(of: id, limit: limit)
        let segments = index.sunburst(root: id, maxDepth: SunburstGeometry.maxDepth, minFraction: 0.0016)
        var spans: [NodeID: SunburstSegment] = [:]
        for s in segments where s.depth == 1 && !s.isAggregate { spans[s.node] = s }
        let chain = index.ancestors(of: id)
        folder = FolderSnapshot(
            info: index.info(id),
            path: index.path(of: id),
            crumbs: chain.map { Crumb(id: $0.id, name: $0.id == ScanIndex.rootID ? rootDisplayName : $0.name) },
            children: page.items,
            totalChildren: page.total,
            remainingSize: page.remainingSize,
            segments: segments,
            spans: spans
        )
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
    }

    var rootDisplayName: String {
        guard let index else { return "" }
        if let volume, volume.mountPath == index.rootPath { return volume.name }
        return (index.rootPath as NSString).lastPathComponent
    }

    func refreshFolder() {
        guard let folder else { return }
        show(folder.info.id)
    }

    func navigate(to id: NodeID) {
        guard let folder, id != folder.info.id else {
            showStart = false
            return
        }
        backStack.append(folder.info.id)
        forwardStack = []
        showAllChildren = false
        hover = nil
        showStart = false
        show(id)
    }

    func goBack() {
        guard let folder, let previous = backStack.popLast() else { return }
        forwardStack.append(folder.info.id)
        showAllChildren = false
        hover = nil
        show(previous)
    }

    func goForward() {
        guard let folder, let next = forwardStack.popLast() else { return }
        backStack.append(folder.info.id)
        showAllChildren = false
        hover = nil
        show(next)
    }

    func goUp() {
        guard let index, let folder, let parent = index.parent(of: folder.info.id) else { return }
        navigate(to: parent)
    }

    func toggleShowAll() {
        showAllChildren.toggle()
        refreshFolder()
    }

    /// Opens the chart on a folder, or on the folder that holds a file.
    func reveal(path: String) {
        guard let index, let id = index.lookup(path: path) else { return }
        let info = index.info(id)
        let target = info.isDirectory ? id : (index.parent(of: id) ?? ScanIndex.rootID)
        navigate(to: target)
        if !info.isDirectory { hover = .row(id) }
    }

    // MARK: - Hover

    /// The first-ring item that the pointer is over, directly or through one of its descendants.
    var highlightedChild: NodeID? {
        switch hover {
        case .row(let id): return id
        case .segment(let s):
            if s.depth == 1 { return s.isAggregate ? nil : s.node }
            let mid = (s.start + s.end) / 2
            return folder?.spans.values.first { $0.start <= mid && mid < $0.end }?.node
        default: return nil
        }
    }

    func path(of id: NodeID) -> String? {
        index?.path(of: id)
    }

    // MARK: - Deletion queue

    func stage(paths: [String]) {
        for path in paths {
            let outcome = engine.stage(path: path, reason: nil, source: .user)
            if outcome.status == .rejected {
                scanError = "\((outcome.path as NSString).lastPathComponent): \(outcome.message ?? "cannot be deleted")"
            }
        }
        staged = engine.queue.items
    }

    func stage(node id: NodeID) {
        guard let path = path(of: id) else { return }
        stage(paths: [path])
    }

    func unstage(_ paths: [String]) {
        engine.unstage(paths: paths, source: .user)
        staged = engine.queue.items
    }

    func isStaged(_ path: String) -> Bool {
        staged.contains { $0.path == path }
    }

    var stagedSize: Int64 { staged.reduce(0) { $0 + $1.size } }

    /// Moves exactly the items the user confirmed to the Trash, not whatever is queued by now.
    func trash(_ confirmed: [StagedItem]) {
        guard !isTrashing, !confirmed.isEmpty else { return }
        isTrashing = true
        let engine = self.engine
        Task.detached(priority: .userInitiated) {
            let outcomes = engine.trashStaged(paths: confirmed.map(\.path))
            await MainActor.run {
                self.isTrashing = false
                self.staged = engine.queue.items
                if self.staged.isEmpty { self.newAgentProposals = 0 }
                let moved = outcomes.filter(\.succeeded)
                self.trashReport = TrashReport(
                    moved: moved.count,
                    freed: moved.reduce(0) { $0 + $1.size },
                    failures: outcomes.filter { !$0.succeeded }
                )
                if self.staged.isEmpty { self.showReview = false }
            }
        }
    }

    // MARK: - System

    func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Asks Finder to empty the Trash, which is what actually frees the space.
    func emptyTrash() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "tell application \"Finder\" to empty trash"]
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.terminationHandler = { [weak self] finished in
            let message = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            Task { @MainActor in
                guard let self else { return }
                if finished.terminationStatus != 0 {
                    self.scanError = "Could not empty the Trash: \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
                }
                self.volume = self.index.flatMap { VolumeInfo.forPath($0.rootPath) }
            }
        }
        do {
            try process.run()
        } catch {
            scanError = "Could not empty the Trash: \(error.localizedDescription)"
        }
    }
}

func sizeText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func dateText(_ date: Date?) -> String {
    guard let date else { return "unknown" }
    return date.formatted(date: .abbreviated, time: .omitted)
}
