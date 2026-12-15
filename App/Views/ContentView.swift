import DiskCleanerKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    private var showingChart: Bool { model.folder != nil && !model.showStart }

    var body: some View {
        VStack(spacing: 0) {
            HeaderBar()
            Divider().overlay(Palette.line)
            ZStack {
                if showingChart, let folder = model.folder {
                    HStack(spacing: 0) {
                        SunburstView(folder: folder)
                            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                        Divider().overlay(Palette.line)
                        SidebarView(folder: folder)
                    }
                    .overlay(alignment: .bottomLeading) { errorBanner }
                    if model.phase == .scanning {
                        Palette.background.opacity(0.75)
                        ScanningOverlay()
                    }
                } else {
                    StartView()
                }
            }
            Divider().overlay(Palette.line)
            QueueBar()
        }
        .background(Palette.background)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 900, minHeight: 600)
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: DevSnapshot.reviewRequested)) { _ in
            model.showReview = !model.staged.isEmpty
        }
        .sheet(isPresented: $model.showReview) {
            ReviewSheet().environmentObject(model)
        }
        .alert(item: $model.trashReport) { report in
            Alert(title: Text(reportTitle(report)), message: Text(reportMessage(report)), dismissButton: .default(Text("OK")))
        }
    }

    @ViewBuilder private var errorBanner: some View {
        if let error = model.scanError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.danger)
                Text(error).foregroundStyle(Palette.textPrimary).lineLimit(2)
                Button {
                    model.scanError = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8))
            .padding(14)
        }
    }

    private func reportTitle(_ report: TrashReport) -> String {
        if report.moved == 0 { return "Nothing was moved to the Trash" }
        return "Moved \(report.moved) \(report.moved == 1 ? "item" : "items") to the Trash (\(sizeText(report.freed)))"
    }

    private func reportMessage(_ report: TrashReport) -> String {
        var lines: [String] = []
        if report.moved > 0 { lines.append("Empty the Trash to free the space (File > Empty Trash…).") }
        if !report.failures.isEmpty {
            lines.append("\(report.failures.count) could not be moved:")
            for failure in report.failures.prefix(6) {
                lines.append("• \((failure.path as NSString).lastPathComponent): \(failure.error ?? "unknown error")")
            }
            if report.failures.count > 6 { lines.append("…and \(report.failures.count - 6) more. See the deletion log.") }
        }
        return lines.joined(separator: "\n")
    }
}

/// Back, forward and the path to the folder on screen. Sits in the title bar area.
private struct HeaderBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                navButton("chevron.left", enabled: model.canGoBack && !model.showStart, help: "Back") { model.goBack() }
                navButton("chevron.right", enabled: model.canGoForward && !model.showStart, help: "Forward") { model.goForward() }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    crumb("Locations", current: model.folder == nil || model.showStart) { model.showStart = true }
                    if let folder = model.folder, !model.showStart {
                        ForEach(folder.crumbs) { item in
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Palette.textTertiary)
                            crumb(item.name, current: item.id == folder.info.id) { model.navigate(to: item.id) }
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            if model.folder != nil, !model.showStart {
                Button {
                    model.rescan()
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.textSecondary)
                .disabled(model.phase == .scanning)
                .help("Scan this disk or folder again")
            }
        }
        .padding(.leading, 84)
        .padding(.trailing, 16)
        .padding(.top, 1)
        .frame(height: 38)
        .background(Palette.background)
    }

    private func navButton(_ symbol: String, enabled: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Palette.textPrimary : Palette.textTertiary)
        .disabled(!enabled)
        .help(help)
    }

    private func crumb(_ name: String, current: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name)
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(current ? Palette.raised : Palette.panel, in: RoundedRectangle(cornerRadius: 5))
                .foregroundStyle(current ? Palette.textPrimary : Palette.textSecondary)
        }
        .buttonStyle(.plain)
    }
}
