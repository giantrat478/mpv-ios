//
//  BrowseView.swift
//  mpv-ios
//
//  Created by GitHub Copilot on 1/3/2026.
//

import SwiftUI
import UIKit
import AVFoundation
import CoreMedia
import QuickLookThumbnailing
import UniformTypeIdentifiers

struct BrowseView: View {
    @StateObject private var wifiServer = WiFiTransferServer()
    @StateObject private var linkedFolders = LinkedFoldersStore()

    var body: some View {
        NavigationView {
            FolderView(url: documentsDirectory(), isRoot: true, server: wifiServer, linkedFolders: linkedFolders)
        }
        .navigationViewStyle(.stack)
    }
}

private func documentsDirectory() -> URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
}

private struct PlayerItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

// MARK: - Folder browser

private struct FolderView: View {
    let url: URL
    let isRoot: Bool
    @ObservedObject var server: WiFiTransferServer
    @ObservedObject var linkedFolders: LinkedFoldersStore
    var isExternal: Bool = false

    @State private var folders: [URL] = []
    @State private var files: [URL] = []
    @State private var playerURL: PlayerItem?
    @State private var orientationBeforePlayer: UIInterfaceOrientationMask = .portrait
    @State private var resumeRefreshTrigger: Int = 0
    @State private var showFolderImporter: Bool = false
    @State private var folderAlertMessage: String?
    @AppStorage("BrowseIsGrid") private var isGrid: Bool = false

    private var hasTransfers: Bool { isRoot && !server.activeTransfers.isEmpty }
    private var hasLinkedFolders: Bool { isRoot && !linkedFolders.items.isEmpty }
    private var isEmpty: Bool { folders.isEmpty && files.isEmpty && !hasTransfers && !hasLinkedFolders }

    var body: some View {
        Group {
            if isEmpty {
                emptyState
            } else if isGrid {
                gridView
            } else {
                listView
            }
        }
        .navigationTitle(isRoot ? "" : url.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if isRoot {
                    Button {
                        showFolderImporter = true
                    } label: {
                        Label("添加文件夹", systemImage: "folder.badge.plus")
                    }
                    .accessibilityLabel("添加文件夹")
                    wifiMenu
                }
                optionsMenu
            }
        }
        .onChange(of: server.importedCount) { _ in refresh() }
        .onAppear(perform: refresh)
        .fullScreenCover(item: $playerURL, onDismiss: {
            playerURL = nil
            restoreOrientation()
            resumeRefreshTrigger += 1
        }) { item in
            iOSPlayerScreen(url: item.url)
        }
        .fileImporter(
            isPresented: $showFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                var failures: [String] = []
                for selected in urls {
                    if let message = linkedFolders.add(selected) {
                        failures.append("\(selected.lastPathComponent)：\(message)")
                    }
                }
                if !failures.isEmpty { folderAlertMessage = failures.joined(separator: "\n") }
                refresh()
            case .failure(let error):
                folderAlertMessage = error.localizedDescription
            }
        }
        .alert("提示", isPresented: Binding(
            get: { folderAlertMessage != nil },
            set: { if !$0 { folderAlertMessage = nil } }
        )) {
            Button("好", role: .cancel) { folderAlertMessage = nil }
        } message: {
            Text(folderAlertMessage ?? "")
        }
    }

    private var wifiMenu: some View {
        Menu {
            Section(server.isRunning ? server.localURL : "WiFi 传输") {
                if server.isRunning {
                    Button {
                        UIPasteboard.general.string = server.localURL
                    } label: {
                        Label("复制地址", systemImage: "doc.on.doc")
                    }
                }
                Button {
                    if server.isRunning {
                        server.stop()
                    } else {
                        server.start()
                        UIPasteboard.general.string = server.localURL
                    }
                } label: {
                    Label(
                        server.isRunning ? "停止 WiFi 传输" : "WiFi 传输",
                        systemImage: server.isRunning ? "wifi.slash" : "wifi"
                    )
                }
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: server.isRunning ? "arrow.down.circle.fill" : "arrow.down.circle")
                    .foregroundStyle(server.isRunning ? Color.accentColor : .primary)
                if server.isRunning {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 8, height: 8)
                        .offset(x: 3, y: 3)
                }
            }
        }
        .accessibilityLabel("WiFi 传输")
    }

    private var optionsMenu: some View {
        Menu {
            Button { refresh() } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            Divider()
            Picker("视图", selection: $isGrid) {
                Label("列表", systemImage: "list.bullet").tag(false)
                Label("网格", systemImage: "square.grid.2x2").tag(true)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("选项")
    }

    private var listView: some View {
        List {
            if hasTransfers {
                Section("传输") {
                    ForEach(server.activeTransfers) { transfer in
                        TransferRow(transfer: transfer)
                    }
                }
            }
            if hasLinkedFolders {
                Section("已绑定的文件夹") {
                    ForEach(linkedFolders.items) { item in
                        if let folderURL = linkedFolders.url(for: item) {
                            NavigationLink(destination: FolderView(url: folderURL, isRoot: false, server: server, linkedFolders: linkedFolders, isExternal: true)) {
                                LinkedFolderRow(url: folderURL)
                            }
                            .contextMenu {
                                Button(role: .destructive) { linkedFolders.remove(item) } label: {
                                    Label("解除绑定", systemImage: "minus.circle")
                                }
                            }
                        }
                    }
                }
            }
            Section {
                ForEach(folders, id: \.self) { folder in
                    NavigationLink(destination: FolderView(url: folder, isRoot: false, server: server, linkedFolders: linkedFolders, isExternal: isExternal)) {
                        FolderRow(url: folder)
                    }
                }
                ForEach(files, id: \.self) { file in
                    FileRow(url: file, refreshTrigger: resumeRefreshTrigger)
                        .contentShape(Rectangle())
                        .onTapGesture { open(file) }
                        .contextMenu {
                            if !isExternal {
                                Button(role: .destructive) { delete(file) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                            Button { share(file) } label: {
                                Label("分享", systemImage: "square.and.arrow.up")
                            }
                        }
                }
                .onDelete(perform: isExternal ? nil : { (indices: IndexSet) in
                    let targets = indices.map { files[$0] }
                    for target in targets { delete(target) }
                })
            }
        }
        .listStyle(.insetGrouped)
    }

    private var gridView: some View {
        let columns = [GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 10, alignment: .top)]
        return ScrollView {
            if hasTransfers {
                VStack(alignment: .leading, spacing: 6) {
                    Text("传输")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.top, 14)
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(server.activeTransfers) { transfer in
                            TransferTile(transfer: transfer)
                        }
                    }
                    .padding(.horizontal, 16)
                    Divider().padding(.top, 4)
                }
            }
            if hasLinkedFolders {
                VStack(alignment: .leading, spacing: 6) {
                    Text("已绑定的文件夹")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.top, 14)
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(linkedFolders.items) { item in
                            if let folderURL = linkedFolders.url(for: item) {
                                NavigationLink(destination: FolderView(url: folderURL, isRoot: false, server: server, linkedFolders: linkedFolders, isExternal: true)) {
                                    FolderTile(url: folderURL)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button(role: .destructive) { linkedFolders.remove(item) } label: {
                                        Label("解除绑定", systemImage: "minus.circle")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    Divider().padding(.top, 4)
                }
            }
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(folders, id: \.self) { folder in
                    NavigationLink(destination: FolderView(url: folder, isRoot: false, server: server, linkedFolders: linkedFolders, isExternal: isExternal)) {
                        FolderTile(url: folder)
                    }
                    .buttonStyle(.plain)
                }
                ForEach(files, id: \.self) { file in
                    GridTile(url: file, refreshTrigger: resumeRefreshTrigger)
                        .onTapGesture { open(file) }
                        .contextMenu {
                            if !isExternal {
                                Button(role: .destructive) { delete(file) } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                            Button { share(file) } label: {
                                Label("分享", systemImage: "square.and.arrow.up")
                            }
                        }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
        }
        .background(Color(white: 0.06).ignoresSafeArea())
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 40, weight: .thin))
                .foregroundStyle(.secondary)
            Text(isRoot ? "未找到文件" : "此文件夹为空")
                .foregroundStyle(.secondary)
            if isRoot {
                Text("请通过「首页 → 打开本地文件」导入文件")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    showFolderImporter = true
                } label: {
                    Label("添加文件夹", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.06).ignoresSafeArea())
    }

    private func refresh() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .creationDateKey, .fileSizeKey]
        let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        var dirs: [URL] = []
        var media: [URL] = []
        for item in items {
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                dirs.append(item)
            } else if isPlayableMedia(item) {
                media.append(item)
            }
        }
        folders = sortedByName(dirs)
        files = sortedByName(media)
    }

    private func open(_ fileURL: URL) {
        snapshotOrientation()
        playerURL = PlayerItem(url: fileURL)
    }

    private func delete(_ fileURL: URL) {
        guard !isExternal else { return }
        do {
            try FileManager.default.removeItem(at: fileURL)
            refresh()
        } catch {
            print("[Browse] Failed to delete: \(error)")
        }
    }

    private func share(_ fileURL: URL) {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        guard let root = keyWindow?.rootViewController else { return }
        let vc = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        root.present(vc, animated: true)
    }

    private func snapshotOrientation() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        else { return }
        switch scene.interfaceOrientation {
        case .landscapeLeft:      orientationBeforePlayer = .landscapeLeft
        case .landscapeRight:     orientationBeforePlayer = .landscapeRight
        case .portraitUpsideDown: orientationBeforePlayer = .portraitUpsideDown
        default:                  orientationBeforePlayer = .portrait
        }
    }

    private func restoreOrientation() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientationBeforePlayer)) { _ in }
    }
}

private func sortedByName(_ urls: [URL]) -> [URL] {
    urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
}

// MARK: - Folder rows / tiles

private struct LinkedFolderRow: View {
    let url: URL

    var body: some View {
        HStack(spacing: 12) {
            FolderThumb(url: url, cornerRadius: 8, iconSize: 22)
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent)
                    .font(.subheadline)
                    .lineLimit(2)
                Text("外部文件夹")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

private struct FolderRow: View {
    let url: URL

    var body: some View {
        HStack(spacing: 12) {
            FolderThumb(url: url, cornerRadius: 8, iconSize: 22)
                .frame(width: 52, height: 52)
            Text(url.lastPathComponent)
                .font(.subheadline)
                .lineLimit(2)
            Spacer()
        }
    }
}

private struct FolderTile: View {
    let url: URL

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FolderThumb(url: url, cornerRadius: 10, iconSize: 34)
                .frame(maxWidth: .infinity, minHeight: 100, maxHeight: 100)
            Text(url.lastPathComponent)
                .font(.footnote)
                .lineLimit(2)
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

// MARK: - Folder thumbnail

private final class FolderThumbnailCache {
    static let shared = FolderThumbnailCache()
    private let cache = NSCache<NSURL, UIImage>()
    func image(for url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    func set(_ image: UIImage, for url: URL) { cache.setObject(image, forKey: url as NSURL) }
}

private struct FolderThumb: View {
    let url: URL
    var cornerRadius: CGFloat = 8
    var iconSize: CGFloat = 22
    @State private var image: UIImage?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color(white: 0.15))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                Image(systemName: "folder.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(3)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(3)
            } else {
                Image(systemName: "folder.fill")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onAppear { loadIfNeeded() }
    }

    private func loadIfNeeded() {
        guard image == nil else { return }
        Task.detached(priority: .utility) {
            guard let thumbnail = await folderThumbnail(for: url) else { return }
            await MainActor.run { self.image = thumbnail }
        }
    }
}

private func folderThumbnail(for folder: URL) async -> UIImage? {
    if let cached = FolderThumbnailCache.shared.image(for: folder) { return cached }
    let candidates = mediaCandidates(in: folder, limit: 8)
    for candidate in candidates {
        if let cached = ThumbnailCache.shared.image(for: candidate) {
            FolderThumbnailCache.shared.set(cached, for: folder)
            return cached
        }
        if let image = await generateThumbnail(for: candidate) {
            ThumbnailCache.shared.set(image, for: candidate)
            FolderThumbnailCache.shared.set(image, for: folder)
            return image
        }
    }
    return nil
}

private func mediaCandidates(in folder: URL, limit: Int) -> [URL] {
    guard limit > 0 else { return [] }
    let fm = FileManager.default
    let keys: [URLResourceKey] = [.isDirectoryKey]
    guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
    var dirs: [URL] = []
    var media: [URL] = []
    for item in items {
        let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if isDir {
            dirs.append(item)
        } else if isPlayableMedia(item) {
            media.append(item)
        }
    }
    var result = sortedByName(media)
    for dir in sortedByName(dirs) where result.count < limit {
        result.append(contentsOf: mediaCandidates(in: dir, limit: limit - result.count))
    }
    return Array(result.prefix(limit))
}

// MARK: - Transfer rows / tiles

private struct TransferRow: View {
    let transfer: ActiveTransfer
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                MediaThumb(url: transfer.savedURL, filename: transfer.displayName)
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text(transfer.displayName)
                        .font(.subheadline)
                        .lineLimit(2)
                    Text(sizeDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(transfer.progress < 1 ? "\(Int(transfer.progress * 100))%" : "完成")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: transfer.progress)
                .tint(Color.accentColor)
        }
        .padding(.vertical, 2)
    }
    private var sizeDetail: String {
        guard transfer.totalBytes > 0 else { return "" }
        let total = ByteCountFormatter.string(fromByteCount: Int64(transfer.totalBytes), countStyle: .file)
        if transfer.progress < 1 {
            let received = Int64(Double(transfer.totalBytes) * transfer.progress)
            let recv = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            return "\(recv) / \(total)"
        }
        return total
    }
}

private struct TransferTile: View {
    let transfer: ActiveTransfer
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottom) {
                MediaThumb(url: transfer.savedURL, filename: transfer.displayName, cornerRadius: 10)
                    .frame(maxWidth: .infinity, minHeight: 100, maxHeight: 100)
                ProgressView(value: transfer.progress)
                    .tint(Color.accentColor)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 4)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(URL(fileURLWithPath: transfer.displayName).deletingPathExtension().lastPathComponent)
                    .font(.footnote)
                    .lineLimit(2)
                Text(sizeDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    private var sizeDetail: String {
        guard transfer.totalBytes > 0 else { return "" }
        let total = ByteCountFormatter.string(fromByteCount: Int64(transfer.totalBytes), countStyle: .file)
        if transfer.progress < 1 {
            let received = Int64(Double(transfer.totalBytes) * transfer.progress)
            let recv = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            return "\(recv) / \(total)"
        }
        return total
    }
}

private struct FileRow: View {
    let url: URL
    let refreshTrigger: Int
    @State private var resume: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                MediaThumb(url: url, filename: url.lastPathComponent)
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.lastPathComponent)
                        .font(.subheadline)
                        .lineLimit(2)
                    Text(detail(for: url))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let p = resume, p > 0.02, p < 0.98 {
                AccentProgressBar(progress: p)
            }
        }
        .onAppear { loadResumePercent() }
        .onChange(of: refreshTrigger) { _ in loadResumePercent() }
    }

    private func iconName(for url: URL) -> String {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? nil
        if type?.conforms(to: .audio) == true { return "waveform" }
        if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true { return "film" }
        return "doc"
    }

    private func detail(for url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
        let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? nil
        let sizeStr = size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
        let dateStr = date.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? ""
        return [sizeStr, dateStr].filter { !$0.isEmpty }.joined(separator: " • ")
    }
}

// MARK: - Grid Tile

private struct GridTile: View {
    let url: URL
    let refreshTrigger: Int
    @State private var resume: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                MediaThumb(url: url, filename: url.lastPathComponent, cornerRadius: 10)
                    .frame(maxWidth: .infinity, minHeight: 100, maxHeight: 100)
                if let p = resume, p > 0.02, p < 0.98 {
                    AccentProgressBar(progress: p, height: 3)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 4)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.footnote)
                    .lineLimit(2)
                Text(fileSizeString(url))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .clipped()
        .onAppear { loadResumePercent() }
        .onChange(of: refreshTrigger) { _ in loadResumePercent() }
    }
}

// MARK: - Shared Thumbnail Box

private struct MediaThumb: View {
    let url: URL?           // nil = file not yet on disk (active transfer)
    let filename: String    // used for the placeholder icon
    var cornerRadius: CGFloat = 8

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color(white: 0.15))
            if let url {
                ThumbnailView(url: url)
                    .scaledToFit()
                    .padding(4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                Image(systemName: iconForFilename(filename))
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private func iconForFilename(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["mp3","m4a","aac","flac","wav","opus","ogg","oga","alac","aiff"].contains(ext) { return "waveform" }
        if ["mp4","m4v","mov","mkv","webm","avi","flv","wmv","ts","m2ts","3gp","3g2","ogv"].contains(ext) { return "film" }
        return "doc"
    }
}

// MARK: - Thumbnail Loader/View

private final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSURL, UIImage>()
    func image(for url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    func set(_ image: UIImage, for url: URL) { cache.setObject(image, forKey: url as NSURL) }
}

private struct ThumbnailView: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let img = image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: placeholderIcon())
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .onAppear { loadIfNeeded() }
    }

    private func placeholderIcon() -> String {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? nil
        if type?.conforms(to: .audio) == true { return "waveform" }
        if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true { return "film" }
        return "doc"
    }

    private func loadIfNeeded() {
        if let cached = ThumbnailCache.shared.image(for: url) {
            image = cached
            return
        }
        Task.detached(priority: .utility) {
            guard let thumbnail = await generateThumbnail(for: url) else { return }
            ThumbnailCache.shared.set(thumbnail, for: url)
            await MainActor.run { self.image = thumbnail }
        }
    }
}

private func generateThumbnail(for url: URL) async -> UIImage? {
    let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? nil
    let asset = AVAsset(url: url)
    let ext = url.pathExtension.lowercased()
    let isVideo = (type?.conforms(to: .movie) == true) || (type?.conforms(to: .video) == true) ||
        ["mp4","m4v","mov","mkv","webm","avi","flv","wmv","ts","m2ts","3gp","3g2","ogv"].contains(ext)
    let isAudio = (type?.conforms(to: .audio) == true) ||
        ["mp3","m4a","aac","flac","wav","opus","ogg","oga","alac","aiff"].contains(ext)

    // Video: capture a representative frame (robust selection)
    if isVideo {
        let imgGen = AVAssetImageGenerator(asset: asset)
        imgGen.appliesPreferredTrackTransform = true
        imgGen.maximumSize = CGSize(width: 800, height: 800)
        imgGen.requestedTimeToleranceBefore = .zero
        imgGen.requestedTimeToleranceAfter = .zero

        let durationSec = max(0.0, CMTimeGetSeconds(asset.duration))
        // Try early, then ~1s, then zero as a last resort
        let candidates: [CMTime] = [
            CMTime(seconds: min(max(durationSec * 0.1, 0.1), max(0.0, durationSec - 0.05)), preferredTimescale: 600),
            CMTime(seconds: min(1.0, max(0.0, durationSec - 0.05)), preferredTimescale: 600),
            .zero
        ]
        for t in candidates {
            do {
                let cg = try imgGen.copyCGImage(at: t, actualTime: nil)
                return UIImage(cgImage: cg)
            } catch {
                // try next candidate
            }
        }
        // Fallback: Quick Look thumbnail generation
        if let ql = await quickLookThumbnail(for: url, size: CGSize(width: 800, height: 800)) {
            return ql
        }
    }

    // Audio: extract embedded artwork (ID3 / iTunes)
    if isAudio {
        if let art = extractArtworkImage(from: asset) {
            return art
        }
    }

    // Fallback: decode a frame with FFmpeg (mkv / AV1 / containers AVFoundation cannot open)
    if let ff = ffmpegThumbnail(for: url, maxSize: 800) {
        return ff
    }

    return nil
}

private func extractArtworkImage(from asset: AVAsset) -> UIImage? {
    // Try common metadata first
    if let commonItem = asset.commonMetadata.first(where: { $0.commonKey == .commonKeyArtwork }) {
        if let data = commonItem.dataValue, let img = UIImage(data: data) { return img }
        if let obj = commonItem.value as? Data, let img = UIImage(data: obj) { return img }
    }

    // Fallback: explicit formats (ID3, iTunes)
    for format in asset.availableMetadataFormats {
        for item in asset.metadata(forFormat: format) {
            // Prefer modern identifiers
            if let id = item.identifier {
                if id == .id3MetadataAttachedPicture || id == .iTunesMetadataCoverArt {
                    if let data = item.dataValue, let img = UIImage(data: data) { return img }
                }
            }
        }
    }
    return nil
}

// MARK: - Quick Look fallback

// Uses withCheckedContinuation so the Swift Concurrency cooperative thread is
// suspended (not blocked) while waiting for the QLThumbnailGenerator callback,
// avoiding the priority inversion that DispatchSemaphore.wait() would cause.
private func quickLookThumbnail(for url: URL, size: CGSize) async -> UIImage? {
    let scale: CGFloat = 2.0
    let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: scale, representationTypes: .thumbnail)
    return await withCheckedContinuation { continuation in
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
            continuation.resume(returning: rep?.uiImage)
        }
    }
}

// MARK: - Media type helpers

private func isPlayableMedia(_ url: URL) -> Bool {
    let ext = url.pathExtension.lowercased()
    if ["mp4","m4v","mov","mkv","webm","avi","flv","wmv","ts","m2ts","3gp","3g2","ogv"].contains(ext) { return true }
    if ["mp3","m4a","aac","flac","wav","opus","ogg","oga","alac","aiff"].contains(ext) { return true }
    if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
        if type.conforms(to: .movie) || type.conforms(to: .video) || type.conforms(to: .audio) { return true }
    }
    return false
}

// MARK: - Resume helpers

private func resumeKey(for url: URL) -> String { "resume_\(url.absoluteString)" }

private func resumePercent(for url: URL) async -> Double? {
    let pos = UserDefaults.standard.double(forKey: resumeKey(for: url))
    guard pos > 0 else { return nil }
    let asset = AVURLAsset(url: url)
    let duration: CMTime
    do {
        duration = try await asset.load(.duration)
    } catch {
        return nil
    }
    let seconds = duration.seconds
    guard seconds.isFinite && seconds > 0 else { return nil }
    return max(0, min(1, pos / seconds))
}

private extension FileRow {
    func loadResumePercent() {
        Task.detached(priority: .utility) {
            let p = await resumePercent(for: url)
            await MainActor.run { self.resume = p }
        }
    }
}

// MARK: - Formatting helpers

private func fileSizeString(_ url: URL) -> String {
    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
    return size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
}

private extension GridTile {
    func loadResumePercent() {
        Task.detached(priority: .utility) {
            let p = await resumePercent(for: url)
            await MainActor.run { self.resume = p }
        }
    }
}

// MARK: - FFmpeg thumbnail fallback

private func ffmpegThumbnail(for url: URL, maxSize: CGFloat) -> UIImage? {
    var inputCtx: UnsafeMutablePointer<AVFormatContext>? = nil
    guard avformat_open_input(&inputCtx, url.path, nil, nil) == 0, let fmt = inputCtx else { return nil }
    defer {
        var c: UnsafeMutablePointer<AVFormatContext>? = fmt
        avformat_close_input(&c)
    }
    guard avformat_find_stream_info(fmt, nil) >= 0 else { return nil }
    let videoIndex = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
    guard videoIndex >= 0,
          let stream = fmt.pointee.streams[Int(videoIndex)],
          let codecPar = stream.pointee.codecpar,
          let decoder = avcodec_find_decoder(codecPar.pointee.codec_id),
          let codecCtx = avcodec_alloc_context3(decoder) else { return nil }
    defer {
        var c: UnsafeMutablePointer<AVCodecContext>? = codecCtx
        avcodec_free_context(&c)
    }
    guard avcodec_parameters_to_context(codecCtx, codecPar) >= 0 else { return nil }
    guard avcodec_open2(codecCtx, decoder, nil) >= 0 else { return nil }

    guard let frame = av_frame_alloc(), let pkt = av_packet_alloc() else { return nil }
    defer {
        var f: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&f)
        var p: UnsafeMutablePointer<AVPacket>? = pkt
        av_packet_free(&p)
    }

    var decoded = false
    var packets = 0
    decodeLoop: while packets < 1500 {
        if av_read_frame(fmt, pkt) < 0 { break }
        packets += 1
        if pkt.pointee.stream_index != Int32(videoIndex) {
            av_packet_unref(pkt)
            continue
        }
        let sendRc = avcodec_send_packet(codecCtx, pkt)
        av_packet_unref(pkt)
        if sendRc < 0 && sendRc != -EAGAIN { break }
        while true {
            let recvRc = avcodec_receive_frame(codecCtx, frame)
            if recvRc == 0 {
                decoded = true
                break decodeLoop
            }
            if recvRc == -EAGAIN { break }
            if recvRc < 0 { break decodeLoop }
        }
    }
    if !decoded {
        avcodec_send_packet(codecCtx, nil)
        if avcodec_receive_frame(codecCtx, frame) == 0 { decoded = true }
    }
    guard decoded, frame.pointee.width > 0, frame.pointee.height > 0, frame.pointee.format >= 0 else { return nil }

    let srcW = frame.pointee.width
    let srcH = frame.pointee.height
    let scale = min(1.0, maxSize / CGFloat(max(srcW, srcH)))
    let dstW = max(1, Int32((CGFloat(srcW) * scale).rounded()))
    let dstH = max(1, Int32((CGFloat(srcH) * scale).rounded()))
    guard let sws = sws_getContext(
        srcW, srcH, AVPixelFormat(rawValue: frame.pointee.format),
        dstW, dstH, AV_PIX_FMT_RGBA,
        Int32(SWS_BILINEAR.rawValue), nil, nil, nil
    ) else { return nil }
    defer { sws_freeContext(sws) }

    guard let outFrame = av_frame_alloc() else { return nil }
    defer {
        var f: UnsafeMutablePointer<AVFrame>? = outFrame
        av_frame_free(&f)
    }
    outFrame.pointee.width = dstW
    outFrame.pointee.height = dstH
    outFrame.pointee.format = AV_PIX_FMT_RGBA.rawValue
    guard av_frame_get_buffer(outFrame, 32) >= 0 else { return nil }
    guard sws_scale_frame(sws, outFrame, frame) >= 0 else { return nil }
    guard let base = outFrame.pointee.data.0 else { return nil }
    let bytesPerRow = Int(outFrame.pointee.linesize.0)
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let cgCtx = CGContext(
        data: base, width: Int(dstW), height: Int(dstH),
        bitsPerComponent: 8, bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
    ) else { return nil }
    guard let cgImage = cgCtx.makeImage() else { return nil }
    return UIImage(cgImage: cgImage)
}
