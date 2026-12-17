import AppKit
import ImageIO
import QKCore
import SwiftUI
import UniformTypeIdentifiers

@available(macOS 26, *)
struct TFTScreenView: View {
    @ObservedObject var device: WiredDeviceModel
    @Binding var tab: ConfigurationWindow.ScreenTab
    @Binding var clockDraft: ScreenFormatView.SnapshotDraft?

    @Environment(\.locale) private var locale
    @State private var library: ScreenLibrary.Snapshot?
    @State private var image: NSImage?
    @State private var slot: ScreenSlot = .one
    @State private var busy = false
    @State private var importing = false
    @State private var confirmingDeletion = false
    @State private var errorMessage: String?
    @State private var showingError = false

    private var assetsLocked: Bool { busy || device.screenState.isUploading }

    private var selectedAsset: ScreenLibrary.Entry? {
        guard let library else { return nil }
        return library.assets.first { $0.id == library.selectedID }
    }

    var body: some View {
        let snapshotID = device.state.snapshotID
        VStack(spacing: 0) {
            if let reason = device.screenRestartReason {
                restartNotice(reason)
            }

            switch tab {
            case .library: libraryView
            case .clock:
                ScreenFormatView(formats: device.displayFormats,
                                 snapshotID: snapshotID, live: device.screenState, canSync: device.canWriteScreen,
                                 sync: { intent in
                                     if let snapshotID {
                                         device.syncScreenClock(intent, snapshotID: snapshotID)
                                     }
                                 }, edited: $clockDraft)
            }
        }
        .task {
            if library == nil { await updateLibrary { try $0.list() } }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.gif], onCompletion: importGIF)
        .alert(appLocalized("TFT 素材操作失败"), isPresented: $showingError) {
            Button(appLocalized("好"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func localized(_ key: String) -> String {
        var resource = appLocalized(key: key)
        resource.locale = locale
        return String(localized: resource)
    }

    private var libraryView: some View {
        GeometryReader { area in
            let size = min(264, max(148, min(area.size.width * 0.36, area.size.height - 190)))
            VStack(spacing: 20) {
                if let asset = selectedAsset {
                    HStack(alignment: .center, spacing: min(64, area.size.width * 0.06)) {
                        preview(size: size, asset: asset)
                        slotControls(for: asset)
                            .frame(maxWidth: 320)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if busy {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label(appLocalized("暂无 GIF"), systemImage: "photo.on.rectangle")
                    } actions: {
                        Button(appLocalized("重新加载素材库")) { Task { await updateLibrary { try $0.list() } } }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                assets
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .workspacePage(maxWidth: 880)
    }

    private var assets: some View {
        HStack(spacing: 12) {
            if let library {
                ScrollViewReader { reader in
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 8) {
                            ForEach(library.assets, id: \.id) { asset in
                                assetButton(asset, selected: asset.id == library.selectedID)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: library.selectedID, initial: true) {
                        reader.scrollTo(library.selectedID)
                    }
                }
            }
            Spacer(minLength: 0)
            Button { importing = true } label: {
                Label(appLocalized("导入 GIF"), systemImage: "plus")
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .fixedSize()
            .accessibilityIdentifier("tft-import-gif")
            .disabled(assetsLocked)
        }
        .frame(height: 66)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .workspacePanel()
    }

    private func assetTitle(_ asset: ScreenLibrary.Entry) -> Text {
        asset.origin == .builtIn ? Text(appLocalized(key: asset.name)) : Text(verbatim: asset.name)
    }

    private func assetButton(_ asset: ScreenLibrary.Entry, selected: Bool) -> some View {
        Button {
            guard !selected else { return }
            Task { await updateLibrary { try $0.select(asset.id) } }
        } label: {
            HStack(spacing: 10) {
                Thumbnail(asset: asset)
                assetTitle(asset)
                    .fontWeight(selected ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minWidth: 148, maxWidth: 176)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(selected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(assetTitle(asset))
        .accessibilityLabel(assetTitle(asset))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("tft-asset-\(asset.id)")
        .disabled(assetsLocked)
        .contextMenu {
            if asset.origin == .imported {
                Button(appLocalized("移除素材"), role: .destructive) {
                    Task { await updateLibrary { try $0.delete(asset.id) } }
                }
            }
        }
    }

    private struct Thumbnail: View {
        let asset: ScreenLibrary.Entry
        @State private var frameImage: CGImage?

        var body: some View {
            ZStack {
                Color.black
                if let frameImage {
                    Image(decorative: frameImage, scale: 2)
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(systemName: "photo").foregroundStyle(.white.opacity(0.72))
                }
            }
            .frame(width: 38, height: 38)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
            .task(id: asset.sha256) {
                let id = asset.id
                let frame = await Task.detached(priority: .utility) { () -> CGImage? in
                    guard let data = try? TFTScreenView.localLibrary().preview(id),
                          let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                    return CGImageSourceCreateThumbnailAtIndex(source, asset.origin == .builtIn ? asset.frames / 2 : 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 80,
                        kCGImageSourceShouldCacheImmediately: true
                    ] as CFDictionary)
                }.value
                if !Task.isCancelled { frameImage = frame }
            }
        }
    }

    private func preview(size: CGFloat, asset: ScreenLibrary.Entry) -> some View {
        VStack(spacing: 12) {
            Group {
                if let image {
                    TFTGIFPreview(image: image)
                        .accessibilityLabel(appLocalized("GIF 预览"))
                        .accessibilityIdentifier("tft-gif-preview")
                } else {
                    Image(systemName: "photo")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.72))
                }
            }
            .frame(width: size, height: size)
            .background(.black)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(8)
            .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 15))
            .overlay {
                RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.17))
            }
            .shadow(color: .black.opacity(0.16), radius: 8, y: 4)
            .padding(.vertical, 6)
            HStack(spacing: 10) {
                Text(appLocalized("\(asset.width) × \(asset.height) · \(asset.frames) 帧"))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("tft-preview-info")
                if asset.origin == .imported { removeButton(for: asset) }
            }
            .frame(height: 36)
        }
    }

    private func removeButton(for asset: ScreenLibrary.Entry) -> some View {
        Button { confirmingDeletion = true } label: {
            Label(appLocalized("移除素材"), systemImage: "trash")
                .labelStyle(.iconOnly)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(appLocalized("移除素材"))
        .accessibilityIdentifier("tft-remove-asset")
        .disabled(assetsLocked)
        .confirmationDialog(appLocalized("从本机素材库移除这个 GIF？"), isPresented: $confirmingDeletion,
                            titleVisibility: .visible) {
            Button(appLocalized("移除素材"), role: .destructive) {
                Task { await updateLibrary { try $0.delete(asset.id) } }
            }
            Button(appLocalized("取消"), role: .cancel) {}
        } message: {
            Text(appLocalized("导入时选中的原始文件会保留。"))
        }
    }

    private func slotControls(for asset: ScreenLibrary.Entry) -> some View {
        let destination = slot
        let snapshotID = device.state.snapshotID
        let error = slotError(for: asset)
        return VStack(spacing: 16) {
            VStack(spacing: 4) {
                ForEach(ScreenSlot.allCases, id: \.self) { option in
                    let available = option.accepts(frames: asset.frames)
                    let active = available && option == slot
                    let title = ["1 · 打字速度", "2 · 动画 1", "3 · 动画 2", "4 · 动画 3"][option.rawValue - 1]
                    Button { slot = option } label: {
                        HStack(spacing: 10) {
                            Image(systemName: option == .one ? "keyboard" : "play.rectangle")
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(appLocalized(key: title))
                                    .font(.body.weight(active ? .semibold : .regular))
                                Text(available ? appLocalized("最多 \(option.frameLimit) 帧") : appLocalized("超出上限（最多 \(option.frameLimit) 帧）"))
                                    .font(.caption)
                                    .foregroundStyle(available ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                            }
                            Spacer()
                            if active { Image(systemName: "checkmark").fontWeight(.semibold) }
                        }
                        .foregroundStyle(active ? Color.accentColor : .primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background {
                        if active {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.accentColor.opacity(0.14))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
                                )
                        }
                    }
                    .accessibilityLabel(appLocalized(key: title))
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .disabled(!available)
                    .help(available ? appLocalized("上传会替换此槽的动画。") :
                            appLocalized("此槽最多容纳 \(option.frameLimit) 帧。"))
                }
            }
            .padding(6)
            .workspacePanel()
            .accessibilityElement(children: .contain)
            .accessibilityLabel(appLocalized("TFT 槽位"))
            .accessibilityIdentifier("tft-output-slot")
            .disabled(device.screenState.isUploading)

            if let error {
                Text(error).font(.callout).foregroundStyle(.orange).accessibilityIdentifier("tft-slot-status")
            } else if !device.supportsScreenWrite && device.screenRestartReason == nil {
                Text(appLocalized("连接受支持的原厂 QK65 V2 后可上传。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("tft-slot-status")
            }
            Button {
                guard let snapshotID, destination.accepts(frames: asset.frames) else { return }
                device.uploadScreen(slot: destination, snapshotID: snapshotID) {
                    try Self.packAsset(asset, slot: destination)
                }
            } label: {
                Label(appLocalized("上传到第 \(destination.rawValue) 槽"), systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("tft-upload-slot")
            .help(appLocalized("上传会覆盖第 \(destination.rawValue) 槽的 GIF。用 Fn + ← / → 在键盘上切换画面。"))
            .disabled(error != nil || !device.canUploadScreen)
        }
        .disabled(busy)
    }

    private func restartNotice(_ reason: String) -> some View {
        let target = device.screenRestartTarget
        return VStack(alignment: .leading, spacing: 6) {
            Label(appLocalized("上传中断，键盘需要完全断电重启"), systemImage: "exclamationmark.circle")
                .font(.headline)
                .foregroundStyle(.orange)
                .accessibilityIdentifier("tft-upload-restart-required")
            Text(reason)
            Text(appLocalized("拔下 USB 并关闭无线电源。若键盘仍由电池供电，请断开电池。完全断电后重新接入 USB。"))
            Button(appLocalized("已断电重启")) {
                if let target { device.acknowledgeScreenRestart(target) }
            }
            .buttonStyle(.bordered)
            .disabled(target == nil)
            .accessibilityIdentifier("tft-upload-restart-confirm")
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
    }

    private func slotError(for asset: ScreenLibrary.Entry) -> LocalizedStringResource? {
        guard !slot.accepts(frames: asset.frames) else { return nil }
        return appLocalized("第 \(slot.rawValue) 槽最多支持 \(slot.frameLimit) 帧，所选 GIF 有 \(asset.frames) 帧。")
    }

    private func importGIF(_ result: Result<URL, any Error>) {
        do {
            let source = try result.get()
            Task {
                await updateLibrary { library in
                    let scoped = source.startAccessingSecurityScopedResource()
                    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                    return try library.importGIF(at: source)
                }
            }
        } catch {
            show(error)
        }
    }

    private func updateLibrary(_ operation: @escaping @Sendable (ScreenLibrary) throws -> ScreenLibrary.Snapshot) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let (snapshot, bytes) = try await Task.detached(priority: .userInitiated) {
                let local = try Self.localLibrary()
                let snapshot = try operation(local)
                return (snapshot, snapshot.selectedID == 0 ? nil : Result { try local.preview(snapshot.selectedID) })
            }.value
            guard !Task.isCancelled else { return }
            if let selected = snapshot.assets.first(where: { $0.id == snapshot.selectedID }) {
                slot = slot.preferred(forFrames: selected.frames)
            }
            library = snapshot
            image = nil
            if let bytes { image = NSImage(data: try bytes.get()) }
        } catch {
            show(error)
        }
    }

    private func show(_ error: any Error) {
        errorMessage = String(describing: error)
        showingError = true
    }

    private nonisolated static func packAsset(_ asset: ScreenLibrary.Entry, slot: ScreenSlot) throws -> Data {
        let local = try localLibrary()
        return try ScreenAsset.packGIF(local.preview(asset.id), slot: slot).bytes
    }

    private nonisolated static let bundledLibrary = Result { try makeLibrary() }

    private nonisolated static func localLibrary() throws -> ScreenLibrary {
        try bundledLibrary.get()
    }

    private nonisolated static func makeLibrary() throws -> ScreenLibrary {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                    in: .userDomainMask, appropriateFor: nil, create: false)
        let folder = support.appendingPathComponent("QK65 Config", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return ScreenLibrary(at: folder.appendingPathComponent("TFT-Library.sqlite3"))
    }
}

private struct TFTGIFPreview: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image { view.image = image }
    }
}
