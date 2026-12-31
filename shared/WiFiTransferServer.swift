//
//  WiFiTransferServer.swift
//  shared
//

import Foundation
import Combine
import Network
import Darwin

struct ActiveTransfer: Identifiable {
    let id: UUID
    var displayName: String   // filename (best-effort, parsed early)
    var totalBytes: Int       // from Content-Length
    var progress: Double      // 0.0 – 1.0
    var savedURL: URL?        // set once the file is written to disk
}

/// Per-connection upload state. Only accessed on WiFiTransferServer.queue.
/// Owns a temporary raw-body file so memory usage stays bounded (~64 KB) regardless of video size.
/// Cleans up the temporary file automatically on deinit.
nonisolated private final class UploadSession: @unchecked Sendable {
    let id = UUID()
    let conn: NWConnection
    let contentLength: Int
    let boundary: Data?
    let tempURL: URL
    var fileHandle: FileHandle?
    var bodyReceived: Int = 0
    var lastReportedProgress: Double = -1
    var transferRegistered = false
    var finished = false

    init(conn: NWConnection, contentLength: Int, boundary: Data?) {
        self.conn = conn
        self.contentLength = contentLength
        self.boundary = boundary
        self.tempURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("mpv_wifi_\(UUID().uuidString).upload")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        self.fileHandle = try? FileHandle(forWritingTo: tempURL)
    }

    deinit {
        try? fileHandle?.close()
        try? FileManager.default.removeItem(at: tempURL)
    }
}

@MainActor
final class WiFiTransferServer: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var importedCount = 0
    @Published private(set) var activeTransfers: [ActiveTransfer] = []
    nonisolated(unsafe) private var _localPort: UInt16 = 8080
    var localPort: UInt16 { _localPort }

    private var listener: NWListener?

    nonisolated(unsafe) private let queue = DispatchQueue(label: "mpv.wifi-transfer", qos: .userInitiated)
    nonisolated private let processQueue = DispatchQueue(label: "mpv.wifi-transfer.process", qos: .utility)

    // Accessed only on `queue`.
    nonisolated(unsafe) private var sessions: [UUID: UploadSession] = [:]

    // MARK: - Lifecycle

    func start(port: UInt16 = 8080) {
        stop()
        _localPort = port
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            listener = try NWListener(using: params, on: nwPort)
        } catch {
            print("[WiFiServer] Failed to create listener: \(error)")
            return
        }
        listener?.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in self?.isRunning = (state == .ready) }
        }
        listener?.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        listener?.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        queue.async { [weak self] in
            guard let self else { return }
            for session in self.sessions.values {
                session.finished = true
                session.conn.cancel()
            }
            self.sessions.removeAll()
        }
    }

    var localURL: String {
        "http://\(localIPAddress() ?? "未知"):\(localPort)"
    }

    // MARK: - HTTP header phase

    nonisolated private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHeader(conn: conn, buffer: Data())
    }

    nonisolated private func receiveHeader(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
            guard let self, error == nil else { conn.cancel(); return }
            var buf = buffer
            if let d = chunk { buf.append(d) }

            guard let headEnd = buf.range(of: Data("\r\n\r\n".utf8)) else {
                // Reject oversized headers (64 KB cap)
                if buf.count > 65_536 || isComplete {
                    self.send(conn: conn, status: 400, contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8))
                } else {
                    self.receiveHeader(conn: conn, buffer: buf)
                }
                return
            }

            let headData = Data(buf[..<headEnd.lowerBound])
            let headStr = String(data: headData, encoding: .utf8) ?? ""
            let lines = headStr.components(separatedBy: "\r\n")
            let tokens = (lines.first ?? "").components(separatedBy: " ")
            guard tokens.count >= 2 else {
                self.send(conn: conn, status: 400, contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8))
                return
            }
            let method = tokens[0].uppercased()
            let path = tokens[1].components(separatedBy: "?").first ?? tokens[1]

            if method == "GET" {
                switch path {
                case "/":
                    self.send(conn: conn, status: 200, contentType: "text/html; charset=utf-8", body: Data(self.uploadPageHTML().utf8))
                default:
                    self.send(conn: conn, status: 404, contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8))
                }
                return
            }

            guard method == "POST", path == "/upload" else {
                self.send(conn: conn, status: 404, contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8))
                return
            }

            // Case-insensitive header lookup
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].lowercased().trimmingCharacters(in: .whitespaces)
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
            guard let clStr = headers["content-length"], let cl = Int(clStr), cl > 0 else {
                self.send(conn: conn, status: 400, contentType: "text/plain; charset=utf-8", body: Data("缺少有效的 Content-Length".utf8))
                return
            }

            // Parse multipart boundary (strip optional quotes)
            var boundaryData: Data? = nil
            if let ct = headers["content-type"], let bRange = ct.range(of: "boundary=") {
                var bVal = String(ct[bRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                // Strip trailing parameters if any, and surrounding quotes
                if let semi = bVal.firstIndex(of: ";") { bVal = String(bVal[..<semi]) }
                bVal = bVal.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                if !bVal.isEmpty { boundaryData = Data(("--" + bVal).utf8) }
            }

            let session = UploadSession(conn: conn, contentLength: cl, boundary: boundaryData)
            self.sessions[session.id] = session

            // Register in-flight transfer immediately using X-Filename when available
            var initialName = "正在上传\u{2026}"
            if let encoded = headers["x-filename"], let decoded = encoded.removingPercentEncoding, !decoded.isEmpty {
                initialName = Self.sanitizeFilename(decoded)
            }
            session.transferRegistered = true
            let sid = session.id
            let total = session.contentLength
            let displayName = initialName
            Task { @MainActor [weak self] in
                self?.activeTransfers.append(ActiveTransfer(id: sid, displayName: displayName, totalBytes: total, progress: 0))
            }

            // Body bytes may already be buffered after \r\n\r\n
            let bodyStart = headEnd.upperBound
            let initialBody = bodyStart < buf.endIndex ? Data(buf[bodyStart...]) : Data()
            self.writeBodyChunk(Data(initialBody), session: session)
            if session.finished { return }
            if session.bodyReceived >= session.contentLength {
                self.finishUpload(session: session)
            } else if isComplete {
                session.finished = true
                session.conn.cancel()
                self.removeSessionAndRow(session)
            } else {
                self.receiveBody(session: session)
            }
        }
    }

    // MARK: - Streaming body accumulation (bounded memory)

    nonisolated private func writeBodyChunk(_ data: Data, session: UploadSession) {
        guard !data.isEmpty, !session.finished else { return }
        let remaining = session.contentLength - session.bodyReceived
        guard remaining > 0 else { return }
        let slice = data.count > remaining ? data.prefix(remaining) : data
        do {
            try session.fileHandle?.write(contentsOf: Data(slice))
        } catch {
            // 磁盘满等写入错误：终止该连接并清理临时文件，避免数据损坏或异常退出
            print("[WiFiServer] Body write failed: \(error)")
            session.finished = true
            session.conn.cancel()
            removeSessionAndRow(session)
            return
        }
        session.bodyReceived += slice.count

        // Throttle progress updates to ~1% steps to avoid flooding MainActor
        let pct = min(Double(session.bodyReceived) / Double(max(session.contentLength, 1)), 1.0)
        if session.lastReportedProgress < 0 || pct - session.lastReportedProgress >= 0.01 || pct >= 1.0 {
            session.lastReportedProgress = pct
            let sid = session.id
            Task { @MainActor [weak self] in
                guard let self, let idx = self.activeTransfers.firstIndex(where: { $0.id == sid }) else { return }
                self.activeTransfers[idx].progress = pct
            }
        }
    }

    nonisolated private func receiveBody(session: UploadSession) {
        session.conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            guard !session.finished, error == nil else {
                session.finished = true
                self.removeSessionAndRow(session)
                return
            }
            if let d = chunk { self.writeBodyChunk(d, session: session) }

            if session.bodyReceived >= session.contentLength {
                self.finishUpload(session: session)
            } else if isComplete {
                session.finished = true
                session.conn.cancel()
                self.removeSessionAndRow(session)
            } else {
                self.receiveBody(session: session)
            }
        }
    }

    nonisolated private func removeSessionAndRow(_ session: UploadSession) {
        let sid = session.id
        self.sessions.removeValue(forKey: sid) // deinit cleans up temp file
        Task { @MainActor [weak self] in
            self?.activeTransfers.removeAll { $0.id == sid }
        }
    }

    // MARK: - Upload parsing & saving (off network queue, off main thread)

    nonisolated private func finishUpload(session: UploadSession) {
        session.finished = true
        try? session.fileHandle?.close()
        session.fileHandle = nil

        let tempURL = session.tempURL
        let boundary = session.boundary
        let conn = session.conn

        // Keep temp file until processing finishes, then remove via session deinit
        processQueue.async { [weak self] in
            guard let self else { return }
            var saved: [(url: URL, name: String)] = []
            var skipped = 0
            var failureReason: String?

            if let boundary {
                do {
                    let result = try Self.extractMultipartFiles(from: tempURL, boundary: boundary)
                    saved = result.saved
                    skipped = result.skipped
                } catch {
                    failureReason = "文件解析或写入失败：\(error.localizedDescription)"
                }
            } else {
                failureReason = "缺少 multipart boundary"
            }

            let savedFiles = saved
            let skippedCount = skipped
            let failReason = failureReason
            let sessionID = session.id
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeTransfers.removeAll { $0.id == sessionID }
                // Release session (deinit removes temp body file)
                self.queue.async { self.sessions.removeValue(forKey: sessionID) }

                if !savedFiles.isEmpty {
                    self.importedCount += savedFiles.count
                    var newIDs: [UUID] = []
                    for (url, name) in savedFiles {
                        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        let newID = UUID()
                        newIDs.append(newID)
                        self.activeTransfers.append(ActiveTransfer(id: newID, displayName: name, totalBytes: bytes, progress: 1.0, savedURL: url))
                    }
                    let idsToRemove = newIDs
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        self?.activeTransfers.removeAll { idsToRemove.contains($0.id) }
                    }

                    let extra = skippedCount > 0 ? "（跳过 \(skippedCount) 个不支持的文件）" : ""
                    let msg = "已接收 \(savedFiles.count) 个文件\(extra)"
                    self.send(conn: conn, status: 200, contentType: "text/plain; charset=utf-8", body: Data(msg.utf8))
                } else {
                    let msg = failReason ?? (skippedCount > 0 ? "未收到受支持的文件（仅支持常见音视频格式）" : "未收到受支持的文件")
                    self.send(conn: conn, status: 400, contentType: "text/plain; charset=utf-8", body: Data(msg.utf8))
                }
            }
        }
    }

    /// Supported media extensions — mirrors BrowseView.isPlayableMedia so every received file appears in the list.
    nonisolated private static let supportedExts: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "wmv", "ts", "m2ts", "3gp", "3g2", "ogv",
        "mp3", "m4a", "aac", "flac", "wav", "opus", "ogg", "oga", "alac", "aiff"
    ]

    nonisolated private static func sanitizeFilename(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let last = normalized.components(separatedBy: "/").last ?? ""
        let cleaned = last
            .components(separatedBy: CharacterSet.controlCharacters).joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if cleaned.isEmpty || cleaned == ".." || cleaned == "." { return "upload" }
        // Cap filename length to avoid filesystem limits (keep extension)
        if cleaned.count > 180 {
            let ext = (cleaned as NSString).pathExtension
            let base = (cleaned as NSString).deletingPathExtension
            let prefix = base.prefix(160)
            return ext.isEmpty ? String(prefix) : "\(prefix).\(ext)"
        }
        return cleaned
    }

    nonisolated private static func extractFilename(fromPartHeader header: String) -> String? {
        // RFC 5987 filename*=UTF-8''...
        if let starRange = header.range(of: "filename*=UTF-8''", options: .caseInsensitive) {
            let tail = header[starRange.upperBound...]
            let end = tail.range(of: ";")?.lowerBound ?? tail.endIndex
            let encoded = String(tail[..<end]).trimmingCharacters(in: .whitespaces)
            if let decoded = encoded.removingPercentEncoding, !decoded.isEmpty { return decoded }
            if !encoded.isEmpty { return encoded }
        }
        if let fnRange = header.range(of: "filename=\""),
           let fnEnd = header[fnRange.upperBound...].firstIndex(of: "\"") {
            let name = String(header[fnRange.upperBound..<fnEnd])
            return name.isEmpty ? nil : name
        }
        return nil
    }

    nonisolated private static func findBytes(in fh: FileHandle, needle: Data, from start: UInt64, upperBound: UInt64) -> UInt64? {
        guard !needle.isEmpty, start < upperBound else { return nil }
        var pos = start
        var overlap = Data()
        let chunkSize = 4 * 1024 * 1024
        while pos < upperBound {
            let toRead = Int(min(UInt64(chunkSize), upperBound - pos))
            do {
                try fh.seek(toFileOffset: pos)
                guard let data = try fh.read(upToCount: toRead), !data.isEmpty else { break }
                var combined = overlap
                combined.append(data)
                if let r = combined.range(of: needle) {
                    let globalIndex = pos - UInt64(overlap.count) + UInt64(r.lowerBound)
                    return globalIndex
                }
                let keep = max(0, needle.count - 1)
                overlap = keep > 0 ? Data(data.suffix(min(keep, data.count))) : Data()
                pos += UInt64(data.count)
            } catch {
                break
            }
        }
        return nil
    }

    nonisolated private static func uniqueDestination(for cleanName: String, in folder: URL) -> URL {
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent(cleanName, isDirectory: false)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        let base = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        var counter = 2
        while fm.fileExists(atPath: candidate.path) && counter < 100_000 {
            let name = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = folder.appendingPathComponent(name, isDirectory: false)
            counter += 1
        }
        return candidate
    }

    nonisolated private static func copyPart(from src: FileHandle, offset: UInt64, length: UInt64, to dest: URL) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: dest.path, contents: nil) else {
            throw NSError(domain: "WiFiUpload", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建目标文件"])
        }
        let out = try FileHandle(forWritingTo: dest)
        defer { try? out.close() }
        var remaining = length
        var pos = offset
        do {
            while remaining > 0 {
                let toRead = Int(min(UInt64(4 * 1024 * 1024), remaining))
                try src.seek(toFileOffset: pos)
                guard let chunk = try src.read(upToCount: toRead), !chunk.isEmpty else { break }
                try out.write(contentsOf: chunk)
                pos += UInt64(chunk.count)
                remaining -= UInt64(chunk.count)
            }
            try out.synchronize()
        } catch {
            try? out.close()
            try? fm.removeItem(at: dest)
            throw error
        }
    }

    /// Stream-extract multipart parts from the temporary raw body file without loading whole files into RAM.
    nonisolated private static func extractMultipartFiles(from bodyURL: URL, boundary: Data) throws -> (saved: [(url: URL, name: String)], skipped: Int) {
        let fh = try FileHandle(forReadingFrom: bodyURL)
        defer { try? fh.close() }
        let fileSize = try fh.seekToEnd()
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let mpvFolder = docs.appendingPathComponent("MPV", isDirectory: true)
        try fm.createDirectory(at: mpvFolder, withIntermediateDirectories: true)

        // `boundary` already includes the leading "--", so prefix only CRLF here
        let nextMarker = Data("\r\n".utf8) + boundary
        guard let firstBound = findBytes(in: fh, needle: boundary, from: 0, upperBound: min(fileSize, 1024 * 1024)) else {
            return ([], 1)
        }

        var cursor = firstBound + UInt64(boundary.count)
        var saved: [(url: URL, name: String)] = []
        var skipped = 0

        while cursor < fileSize {
            try fh.seek(toFileOffset: cursor)
            let probe = try fh.read(upToCount: 4) ?? Data()
            if probe.starts(with: Data("--".utf8)) { break } // final boundary "--boundary--"
            if probe.starts(with: Data("\r\n".utf8)) { cursor += 2 }

            let headerLimit = min(fileSize, cursor + 64 * 1024)
            guard let headEnd = findBytes(in: fh, needle: Data("\r\n\r\n".utf8), from: cursor, upperBound: headerLimit) else { break }
            guard headEnd > cursor else { break }
            let headerLen = Int(headEnd - cursor)
            try fh.seek(toFileOffset: cursor)
            let headerData = try fh.read(upToCount: headerLen) ?? Data()
            let headerStr = String(data: headerData, encoding: .utf8) ?? ""
            let dataStart = headEnd + 4

            guard let markerPos = findBytes(in: fh, needle: nextMarker, from: dataStart, upperBound: fileSize) else {
                // Incomplete trailing part — abort instead of saving truncated video
                break
            }
            let partLength = markerPos > dataStart ? markerPos - dataStart : 0
            // Keep invariant: cursor always points right AFTER the "--boundary" delimiter
            let nextCursor = markerPos + 2 + UInt64(boundary.count)

            if let rawName = extractFilename(fromPartHeader: headerStr), partLength > 0 {
                let clean = sanitizeFilename(rawName)
                let ext = (clean as NSString).pathExtension.lowercased()
                if supportedExts.contains(ext) {
                    let dest = uniqueDestination(for: clean, in: mpvFolder)
                    do {
                        try copyPart(from: fh, offset: dataStart, length: partLength, to: dest)
                        saved.append((url: dest, name: dest.lastPathComponent))
                    } catch {
                        print("[WiFiServer] Failed to save part \(clean): \(error)")
                    }
                } else {
                    skipped += 1
                }
            }

            cursor = nextCursor
        }

        return (saved, skipped)
    }

    // MARK: - HTTP helpers

    nonisolated private func send(conn: NWConnection, status: Int, contentType: String = "text/plain; charset=utf-8", body: Data) {
        let statusText: String
        switch status {
        case 200: statusText = "OK"
        case 400: statusText = "Bad Request"
        case 404: statusText = "Not Found"
        default:  statusText = "Error"
        }
        let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let response = Data(header.utf8) + body
        conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
    }

    // MARK: - Upload page HTML

    nonisolated private func uploadPageHTML() -> String {
        let ip = localIPAddress() ?? "此设备"
        let port = _localPort
        let lines: [String] = [
            "<!DOCTYPE html><html>",
            "<head>",
            "<meta charset=\"utf-8\">",
            "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
            "<title>mpv \u{2013} WiFi 传输</title>",
            "<style>",
            "*{box-sizing:border-box}",
            "body{margin:0;font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#111;color:#eee;display:flex;flex-direction:column;align-items:center;min-height:100vh;padding:24px;text-align:center}",
            "h1{font-size:22px;font-weight:600;margin:0 0 6px}",
            ".sub{color:#888;font-size:14px;margin:0 0 28px}",
            ".drop{border:2px dashed #444;border-radius:16px;padding:48px 32px;cursor:pointer;transition:border-color .2s,background .2s;width:100%;max-width:480px}",
            ".drop.over{border-color:#722A72;background:rgba(114,42,114,.1)}",
            ".drop-title{font-size:17px;margin:0 0 6px}",
            ".drop-hint{color:#666;font-size:13px;margin:0}",
            "input[type=file]{display:none}",
            "#queue{width:100%;max-width:480px;margin-top:16px}",
            ".item{display:flex;flex-direction:column;align-items:flex-start;background:#1c1c1e;border-radius:10px;padding:10px 14px;margin-bottom:8px;text-align:left}",
            ".item-name{font-size:14px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:100%}",
            ".item-sub{font-size:12px;color:#888;margin-top:2px;word-break:break-all}",
            ".bar-track{width:100%;height:4px;background:#2c2c2e;border-radius:2px;margin-top:8px;overflow:hidden}",
            ".bar-fill{height:100%;width:0%;background:#722A72;border-radius:2px;transition:width .1s linear}",
            ".ok .bar-fill{background:#30d158}",
            ".err .bar-fill{background:#ff453a}",
            "</style></head>",
            "<body>",
            "<h1>WiFi 传输</h1>",
            "<p class=\"sub\">\(ip):\(port)</p>",
            "<div class=\"drop\" id=\"drop\" onclick=\"document.getElementById('fi').click()\">",
            "<p class=\"drop-title\">将视频或音频文件拖到此处</p>",
            "<p class=\"drop-hint\">或点击选择文件（保存到 App 内 MPV 文件夹）</p>",
            "<input type=\"file\" id=\"fi\" accept=\"video/*,audio/*,.mkv,.flac,.opus,.ogg,.m4v,.webm,.ts\" multiple>",
            "</div>",
            "<div id=\"queue\"></div>",
            "<script>",
            "const drop=document.getElementById('drop');",
            "const queue=document.getElementById('queue');",
            "drop.addEventListener('dragover',e=>{e.preventDefault();drop.classList.add('over')});",
            "drop.addEventListener('dragleave',()=>drop.classList.remove('over'));",
            "drop.addEventListener('drop',e=>{e.preventDefault();drop.classList.remove('over');go(e.dataTransfer.files)});",
            "document.getElementById('fi').addEventListener('change',e=>{go(e.target.files);e.target.value='';});",
            "function fmt(b){if(b<1024)return b+'B';if(b<1048576)return(b/1024).toFixed(1)+'KB';return(b/1048576).toFixed(1)+'MB';}",
            "function esc(s){return String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/\"/g,'&quot;');}",
            "function go(files){",
            "  Array.from(files).forEach(f=>uploadOne(f));",
            "}",
            "function uploadOne(f){",
            "  const card=document.createElement('div');",
            "  card.className='item';",
            "  card.innerHTML='<div class=\"item-name\">'+esc(f.name)+'</div><div class=\"item-sub\">0 B / '+fmt(f.size)+'</div><div class=\"bar-track\"><div class=\"bar-fill\"></div></div>';",
            "  queue.appendChild(card);",
            "  const fill=card.querySelector('.bar-fill');",
            "  const sub=card.querySelector('.item-sub');",
            "  const fd=new FormData();",
            "  fd.append('file',f);",
            "  const xhr=new XMLHttpRequest();",
            "  xhr.open('POST','/upload');",
            "  xhr.setRequestHeader('X-Filename',encodeURIComponent(f.name));",
            "  xhr.upload.onprogress=e=>{",
            "    if(!e.lengthComputable)return;",
            "    const pct=e.loaded/e.total*100;",
            "    fill.style.width=pct+'%';",
            "    sub.textContent=fmt(e.loaded)+' / '+fmt(f.size);",
            "  };",
            "  xhr.onload=()=>{",
            "    if(xhr.status>=200&&xhr.status<300){",
            "      fill.style.width='100%';",
            "      sub.textContent=fmt(f.size)+(xhr.responseText&&xhr.responseText.indexOf('跳过')>=0?' · 部分文件已跳过':'');",
            "      card.classList.add('ok');",
            "      setTimeout(()=>{card.style.transition='opacity .4s';card.style.opacity='0';setTimeout(()=>card.remove(),400);},1500);",
            "    }else{",
            "      card.classList.add('err');",
            "      fill.style.width='100%';",
            "      const msg=(xhr.responseText||'').trim();",
            "      sub.textContent='上传失败'+(msg?('：'+msg):('（HTTP '+xhr.status+'）'));",
            "    }",
            "  };",
            "  xhr.onerror=()=>{card.classList.add('err');sub.textContent='网络错误，上传失败';};",
            "  xhr.send(fd);",
            "}",
            "</script></body></html>"
        ]
        return lines.joined(separator: "\n")
    }

    // MARK: - Local IP

    nonisolated func localIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr = ifaddr
        while let current = ptr {
            let iface = current.pointee
            if let sa = iface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: iface.ifa_name)
                if name == "en0" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(sa,
                                socklen_t(sa.pointee.sa_len),
                                &hostname, socklen_t(hostname.count),
                                nil, 0, NI_NUMERICHOST)
                    address = String(cString: hostname)
                }
            }
            ptr = current.pointee.ifa_next
        }
        return address
    }
}
