import DiskCleanerKit
import SwiftUI

/// The strip along the bottom of the window. Drop items here, or let the assistant propose them.
struct QueueBar: View {
    @EnvironmentObject private var model: AppModel
    @State private var isTargeted = false

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(model.staged.isEmpty ? Color.clear : Palette.danger.opacity(0.85))
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        isTargeted ? Palette.accent : (model.staged.isEmpty ? Palette.textTertiary : Color.clear),
                        style: StrokeStyle(lineWidth: 1.5, dash: model.staged.isEmpty ? [5, 4] : [])
                    )
                Image(systemName: model.staged.isEmpty ? "tray.and.arrow.down" : "trash.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(model.staged.isEmpty ? Palette.textTertiary : Color.white)
            }
            .frame(width: 44, height: 44)

            if model.staged.isEmpty {
                Text("Drop files and folders here to queue them for deletion")
                    .foregroundStyle(Palette.textTertiary)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(model.staged.count) \(model.staged.count == 1 ? "item" : "items") queued · \(sizeText(model.stagedSize))")
                        .foregroundStyle(Palette.textPrimary)
                    if model.newAgentProposals > 0 {
                        Label("Your assistant proposed items. Review them before deleting.", systemImage: "sparkles")
                            .font(.caption)
                            .foregroundStyle(Palette.agent)
                    } else {
                        Text("Nothing is deleted until you confirm.")
                            .font(.caption)
                            .foregroundStyle(Palette.textTertiary)
                    }
                }
            }
            Spacer()
            ServerBadge()
            if !model.staged.isEmpty {
                Button("Review and Delete…") { model.showReview = true }
                    .keyboardShortcut(.delete, modifiers: [.command])
                    .controlSize(.large)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(isTargeted ? Palette.raised : Palette.panel)
        .dropDestination(for: String.self) { paths, _ in
            model.stage(paths: paths.filter { $0.hasPrefix("/") })
            return true
        } isTargeted: { isTargeted = $0 }
    }
}

/// Shows whether the MCP server is reachable, and hands out the command to connect to it.
struct ServerBadge: View {
    @EnvironmentObject private var model: AppModel
    @State private var copied = false

    var body: some View {
        Button {
            model.copyToPasteboard(model.registerCommand)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
        } label: {
            HStack(spacing: 6) {
                Dot(color: color, size: 7)
                Text(copied ? "Command copied" : label)
            }
            .font(.caption)
            .foregroundStyle(Palette.textSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Palette.raised.opacity(0.6), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var color: Color {
        switch model.serverState {
        case .running: return Color(red: 0.35, green: 0.85, blue: 0.5)
        case .failed: return Palette.danger
        default: return Palette.textTertiary
        }
    }

    private var label: String {
        switch model.serverState {
        case .running(let port): return "MCP on port \(port)"
        case .failed: return "MCP unavailable"
        case .starting: return "MCP starting"
        case .stopped: return "MCP off"
        }
    }

    private var help: String {
        switch model.serverState {
        case .running: return "Assistants can connect at \(model.mcpURL).\nClick to copy the command that registers it with Claude Code."
        case .failed(let reason): return "\(reason)\nSee Settings."
        default: return "The MCP server is not running. Turn it on in Settings."
        }
    }
}

/// The review sheet: the only place from which anything is deleted.
struct ReviewSheet: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirming = false
    /// What the user is being asked about. The queue can grow while the question is open.
    @State private var confirmed: [StagedItem] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Review before deleting").font(.title2.weight(.semibold))
                Text("These items will be moved to the Trash. Space is freed once the Trash is emptied.")
                    .foregroundStyle(.secondary)
            }
            .padding(20)

            Divider()
            List {
                ForEach(model.staged) { item in
                    StagedRow(item: item)
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 220)
            Divider()

            HStack {
                Button("Remove All") { model.unstage(model.staged.map(\.path)) }
                    .disabled(model.isTrashing)
                Spacer()
                if model.isTrashing { ProgressView().controlSize(.small) }
                Button("Close") { model.showReview = false }
                    .keyboardShortcut(.cancelAction)
                Button("Move \(model.staged.count) \(model.staged.count == 1 ? "Item" : "Items") to Trash (\(sizeText(model.stagedSize)))", role: .destructive) {
                    confirmed = model.staged
                    confirming = true
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(model.staged.isEmpty || model.isTrashing)
            }
            .padding(16)
        }
        .frame(width: 720, height: 520)
        .confirmationDialog(
            "Move \(confirmed.count) \(confirmed.count == 1 ? "item" : "items") (\(sizeText(confirmed.reduce(0) { $0 + $1.size }))) to the Trash?",
            isPresented: $confirming
        ) {
            Button("Move to Trash", role: .destructive) { model.trash(confirmed) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can put them back from the Trash until you empty it.")
        }
        .onAppear { model.newAgentProposals = 0 }
    }
}

private struct StagedRow: View {
    @EnvironmentObject private var model: AppModel
    let item: StagedItem

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text((item.path as NSString).lastPathComponent).fontWeight(.medium).lineLimit(1)
                    if item.source == .agent {
                        Text("proposed by assistant")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Palette.agent.opacity(0.25), in: Capsule())
                    }
                }
                Text((item.path as NSString).deletingLastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let reason = item.reason, !reason.isEmpty {
                    Text(reason).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(item.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            Text(sizeText(item.size)).monospacedDigit()
            Button {
                model.revealInFinder(item.path)
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Reveal in Finder")
            Button {
                model.unstage([item.path])
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .help("Keep this item: remove it from the deletion queue")
        }
        .padding(.vertical, 4)
    }
}
