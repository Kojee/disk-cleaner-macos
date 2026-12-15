import DiskCleanerKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DevSnapshot.install()
    }
}

/// Development aid. Started with `--snapshot /path/file.png`, the app writes a picture of
/// each of its windows to that file whenever it receives SIGUSR1. It draws its own views,
/// so no screen-recording permission is involved.
enum DevSnapshot {
    private static var source: DispatchSourceSignal?

    static func install() {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--snapshot"), flag + 1 < arguments.count else { return }
        let path = arguments[flag + 1]
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { write(to: path) }
        source.resume()
        self.source = source

        // SIGUSR2 opens the review sheet, so that it can be pictured too.
        signal(SIGUSR2, SIG_IGN)
        let review = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        review.setEventHandler {
            NotificationCenter.default.post(name: reviewRequested, object: nil)
        }
        review.resume()
        reviewSource = review
    }

    private static var reviewSource: DispatchSourceSignal?
    static let reviewRequested = Notification.Name("DevSnapshot.reviewRequested")

    private static func write(to path: String) {
        var windows = NSApp.windows.filter { $0.isVisible && $0.contentView != nil }
        for sheet in windows.compactMap(\.attachedSheet) where !windows.contains(sheet) { windows.append(sheet) }
        for (n, window) in windows.enumerated() {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let file = n == 0 ? path : path.replacingOccurrences(of: ".png", with: "-\(n).png")
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
        }
    }
}

@main
struct DiskCleanerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    @State private var confirmEmptyTrash = false

    var body: some Scene {
        Window("DiskCleaner", id: "main") {
            ContentView()
                .environmentObject(model)
                .confirmationDialog("Empty the Trash?", isPresented: $confirmEmptyTrash) {
                    Button("Empty Trash", role: .destructive) { model.emptyTrash() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Everything in the Trash is erased for good, including items you put there yourself. This cannot be undone.")
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Scan Folder…") { model.chooseFolderAndScan() }
                    .keyboardShortcut("o")
                Button("Scan Home Folder") { model.startScan(NSHomeDirectory()) }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Button("Rescan") { model.rescan() }
                    .keyboardShortcut("r")
                    .disabled(model.index == nil || model.phase == .scanning)
                Divider()
                Button("Review Deletion Queue…") { model.showReview = true }
                    .disabled(model.staged.isEmpty)
                Button("Empty Trash…") { confirmEmptyTrash = true }
            }
            CommandMenu("Go") {
                Button("Back") { model.goBack() }
                    .keyboardShortcut("[")
                    .disabled(!model.canGoBack)
                Button("Forward") { model.goForward() }
                    .keyboardShortcut("]")
                    .disabled(!model.canGoForward)
                Button("Enclosing Folder") { model.goUp() }
                    .keyboardShortcut(.upArrow)
                    .disabled(model.folder == nil || model.folder?.info.id == ScanIndex.rootID)
                Divider()
                Button("Locations") { model.showStart = true }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView().environmentObject(model)
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(AppModel.enabledKey) private var enabled = true
    @AppStorage(AppModel.portKey) private var port = Int(MCPServer.defaultPort)
    @State private var portText = ""
    @State private var confirmRegenerate = false

    var body: some View {
        Form {
            Section {
                Toggle("Let assistants connect (MCP server)", isOn: $enabled)
                    .onChange(of: enabled) { model.restartServer() }
                LabeledContent("Port") {
                    HStack {
                        TextField("", text: $portText)
                            .frame(width: 80)
                            .onSubmit(applyPort)
                        Button("Apply", action: applyPort)
                    }
                }
                LabeledContent("Status") { Text(status) }
                LabeledContent("Access token") {
                    HStack {
                        Button("Copy") { model.copyToken() }
                        Button("Regenerate…") { confirmRegenerate = true }
                    }
                }
            } footer: {
                Text("The server listens on this Mac only (127.0.0.1) and requires the access token. Assistants can browse the scan and propose deletions; only you can confirm them, in the deletion queue.\n\nRegister it with Claude Code:\n\(model.registerCommand)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section("Deletion log") {
                LabeledContent("File") {
                    Text(model.engine.auditLog.url.path).textSelection(.enabled).lineLimit(2)
                }
                Button("Show in Finder") { model.revealInFinder(model.engine.auditLog.url.path) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { portText = String(port) }
        .confirmationDialog("Regenerate the access token?", isPresented: $confirmRegenerate) {
            Button("Regenerate", role: .destructive) { model.regenerateToken() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Assistants that are registered now lose access until you register them again.")
        }
    }

    private var status: String {
        switch model.serverState {
        case .running(let port): return "Listening on port \(port)"
        case .failed(let reason): return reason
        case .starting: return "Starting…"
        case .stopped: return "Off"
        }
    }

    private func applyPort() {
        guard let value = Int(portText), (1024 ... 65535).contains(value) else {
            portText = String(port)
            return
        }
        port = value
        model.restartServer()
    }
}
