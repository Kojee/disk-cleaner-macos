import AppKit
import DiskCleanerKit
import SwiftUI

/// The first screen: pick a disk or a folder to scan. Also shows a scan in progress.
struct StartView: View {
    @EnvironmentObject private var model: AppModel
    @State private var volumes: [VolumeInfo] = []

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            VStack(spacing: 10) {
                ForEach(volumes, id: \.mountPath) { volume in
                    row(
                        icon: NSWorkspace.shared.icon(forFile: volume.mountPath),
                        title: volume.name,
                        detail: "\(sizeText(volume.used)) used of \(sizeText(volume.total)) · \(sizeText(volume.available)) free",
                        usedFraction: volume.total > 0 ? Double(volume.used) / Double(volume.total) : nil,
                        path: volume.mountPath
                    )
                }
                row(
                    icon: NSWorkspace.shared.icon(forFile: NSHomeDirectory()),
                    title: "Home Folder",
                    detail: NSHomeDirectory(),
                    usedFraction: nil,
                    path: NSHomeDirectory()
                )
            }
            .frame(maxWidth: 640)

            HStack {
                Button("Scan Folder…") { model.chooseFolderAndScan() }
                    .disabled(model.phase == .scanning)
                Spacer()
                if model.index != nil, model.phase != .scanning {
                    Button("Back to \(model.rootDisplayName)") { model.showStart = false }
                }
            }
            .frame(maxWidth: 640)
            .padding(.top, 18)

            if let error = model.scanError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Palette.danger)
                    .padding(.top, 14)
                    .frame(maxWidth: 640, alignment: .leading)
            }
            Spacer(minLength: 20)
        }
        .padding(.horizontal, 30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear(perform: loadVolumes)
    }

    private func loadVolumes() {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        volumes = urls.compactMap { VolumeInfo.forPath($0.path) }.filter { $0.total > 0 }
    }

    private func row(icon: NSImage, title: String, detail: String, usedFraction: Double?, path: String) -> some View {
        let scanningThis = model.phase == .scanning && model.scanningRoot == (resolvedPath(path) ?? path)
        return HStack(spacing: 14) {
            Image(nsImage: icon).resizable().frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3).foregroundStyle(Palette.textPrimary)
                if scanningThis {
                    Text(scanDetail).font(.callout).foregroundStyle(Palette.textSecondary).monospacedDigit().lineLimit(1)
                } else {
                    Text(detail).font(.callout).foregroundStyle(Palette.textSecondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 16)
            if scanningThis {
                Group {
                    if let fraction = model.scanFraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                .frame(width: 150)
                Button("Cancel") { model.cancelScan() }
            } else {
                if let usedFraction {
                    ProgressView(value: usedFraction).frame(width: 150).tint(usedFraction > 0.9 ? Palette.danger : Palette.accent)
                }
                Button("Scan") { model.startScan(path) }
                    .disabled(model.phase == .scanning)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
    }

    private var scanDetail: String {
        "Scanning… \(model.progress.files.formatted()) files · \(sizeText(model.progress.bytes))"
    }
}

/// Shown over the chart while a rescan or a scan of another folder is running.
struct ScanningOverlay: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Text("Scanning \(model.scanningRoot ?? "")")
                .font(.title3)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Group {
                if let fraction = model.scanFraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            .frame(width: 320)
            Text("\(model.progress.files.formatted()) files · \(sizeText(model.progress.bytes))")
                .monospacedDigit()
                .foregroundStyle(Palette.textSecondary)
            Text(model.progress.currentPath)
                .font(.caption)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(width: 420)
            Button("Cancel") { model.cancelScan() }
        }
        .padding(28)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.4), radius: 30)
    }
}
