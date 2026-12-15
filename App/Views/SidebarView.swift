import DiskCleanerKit
import SwiftUI

/// The legend of the chart: the current folder's contents, largest first.
struct SidebarView: View {
    @EnvironmentObject private var model: AppModel
    let folder: FolderSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Palette.line)
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(folder.children) { child in
                        ChildRow(child: child, color: color(of: child), highlighted: model.highlightedChild == child.id)
                    }
                    if folder.totalChildren > folder.children.count {
                        moreRow
                    }
                    if folder.children.isEmpty {
                        Text("Nothing in this folder")
                            .foregroundStyle(Palette.textTertiary)
                            .padding(.top, 24)
                    }
                }
                .padding(.vertical, 6)
            }
            if let volume = model.volume, folder.info.id == ScanIndex.rootID, let index = model.index, volume.mountPath == index.rootPath {
                Divider().overlay(Palette.line)
                volumeRows(volume)
            }
            if let index = model.index, index.unreadableCount > 0 {
                Divider().overlay(Palette.line)
                accessNotice(index.unreadableCount)
            }
        }
        .frame(width: 330)
        .background(Palette.panel.opacity(0.45))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(folder.info.id == ScanIndex.rootID ? model.rootDisplayName : folder.info.name)
                    .font(.title2.weight(.medium))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 12)
                Text(sizeText(folder.info.allocSize))
                    .font(.title2)
                    .monospacedDigit()
                    .foregroundStyle(Palette.textPrimary)
            }
            Text("\(folder.info.fileCount.formatted()) files · \(folder.path)")
                .font(.caption)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(folder.path)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contextMenu {
            if folder.info.id != ScanIndex.rootID {
                ItemMenu(path: folder.path, node: folder.info.id, isDirectory: true)
            } else {
                Button("Reveal in Finder") { model.revealInFinder(folder.path) }
            }
        }
    }

    private func color(of child: NodeInfo) -> Color {
        if let s = folder.spans[child.id] { return Palette.slice(s) }
        return Color(white: 0.30)
    }

    private var moreRow: some View {
        Button {
            model.toggleShowAll()
        } label: {
            HStack(spacing: 10) {
                Dot(color: Color(white: 0.30))
                Text("\((folder.totalChildren - folder.children.count).formatted()) more items…")
                Spacer()
                Text(sizeText(folder.remainingSize)).monospacedDigit()
            }
            .foregroundStyle(Palette.textSecondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show them all")
    }

    private func volumeRows(_ volume: VolumeInfo) -> some View {
        let hidden = volume.used - folder.info.allocSize
        let purgeable = volume.availableWithPurgeable - volume.available
        return VStack(spacing: 5) {
            if hidden > 50_000_000 {
                infoRow("Not scanned", hidden, color: Color(red: 0.62, green: 0.36, blue: 0.72))
                    .help("Used space outside this scan: other system volumes, local snapshots, the Trash, and folders this app is not allowed to read.")
            }
            infoRow("Available", volume.available, color: Color(white: 0.85))
            if purgeable > 50_000_000 {
                infoRow("Purgeable", purgeable, color: Color(white: 0.5))
                    .help("Extra space macOS can reclaim on demand by discarding caches and snapshots.")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func infoRow(_ label: String, _ size: Int64, color: Color) -> some View {
        HStack(spacing: 10) {
            Dot(color: color)
            Text(label)
            Spacer()
            Text(sizeText(size)).monospacedDigit()
        }
        .foregroundStyle(Palette.textSecondary)
    }

    private func accessNotice(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(count.formatted()) folders could not be read", systemImage: "lock.fill")
                .foregroundStyle(Palette.textPrimary)
            Text("Their size is missing from the totals. Allow Full Disk Access for DiskCleaner, then rescan.")
                .font(.caption)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Privacy Settings…") { model.openFullDiskAccessSettings() }
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ChildRow: View {
    @EnvironmentObject private var model: AppModel
    let child: NodeInfo
    let color: Color
    let highlighted: Bool

    private var path: String { model.path(of: child.id) ?? "" }

    var body: some View {
        HStack(spacing: 10) {
            Dot(color: color)
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 14)
            Text(child.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(Palette.textPrimary)
            if model.isStaged(path) {
                Image(systemName: "trash.fill")
                    .font(.caption2)
                    .foregroundStyle(Palette.danger)
                    .help("In the deletion queue")
            }
            Spacer(minLength: 8)
            Text(note ?? sizeText(child.allocSize))
                .monospacedDigit()
                .foregroundStyle(note == nil ? Palette.textPrimary : Palette.textTertiary)
        }
        .font(.system(size: 14))
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .background(highlighted ? Palette.raised : .clear)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                model.hover = .row(child.id)
            } else if model.hover == .row(child.id) {
                model.hover = nil
            }
        }
        .onTapGesture {
            if child.isDirectory { model.navigate(to: child.id) }
        }
        .contextMenu { ItemMenu(path: path, node: child.id, isDirectory: child.isDirectory) }
        .draggable(path)
        .help(tooltip)
    }

    private var icon: String {
        if child.flags.contains(.unreadable) { return "lock" }
        if child.flags.contains(.symlink) { return "arrow.up.right" }
        return child.isDirectory ? "folder" : "doc"
    }

    private var note: String? {
        if child.flags.contains(.unreadable) { return "no access" }
        if child.flags.contains(.skipped) { return "not scanned" }
        return nil
    }

    private var tooltip: String {
        var lines = [child.name]
        if child.isDirectory { lines.append("\(child.fileCount.formatted()) files") }
        lines.append("Created \(dateText(child.created))")
        lines.append("Edited \(dateText(child.modified))")
        if child.flags.contains(.skipped) { lines.append("Not scanned: on another volume, or stored only in the cloud.") }
        if child.flags.contains(.hardLinkDuplicate) { lines.append("Hard link to a file counted elsewhere.") }
        return lines.joined(separator: "\n")
    }
}
