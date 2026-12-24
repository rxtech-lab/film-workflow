import SwiftUI
import VideoEditorCore
import VideoEditorUI

/// A project's current output, with the same poster and timing as its footage.
struct LibraryItemCard: View {
    let row: LibraryRow
    let footage: FootageCell?
    let payload: FootageDragPayload?
    let isSelected: Bool
    var player: FootagePlayer?
    var onSkim: (Double?) -> Void = { _ in }
    var onSeek: (Double) -> Void = { _ in }
    var onSelectLanguage: (String) -> Void = { _ in }
    var onAddLanguage: () -> Void = {}

    @Environment(BlenderWorkspace.self) private var blender: BlenderWorkspace?
    @State private var loadedDuration: TimeInterval?

    private var duration: TimeInterval? { footage?.duration ?? loadedDuration }

    private var dragItem: FootageDragItem? {
        guard var item = payload?.item else { return nil }
        item.duration = item.duration ?? duration
        return item
    }

    @ViewBuilder
    var body: some View {
        if let item = dragItem {
            content.timelineDraggable(item, thumbnailURL: payload?.thumbnailURL) { provider in
                provider.register(LibraryDragToken(item: row.id))
            }
        } else {
            content.draggable(LibraryDragToken(item: row.id))
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 5) {
            Group {
                if let footage {
                    FootageFilmstrip(cell: footage, duration: duration, isSelected: isSelected,
                                     player: player, onSkim: onSkim, onSeek: onSeek)
                } else {
                    FootageThumbnail(thumbnailURL: nil, icon: row.id.kind.systemImage,
                                     duration: nil, isSelected: isSelected)
                        .frame(width: FilmstripLayout.posterWidth, height: FilmstripLayout.height)
                }
            }
            .overlay(alignment: .topLeading) {
                if row.is3DFilm {
                    BlenderBadge().padding(4).allowsHitTesting(false)
                } else if row.versions.count > 1 {
                    Label("\(row.versions.count)", systemImage: "square.stack")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(4)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                        .help("\(row.versions.count) versions")
                }
            }
            .overlay(alignment: .topTrailing) {
                if row.supportsTranslation {
                    languageBadgeMenu
                        .padding(4)
                }
            }
            Text(row.name)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            HStack(spacing: 4) {
                if row.is3DFilm, let blender, let asset = blender.assets[row.id.id] {
                    let status = blender.status(asset)
                    Text(status).font(.caption2.weight(.medium))
                        .foregroundStyle(status == "Ready" ? Color.secondary : Color.orange)
                        .lineLimit(1).help(status)
                } else {
                    Label(row.id.kind.displayName, systemImage: row.id.kind.systemImage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if row.supportsTranslation, !row.supportedLanguages.isEmpty {
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(row.activeLanguage.isEmpty
                         ? "\(row.supportedLanguages.count + 1) langs"
                         : ProjectLanguageBadge.shortCode(row.activeLanguage))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(row.activeLanguage.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.accentColor))
                        .lineLimit(1)
                }
            }
            if row.is3DFilm, let asset = blender?.assets[row.id.id], let format = sceneFormat(asset) {
                Text(format)
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .frame(minWidth: 0,
               idealWidth: ceil(FilmstripLayout.preferredWidth(duration: duration,
                   isTemporal: footage?.previewSource?.isTemporal == true, is3DFilm: footage?.is3DFilm == true)),
               maxWidth: .infinity, alignment: .leading)
        .padding(5)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([row.name, row.is3DFilm ? String(localized: "3D Film") : nil,
                             duration.map(DurationLabel.short)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : [.isButton])
        .accessibilityIdentifier("library.item.\(row.id.id.uuidString)")
        .help("\(row.name)\n\(row.subtitle)")
        .task(id: footage) {
            loadedDuration = nil
            guard let footage, footage.duration == nil,
                  footage.kind == .audio || footage.kind == .video,
                  let url = footage.mediaURL else { return }
            let result = await MediaDurationCache.duration(of: url)
            guard !Task.isCancelled else { return }
            loadedDuration = result
        }
    }

    private func sceneFormat(_ asset: ImportedAsset) -> String? {
        if let fps = asset.realityFrameRate {
            return "\(asset.width)×\(asset.height) · \(fps) fps"
        }
        guard let link = asset.blenderLink, let scene = link.movie?.scene ?? link.scene else { return nil }
        let rate = scene.fps / Double(max(1, scene.step))
        return "\(scene.width)×\(scene.height) · \(rate.formatted(.number.precision(.fractionLength(0...3)))) fps"
    }

    private var languageBadgeMenu: some View {
        let pendingSet = Set(row.pendingLanguages)
        let readyLanguages = row.supportedLanguages.filter { !pendingSet.contains($0) }
        return Menu {
            Section("Language") {
                Toggle(isOn: Binding(
                    get: { row.activeLanguage.isEmpty },
                    set: { if $0 { onSelectLanguage("") } }
                )) {
                    Text(ProjectLanguageBadge.displayName("", sourceLanguage: row.sourceLanguage))
                }
                ForEach(readyLanguages, id: \.self) { code in
                    Toggle(isOn: Binding(
                        get: { row.activeLanguage == code },
                        set: { if $0 { onSelectLanguage(code) } }
                    )) {
                        Text(CaptionTranslationAvailability.displayName(code))
                    }
                }
                ForEach(row.pendingLanguages, id: \.self) { code in
                    Button {} label: {
                        Text("\(CaptionTranslationAvailability.displayName(code)) (Translating…)")
                    }
                    .disabled(true)
                }
            }
            Divider()
            Button {
                onAddLanguage()
            } label: {
                Label("Add Language…", systemImage: "plus")
            }
        } label: {
            HStack(spacing: 3) {
                if !row.pendingLanguages.isEmpty {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 10, height: 10)
                } else {
                    Image(systemName: "globe")
                        .font(.system(size: 9, weight: .semibold))
                }
                if !row.activeLanguage.isEmpty {
                    Text(ProjectLanguageBadge.shortCode(row.activeLanguage))
                        .font(.system(size: 9, weight: .semibold))
                } else if !row.supportedLanguages.isEmpty {
                    Text("\(row.supportedLanguages.count + 1)")
                        .font(.system(size: 9, weight: .semibold))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(
                (row.activeLanguage.isEmpty ? Color.black.opacity(0.65) : Color.accentColor.opacity(0.85)),
                in: RoundedRectangle(cornerRadius: 4)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityIdentifier("library.item.language.\(row.id.id.uuidString)")
        .help(languageTooltip)
    }

    private var languageTooltip: String {
        let pendingSet = Set(row.pendingLanguages)
        var all = [ProjectLanguageBadge.displayName("", sourceLanguage: row.sourceLanguage)]
        all += row.supportedLanguages.filter { !pendingSet.contains($0) }.map { CaptionTranslationAvailability.displayName($0) }
        all += row.pendingLanguages.map { "\(CaptionTranslationAvailability.displayName($0)) (Translating…)" }
        return "Languages: \(all.joined(separator: ", "))\nClick to switch or add a language"
    }
}
