import DiskCleanerKit
import SwiftUI

/// The ring chart: the current folder in the middle, one ring per level of nesting.
struct SunburstView: View {
    @EnvironmentObject private var model: AppModel
    let folder: FolderSnapshot

    var body: some View {
        GeometryReader { proxy in
            let geometry = SunburstGeometry(size: proxy.size)
            ZStack {
                Canvas { context, _ in
                    draw(in: &context, geometry: geometry)
                }
                centerLabel(geometry)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): model.hover = target(at: point, geometry)
                case .ended: model.hover = nil
                }
            }
            .gesture(SpatialTapGesture().onEnded { value in
                activate(target(at: value.location, geometry))
            })
            .contextMenu { contextMenu }
        }
        .overlay(alignment: .topLeading) { caption }
        .overlay {
            if folder.info.allocSize <= 0 {
                Text("This folder is empty")
                    .foregroundStyle(Palette.textSecondary)
                    .offset(y: 120)
            }
        }
    }

    // MARK: Drawing

    private var highlighted: SunburstSegment? {
        switch model.hover {
        case .segment(let s): return s
        case .row(let id): return folder.spans[id]
        default: return nil
        }
    }

    private func draw(in context: inout GraphicsContext, geometry: SunburstGeometry) {
        for s in folder.segments {
            context.fill(geometry.path(for: s), with: .color(Palette.slice(s)))
        }
        if let s = highlighted {
            let path = geometry.path(for: s)
            context.fill(path, with: .color(Palette.slice(s, highlighted: true)))
            context.stroke(path, with: .color(.white.opacity(0.9)), lineWidth: 1.5)
        }
        let hole = Path(ellipseIn: CGRect(
            x: geometry.center.x - geometry.radii[0] + 2, y: geometry.center.y - geometry.radii[0] + 2,
            width: (geometry.radii[0] - 2) * 2, height: (geometry.radii[0] - 2) * 2
        ))
        context.fill(hole, with: .color(model.hover == .center && canGoUp ? Palette.raised : Palette.panel))
    }

    private var canGoUp: Bool { folder.info.id != ScanIndex.rootID }

    private func centerLabel(_ geometry: SunburstGeometry) -> some View {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.includesUnit = false
        let number = formatter.string(fromByteCount: folder.info.allocSize)
        formatter.includesUnit = true
        formatter.includesCount = false
        let unit = formatter.string(fromByteCount: folder.info.allocSize)
        let showUp = model.hover == .center && canGoUp
        return VStack(spacing: 0) {
            if showUp {
                Image(systemName: "arrow.up")
                    .font(.system(size: geometry.radii[0] * 0.42, weight: .medium))
                Text("Up").font(.system(size: geometry.radii[0] * 0.2))
            } else {
                Text(number).font(.system(size: geometry.radii[0] * 0.36, weight: .medium)).monospacedDigit()
                Text(unit).font(.system(size: geometry.radii[0] * 0.3))
            }
        }
        .foregroundStyle(Palette.textPrimary)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(width: geometry.radii[0] * 1.6)
        .position(geometry.center)
        .allowsHitTesting(false)
    }

    // MARK: Caption

    @ViewBuilder private var caption: some View {
        if case .segment(let s) = model.hover {
            VStack(alignment: .leading, spacing: 3) {
                if s.isAggregate {
                    captionTitle("\(s.itemCount.formatted()) small items", size: s.size, color: Palette.slice(s))
                    Text("in " + relativePath(of: s.node, includeSelf: true))
                        .font(.callout).foregroundStyle(Palette.textSecondary)
                } else if let info = model.index?.info(s.node) {
                    captionTitle(info.name, size: info.allocSize, color: Palette.slice(s))
                    Text(captionDetail(info, segment: s))
                        .font(.callout).foregroundStyle(Palette.textSecondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Palette.panel.opacity(0.94), in: RoundedRectangle(cornerRadius: 8))
            .padding(14)
            .frame(maxWidth: 460, alignment: .leading)
            .allowsHitTesting(false)
        }
    }

    private func captionTitle(_ name: String, size: Int64, color: Color) -> some View {
        HStack(spacing: 8) {
            Dot(color: color)
            Text(name).fontWeight(.medium).foregroundStyle(Palette.textPrimary)
            Text(sizeText(size)).foregroundStyle(Palette.textSecondary).monospacedDigit()
        }
        .font(.title3)
    }

    private func captionDetail(_ info: NodeInfo, segment: SunburstSegment) -> String {
        var parts: [String] = []
        if segment.depth > 1 { parts.append("in " + relativePath(of: info.id, includeSelf: false)) }
        if info.isDirectory { parts.append("\(info.fileCount.formatted()) files") }
        parts.append("edited \(dateText(info.modified))")
        return parts.joined(separator: " · ")
    }

    /// Path below the folder on screen, e.g. "Library/Caches".
    private func relativePath(of id: NodeID, includeSelf: Bool) -> String {
        guard var path = model.path(of: id) else { return "" }
        if !includeSelf { path = (path as NSString).deletingLastPathComponent }
        if path == folder.path { return folder.info.id == ScanIndex.rootID ? model.rootDisplayName : folder.info.name }
        let prefix = folder.path == "/" ? "/" : folder.path + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    // MARK: Interaction

    private func target(at point: CGPoint, _ geometry: SunburstGeometry) -> HoverTarget? {
        guard let (ring, fraction) = geometry.locate(point) else { return nil }
        if ring == 0 { return .center }
        return folder.segments.first { $0.depth == ring && $0.start <= fraction && fraction < $0.end }.map(HoverTarget.segment)
    }

    private func activate(_ target: HoverTarget?) {
        switch target {
        case .center:
            model.goUp()
        case .segment(let s):
            if s.isAggregate || s.isDirectory {
                model.navigate(to: s.node)
            } else if let parent = model.index?.parent(of: s.node) {
                model.navigate(to: parent)
            }
        default:
            break
        }
    }

    @ViewBuilder private var contextMenu: some View {
        if case .segment(let s) = model.hover, !s.isAggregate, let path = model.path(of: s.node) {
            ItemMenu(path: path, node: s.node, isDirectory: s.isDirectory)
        }
    }
}

/// The actions offered on any file or folder, from the chart or from the list.
struct ItemMenu: View {
    @EnvironmentObject private var model: AppModel
    let path: String
    let node: NodeID
    let isDirectory: Bool

    var body: some View {
        if model.isStaged(path) {
            Button("Remove from Deletion Queue") { model.unstage([path]) }
        } else {
            Button("Add to Deletion Queue") { model.stage(paths: [path]) }
        }
        Divider()
        if isDirectory {
            Button("Open in Chart") { model.navigate(to: node) }
        }
        Button("Reveal in Finder") { model.revealInFinder(path) }
        Button("Copy Path") { model.copyToPasteboard(path) }
    }
}
