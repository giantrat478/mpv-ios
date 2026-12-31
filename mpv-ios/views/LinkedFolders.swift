//
//  LinkedFolders.swift
//  mpv-ios
//
//  Persist folders picked from the Files app via security-scoped bookmarks.
//

import Foundation
import Combine

struct LinkedFolder: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var bookmark: Data
}

final class LinkedFoldersStore: ObservableObject {
    @Published private(set) var items: [LinkedFolder] = []
    private var resolvedURLs: [UUID: URL] = [:]
    private let storageKey = "linkedFolders"

    init() {
        load()
    }

    func url(for item: LinkedFolder) -> URL? {
        resolvedURLs[item.id]
    }

    /// Bind a folder picked from the Files app. Keeps the security-scoped access
    /// open for the whole app session. Returns an error message on failure.
    func add(_ url: URL) -> String? {
        let didStart = url.startAccessingSecurityScopedResource()
        let standardized = url.standardizedFileURL
        if resolvedURLs.values.contains(where: { $0.standardizedFileURL.path == standardized.path }) {
            if didStart { url.stopAccessingSecurityScopedResource() }
            return "该文件夹已经绑定过了"
        }
        do {
            let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            let item = LinkedFolder(id: UUID(), name: url.lastPathComponent, bookmark: bookmark)
            items.append(item)
            resolvedURLs[item.id] = url
            save()
            return nil
        } catch {
            if didStart { url.stopAccessingSecurityScopedResource() }
            return "无法保存访问权限：\(error.localizedDescription)"
        }
    }

    /// Remove the binding only; files on disk are untouched.
    func remove(_ item: LinkedFolder) {
        if let url = resolvedURLs.removeValue(forKey: item.id) {
            url.stopAccessingSecurityScopedResource()
        }
        items.removeAll { $0.id == item.id }
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let saved = try? JSONDecoder().decode([LinkedFolder].self, from: data) else { return }
        var loaded: [LinkedFolder] = []
        var changed = false
        for var item in saved {
            var isStale = false
            // 书签解析失败的条目仍保留在列表中，让用户能看到并解除绑定（避免永久残留无法删除）
            guard let url = try? URL(resolvingBookmarkData: item.bookmark, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &isStale) else {
                loaded.append(item)
                continue
            }
            _ = url.startAccessingSecurityScopedResource()
            resolvedURLs[item.id] = url
            if isStale,
               let refreshed = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
                item.bookmark = refreshed
                changed = true
            }
            loaded.append(item)
        }
        items = loaded
        if changed { save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}
