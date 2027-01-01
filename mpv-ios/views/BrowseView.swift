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

private struct MoveRequest: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

nonisolated private enum BrowseSortKey: String, CaseIterable, Identifiable {
    case name, date, size
    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: return "名称"
        case .date: return "日期"
        case .size: return "大小"
        }
    }
    var systemImage: String {
        switch self {
        case .name: return "textformat"
        case .date: return "calendar"
        case .size: return "externaldrive"
        }
    }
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
    @State private var isUnreadable: Bool = false
    @State private var invalidItemToRemove: LinkedFolder?
    @AppStorage("BrowseIsGrid") private var isGrid: Bool = false
    @AppStorage("BrowseSortKey") private var sortKey: BrowseSortKey = .name
    @AppStorage("BrowseSortAscending") private var sortAscending: Bool = true

    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var renameTarget: URL?
    @State private var renameText = ""
    @State private var moveRequest: MoveRequest?
    @State private var folderToDelete: URL?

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
        .alert(item: $invalidItemToRemove) { item in
            Alert(
                title: Text("绑定已失效"),
                message: Text("「\(item.name)」的书签无法解析，文件夹可能已被删除或移动。"),
                primaryButton: .destructive(Text("解除绑定")) {
                    linkedFolders.remove(item)
                    refresh()
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
        .onChange(of: sortKey) { _ in refresh() }
        .onChange(of: sortAscending) { _ in refresh() }
        .alert("新建文件夹", isPresented: $showNewFolderAlert) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) { newFolderName = "" }
            Button("创建") {
                createFolder(named: newFolderName)
                newFolderName = ""
            }
        }
        .alert("重命名", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("确定") {
                if let target = renameTarget { rename(target, to: renameText) }
                renameTarget = nil
            }
        } message: {
            Text("重命名「\(renameTarget?.lastPathComponent ?? "")」")
        }
        .alert("删除文件夹？", isPresented: Binding(
            get: { folderToDelete != nil },
            set: { if !$0 { folderToDelete = nil } }
        )) {
            Button("取消", role: .cancel) { folderToDelete = nil }
            Button("删除", role: .destructive) {
                if let target = folderToDelete { deleteFolder(target) }
                folderToDelete = nil
            }
        } message: {
            Text("将删除「\(folderToDelete?.lastPathComponent ?? "")」及其中所有内容，无法恢复。")
        }
        .sheet(item: $moveRequest) { request in
            MoveDestinationView(target: request.url, linkedFolders: linkedFolders) { destination in
                move(request.url, to: destination)
            }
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
            Button {
                newFolderName = ""
                showNewFolderAlert = true
            } label: {
                Label("新建文件夹", systemImage: "folder.badge.plus")
            }
            Divider()
            Picker("视图", selection: $isGrid) {
                Label("列表", systemImage: "list.bullet").tag(false)
                Label("网格", systemImage: "square.grid.2x2").tag(true)
            }
            Divider()
            Picker("排序方式", selection: $sortKey) {
                ForEach(BrowseSortKey.allCases) { key in
                    Label(key.title, systemImage: key.systemImage).tag(key)
                }
            }
            Picker("排序方向", selection: $sortAscending) {
                Label("升序", systemImage: "arrow.up").tag(true)
                Label("降序", systemImage: "arrow.down").tag(false)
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
                        } else {
                            Button { invalidItemToRemove = item } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.badge.questionmark")
                                        .font(.system(size: 24))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 52, height: 52)
                                    Text("\(item.name)（已失效）")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("移除")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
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
                    folderListLink(folder)
                        .contextMenu {
                            Button { beginRename(folder) } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            Button { moveRequest = MoveRequest(url: folder) } label: {
                                Label("移动到…", systemImage: "folder")
                            }
                            Divider()
                            Button(role: .destructive) { folderToDelete = folder } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
                ForEach(files, id: \.self) { file in
                    FileRow(url: file, refreshTrigger: resumeRefreshTrigger)
                        .contentShape(Rectangle())
                        .onTapGesture { open(file) }
                        .contextMenu {
                            Button { beginRename(file) } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            Button { moveRequest = MoveRequest(url: file) } label: {
                                Label("移动到…", systemImage: "folder")
                            }
                            Divider()
                            Button(role: .destructive) { delete(file) } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button { share(file) } label: {
                                Label("分享", systemImage: "square.and.arrow.up")
                            }
                        }
                }
                .onDelete(perform: { (indices: IndexSet) in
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
                            } else {
                                Button { invalidItemToRemove = item } label: {
                                    VStack(alignment: .leading, spacing: 8) {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(Color(.secondarySystemGroupedBackground))
                                            .frame(maxWidth: .infinity, minHeight: 100, maxHeight: 100)
                                            .overlay(
                                                Image(systemName: "folder.badge.questionmark")
                                                    .font(.system(size: 34))
                                                    .foregroundStyle(.secondary)
                                            )
                                        Text("\(item.name)（已失效）")
                                            .font(.footnote)
                                            .lineLimit(2)
                                            .foregroundStyle(.secondary)
                                    }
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
                    folderGridLink(folder)
                        .contextMenu {
                            Button { beginRename(folder) } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            Button { moveRequest = MoveRequest(url: folder) } label: {
                                Label("移动到…", systemImage: "folder")
                            }
                            Divider()
                            Button(role: .destructive) { folderToDelete = folder } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
                ForEach(files, id: \.self) { file in
                    GridTile(url: file, refreshTrigger: resumeRefreshTrigger)
                        .contentShape(Rectangle())
                        .onTapGesture { open(file) }
                        .contextMenu {
                            Button { beginRename(file) } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            Button { moveRequest = MoveRequest(url: file) } label: {
                                Label("移动到…", systemImage: "folder")
                            }
                            Divider()
                            Button(role: .destructive) { delete(file) } label: {
                                Label("删除", systemImage: "trash")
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
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: isUnreadable ? "lock.slash" : "folder")
                .font(.system(size: 40, weight: .thin))
                .foregroundStyle(.secondary)
            Text(isUnreadable ? "无法访问此文件夹" : (isRoot ? "未找到文件" : "此文件夹为空"))
                .foregroundStyle(.secondary)
            if isUnreadable {
                Text("文件夹可能已被移动或删除，或访问权限已失效，请重新绑定。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            } else if isRoot {
                Text("请通过「首页 → 打开本地文件」或 WiFi 传输导入文件（WiFi 文件保存在 MPV 文件夹）")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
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
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    private func refresh() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .creationDateKey, .fileSizeKey]
        let items: [URL]
        do {
            items = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            isUnreadable = false
        } catch {
            items = []
            isUnreadable = true
        }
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
        files = sortedFiles(media, by: sortKey, ascending: sortAscending)
    }

    private func folderListLink(_ folder: URL) -> some View {
        NavigationLink(destination: FolderView(url: folder, isRoot: false, server: server, linkedFolders: linkedFolders, isExternal: isExternal)) {
            FolderRow(url: folder)
        }
    }

    private func folderGridLink(_ folder: URL) -> some View {
        NavigationLink(destination: FolderView(url: folder, isRoot: false, server: server, linkedFolders: linkedFolders, isExternal: isExternal)) {
            FolderTile(url: folder)
        }
        .buttonStyle(.plain)
    }

    private func open(_ fileURL: URL) {
        snapshotOrientation()
        playerURL = PlayerItem(url: fileURL)
    }

    private func beginRename(_ item: URL) {
        renameText = item.lastPathComponent
        renameTarget = item
    }

    private func rename(_ item: URL, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != item.lastPathComponent else { return }
        guard !name.contains("/"), !name.contains(":") else {
            folderAlertMessage = "名称不能包含「/」或「:」"
            return
        }
        let dest = item.deletingLastPathComponent().appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dest.path) {
            folderAlertMessage = "已存在同名项目：\(name)"
            return
        }
        do {
            try FileManager.default.moveItem(at: item, to: dest)
            refresh()
        } catch {
            folderAlertMessage = "重命名失败：\(error.localizedDescription)"
        }
    }

    private func createFolder(named rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard !name.contains("/"), !name.contains(":") else {
            folderAlertMessage = "名称不能包含「/」或「:」"
            return
        }
        let dest = url.appendingPathComponent(name, isDirectory: true)
        if FileManager.default.fileExists(atPath: dest.path) {
            folderAlertMessage = "已存在同名项目：\(name)"
            return
        }
        do {
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: false)
            refresh()
        } catch {
            folderAlertMessage = "新建失败：\(error.localizedDescription)"
        }
    }

    private func move(_ item: URL, to destDir: URL) {
        let dest = destDir.appendingPathComponent(item.lastPathComponent)
        if dest.standardizedFileURL.path == item.standardizedFileURL.path { return }
        if FileManager.default.fileExists(atPath: dest.path) {
            folderAlertMessage = "目标位置已存在同名项目：\(item.lastPathComponent)"
            return
        }
        do {
            try FileManager.default.moveItem(at: item, to: dest)
            refresh()
        } catch {
            folderAlertMessage = "移动失败：\(error.localizedDescription)"
        }
    }

    private func deleteFolder(_ folder: URL) {
        do {
            try FileManager.default.removeItem(at: folder)
            refresh()
        } catch {
            folderAlertMessage = "删除失败：\(error.localizedDescription)"
        }
    }

    private func delete(_ fileURL: URL) {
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
        guard var presenter = keyWindow?.rootViewController else { return }
        while let next = presenter.presentedViewController { presenter = next }
        let vc = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = presenter.view
        vc.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
        presenter.present(vc, animated: true)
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

nonisolated private func sortedByName(_ urls: [URL]) -> [URL] {
    urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
}

nonisolated private func fileSizeBytes(_ url: URL) -> Int64 {
    Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
}

nonisolated private func fileDate(_ url: URL) -> Date {
    let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
    return values?.creationDate ?? values?.contentModificationDate ?? .distantPast
}

nonisolated private func sortedFiles(_ urls: [URL], by key: BrowseSortKey, ascending: Bool) -> [URL] {
    urls.sorted { a, b in
        let primary: ComparisonResult
        switch key {
        case .name:
            let r = a.lastPathComponent.localizedStandardCompare(b.lastPathComponent)
            return ascending ? r == .orderedAscending : r == .orderedDescending
        case .date:
            let da = fileDate(a), db = fileDate(b)
            primary = da == db ? .orderedSame : (da < db ? .orderedAscending : .orderedDescending)
        case .size:
            let sa = fileSizeBytes(a), sb = fileSizeBytes(b)
            primary = sa == sb ? .orderedSame : (sa < sb ? .orderedAscending : .orderedDescending)
        }
        if primary == .orderedSame {
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
        return ascending ? primary == .orderedAscending : primary == .orderedDescending
    }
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

nonisolated private final class FolderThumbnailCache {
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
        .task(id: url) {
            if let cached = FolderThumbnailCache.shared.image(for: url) {
                image = cached
                return
            }
            image = nil
            if let thumbnail = await folderThumbnail(for: url), !Task.isCancelled {
                image = thumbnail
            }
        }
    }
}

nonisolated private func folderThumbnail(for folder: URL) async -> UIImage? {
    if let cached = FolderThumbnailCache.shared.image(for: folder) { return cached }
    let candidates = mediaCandidates(in: folder, limit: 8)
    for candidate in candidates {
        if let cached = ThumbnailRequester.shared.cachedImage(for: candidate) {
            FolderThumbnailCache.shared.set(cached, for: folder)
            return cached
        }
        if Task.isCancelled { return nil }
        if let image = await ThumbnailRequester.shared.load(for: candidate) {
            FolderThumbnailCache.shared.set(image, for: folder)
            return image
        }
    }
    return nil
}

nonisolated private func mediaCandidates(in folder: URL, limit: Int) -> [URL] {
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
        .task(id: url) {
            if let cached = ThumbnailRequester.shared.cachedImage(for: url) {
                image = cached
                return
            }
            image = nil
            if let thumbnail = await ThumbnailRequester.shared.load(for: url), !Task.isCancelled {
                image = thumbnail
            }
        }
    }

    private func placeholderIcon() -> String {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? nil
        if type?.conforms(to: .audio) == true { return "waveform" }
        if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true { return "film" }
        return "doc"
    }
}

// MARK: - Thumbnail Request Coordinator (bounded concurrency + negative cache + dedup)

/// Async-safe counting gate; replaces DispatchSemaphore.wait() inside async tasks.
private actor ThumbnailGate {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { available = max(1, limit) }

    func acquire() async {
        if available > 0 {
            available -= 1
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

nonisolated private final class ThumbnailRequester {
    static let shared = ThumbnailRequester()
    private let lock = NSLock()
    private let cache = NSCache<NSString, UIImage>()
    private var failures: [String: TimeInterval] = [:] // cacheKey -> failure timestamp
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private let gate = ThumbnailGate(limit: 2) // at most 2 concurrent FFmpeg/AVAsset decodes

    private enum LoadStart {
        case cached(UIImage)
        case failed
        case pending(Task<UIImage?, Never>)
        case started(Task<UIImage?, Never>)
    }

    /// Cache key includes file size and modification date so overwritten files get fresh thumbnails.
    private func key(for url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? 0
        let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(mtime)"
    }

    func cachedImage(for url: URL) -> UIImage? {
        let k = key(for: url)
        lock.lock()
        defer { lock.unlock() }
        return cache.object(forKey: k as NSString)
    }

    /// Synchronous so NSLock is never touched directly from an async context.
    private func beginLoad(key k: String, url: URL) -> LoadStart {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache.object(forKey: k as NSString) {
            return .cached(cached)
        }
        // Negative cache (30 min): avoid re-decoding broken files every time a cell scrolls back into view
        if let failedAt = failures[k], Date().timeIntervalSince1970 - failedAt < 1800 {
            return .failed
        }
        if let existing = inFlight[k] {
            return .pending(existing)
        }
        let gate = self.gate
        let task = Task<UIImage?, Never>.detached(priority: .utility) {
            await gate.acquire()
            let image = await generateThumbnail(for: url)
            await gate.release()
            return image
        }
        inFlight[k] = task
        return .started(task)
    }

    private func finishLoad(key k: String, result: UIImage?) {
        lock.lock()
        defer { lock.unlock() }
        inFlight.removeValue(forKey: k)
        if let result {
            cache.setObject(result, forKey: k as NSString)
        } else {
            failures[k] = Date().timeIntervalSince1970
        }
    }

    func load(for url: URL) async -> UIImage? {
        let k = key(for: url)
        switch beginLoad(key: k, url: url) {
        case .cached(let image):
            return image
        case .failed:
            return nil
        case .pending(let task):
            return await task.value
        case .started(let task):
            let result = await task.value
            finishLoad(key: k, result: result)
            return result
        }
    }
}

nonisolated private func generateThumbnail(for url: URL) async -> UIImage? {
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

nonisolated private func extractArtworkImage(from asset: AVAsset) -> UIImage? {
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
nonisolated private func quickLookThumbnail(for url: URL, size: CGSize) async -> UIImage? {
    let scale: CGFloat = 2.0
    let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: scale, representationTypes: .thumbnail)
    return await withCheckedContinuation { continuation in
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
            continuation.resume(returning: rep?.uiImage)
        }
    }
}

// MARK: - Media type helpers

nonisolated private func isPlayableMedia(_ url: URL) -> Bool {
    let ext = url.pathExtension.lowercased()
    if ["mp4","m4v","mov","mkv","webm","avi","flv","wmv","ts","m2ts","3gp","3g2","ogv"].contains(ext) { return true }
    if ["mp3","m4a","aac","flac","wav","opus","ogg","oga","alac","aiff"].contains(ext) { return true }
    if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
        if type.conforms(to: .movie) || type.conforms(to: .video) || type.conforms(to: .audio) { return true }
    }
    return false
}

// MARK: - Resume helpers

nonisolated private func resumeKey(for url: URL) -> String { "resume_\(url.absoluteString)" }

nonisolated private func resumePercent(for url: URL) async -> Double? {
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

nonisolated private func fileSizeString(_ url: URL) -> String {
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

nonisolated private func ffmpegThumbnail(for url: URL, maxSize: CGFloat) -> UIImage? {
    var inputCtx: UnsafeMutablePointer<AVFormatContext>? = nil
    guard avformat_open_input(&inputCtx, url.path, nil, nil) == 0, let fmt = inputCtx else { return nil }
    defer {
        var c: UnsafeMutablePointer<AVFormatContext>? = fmt
        avformat_close_input(&c)
    }
    guard avformat_find_stream_info(fmt, nil) >= 0 else { return nil }
    // Seek to ~10% duration to avoid black intro frames (1 = AVSEEK_FLAG_BACKWARD)
    let durationUs = fmt.pointee.duration
    if durationUs > 0 {
        _ = av_seek_frame(fmt, -1, durationUs / 10, 1)
    }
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
    guard bytesPerRow >= Int(dstW) * 4 else { return nil }
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    // Copy pixel bytes into owned Data so CGImage never references freed AVFrame memory
    let pixelData = Data(bytes: base, count: bytesPerRow * Int(dstH))
    guard let provider = CGDataProvider(data: pixelData as CFData),
          let cgImage = CGImage(
            width: Int(dstW), height: Int(dstH),
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
          ) else { return nil }
    return UIImage(cgImage: cgImage)
}

// MARK: - Move destination picker

private struct MoveDestinationView: View {
    let target: URL
    @ObservedObject var linkedFolders: LinkedFoldersStore
    let onPick: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var current: URL
    @State private var subfolders: [URL] = []

    init(target: URL, linkedFolders: LinkedFoldersStore, onPick: @escaping (URL) -> Void) {
        self.target = target
        _linkedFolders = ObservedObject(wrappedValue: linkedFolders)
        self.onPick = onPick
        _current = State(initialValue: documentsDirectory())
    }

    /// 可跳转的位置：Documents 根 + 已绑定的外部文件夹
    private var roots: [(name: String, url: URL)] {
        var list: [(name: String, url: URL)] = [("我的文件", documentsDirectory())]
        for item in linkedFolders.items {
            if let u = linkedFolders.url(for: item) {
                list.append((item.name, u))
            }
        }
        return list
    }

    private var isTargetDirectory: Bool {
        (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private var parentPath: String {
        target.deletingLastPathComponent().standardizedFileURL.path
    }

    private var canPickHere: Bool {
        let cur = current.standardizedFileURL.path
        if cur == parentPath { return false }
        if isTargetDirectory {
            let t = target.standardizedFileURL.path
            if cur == t || cur.hasPrefix(t + "/") { return false }
        }
        return true
    }

    private var pickTitle: String {
        let cur = current.standardizedFileURL.path
        if cur == parentPath { return "已在当前目录" }
        if !canPickHere { return "不能移动到自身或其子目录" }
        return "移动到「\(current.lastPathComponent)」"
    }

    var body: some View {
        NavigationView {
            List {
                Section("位置") {
                    ForEach(roots, id: \.url) { root in
                        Button {
                            current = root.url
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(Color.accentColor)
                                Text(root.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if current.standardizedFileURL.path == root.url.standardizedFileURL.path {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
                Section {
                    Button {
                        guard canPickHere else { return }
                        onPick(current)
                        dismiss()
                    } label: {
                        Label(pickTitle, systemImage: "folder.fill.badge.plus")
                    }
                    .disabled(!canPickHere)
                } footer: {
                    Text(current.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Section("子文件夹") {
                    if subfolders.isEmpty {
                        Text("没有子文件夹")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(subfolders, id: \.self) { folder in
                            Button {
                                current = folder
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(Color.accentColor)
                                    Text(folder.lastPathComponent)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("移动到…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear(perform: loadSubfolders)
            .onChange(of: current) { _ in loadSubfolders() }
        }
        .navigationViewStyle(.stack)
    }

    private func loadSubfolders() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let items = (try? fm.contentsOfDirectory(at: current, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        let targetPath = target.standardizedFileURL.path
        subfolders = items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false }
            .filter { !(isTargetDirectory && $0.standardizedFileURL.path == targetPath) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}
