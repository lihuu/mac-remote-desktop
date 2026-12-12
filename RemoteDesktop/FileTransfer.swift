//
//  FileTransfer.swift
//  MacRemoteDesktop
//
//  拖放文件与文件夹传输：
//    · 独立 TCP 文件通道（不阻塞键鼠控制流与视频流），支持大文件分块流式传输；
//    · 帧格式：[1B type][4B big-endian length][payload]；
//    · 被控端先流式暂存到临时目录，传输完成后结合落点坐标（访达窗口 / 桌面 / 下载兜底）
//      做防覆盖重命名并原子移入目标目录；未完成的连接中断会自动清理暂存目录。
//

import Foundation
import AppKit
import Network
@preconcurrency import CoreGraphics
@preconcurrency import ApplicationServices

// MARK: - 文件通道协议定义

enum FilePacketType: UInt8 {
    case batchStart = 1
    case entryStart = 2
    case fileChunk = 3
    case entryEnd = 4
    case batchEnd = 5
    case batchComplete = 11
}

struct FileBatchHeader: Codable, Equatable {
    var batchID: String
    var dropX: Double
    var dropY: Double
    var totalBytes: UInt64
    var itemCount: Int
}

struct FileEntryHeader: Codable, Equatable {
    var relativePath: String
    var isDirectory: Bool
    var size: UInt64
    var posixPermissions: UInt16?
    var modificationTime: Double?
}

enum FileDropDestinationKind: String, Codable, Equatable {
    case finderWindow
    case desktop
    case downloads
}

struct FileBatchResult: Codable, Equatable {
    var success: Bool
    var destinationPath: String?
    var destinationKind: FileDropDestinationKind?
    var savedNames: [String]
    var errorMessage: String?
}

struct FileTransferState: Equatable {
    var isDraggingOver: Bool = false
    var dragItemCount: Int = 0
    var isTransferring: Bool = false
    var currentFileName: String = ""
    var totalItems: Int = 0
    var bytesSent: UInt64 = 0
    var totalBytes: UInt64 = 0
    var resultMessage: String? = nil
    var isError: Bool = false

    var progress: Double {
        if totalBytes > 0 {
            return min(max(Double(bytesSent) / Double(totalBytes), 0), 1)
        }
        return isTransferring ? 1 : 0
    }
}

// MARK: - 二进制分帧

enum FilePacketCodec {
    static let maxPacketLength = 16 * 1024 * 1024
    static let chunkSize = 1024 * 1024

    static func encode(type: FilePacketType, payload: Data = Data()) -> Data {
        var data = Data(capacity: 5 + payload.count)
        data.appendU8(type.rawValue)
        data.appendU32BE(UInt32(payload.count))
        if !payload.isEmpty {
            data.append(payload)
        }
        return data
    }

    static func encodeJSON<T: Encodable>(type: FilePacketType, value: T) -> Data? {
        guard let payload = try? JSONEncoder().encode(value) else { return nil }
        return encode(type: type, payload: payload)
    }

    static func sealPacket(_ packet: Data, cipher: SessionAESGCMCipher?) -> Data? {
        guard let cipher else { return packet }
        guard packet.count >= 5 else { return nil }
        let typeRaw = packet.readU8(0)
        let plaintext = packet.subdata(in: 5..<packet.count)
        guard let sealed = cipher.seal(plaintext, authenticating: Data([typeRaw])) else { return nil }
        var out = Data(capacity: 5 + sealed.count)
        out.appendU8(typeRaw)
        out.appendU32BE(UInt32(sealed.count))
        out.append(sealed)
        return out
    }

    static func openPayload(_ payload: Data, typeRaw: UInt8, cipher: SessionAESGCMCipher?) -> Data? {
        guard let cipher else { return payload }
        return cipher.open(payload, authenticating: Data([typeRaw]))
    }
}

final class FilePacketFramer {
    private var buffer = Data()
    private var readOffset = 0
    private(set) var hasProtocolError = false

    func append(_ data: Data) -> [(type: UInt8, payload: Data)] {
        guard !hasProtocolError, !data.isEmpty else { return [] }
        buffer.append(data)
        var packets: [(type: UInt8, payload: Data)] = []

        while buffer.count - readOffset >= 5 {
            let type = buffer.readU8(readOffset)
            let length = Int(buffer.readU32BE(readOffset + 1))
            guard length >= 0, length <= FilePacketCodec.maxPacketLength else {
                hasProtocolError = true
                buffer.removeAll(keepingCapacity: false)
                readOffset = 0
                break
            }
            let total = 5 + length
            guard buffer.count - readOffset >= total else { break }
            let payload: Data
            if length > 0 {
                let start = buffer.startIndex + readOffset + 5
                payload = Data(buffer[start..<(start + length)])
            } else {
                payload = Data()
            }
            packets.append((type, payload))
            readOffset += total
        }

        if readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 128 * 1024)
            readOffset = 0
        } else if readOffset >= 128 * 1024 && readOffset * 2 >= buffer.count {
            buffer.removeSubrange(0..<readOffset)
            readOffset = 0
        }
        return packets
    }

    func reset() {
        buffer.removeAll(keepingCapacity: true)
        readOffset = 0
        hasProtocolError = false
    }
}

// MARK: - 路径安全与防覆盖重命名

enum FileTransferPathHelper {

    /// 校验网络传来的相对路径，拒绝绝对路径、反斜杠、`.`、`..` 及空字符，防止目录穿越。
    static func sanitizeRelativePath(_ raw: String) -> String? {
        guard !raw.isEmpty, !raw.contains("\0"), !raw.hasPrefix("/"), !raw.contains("\\") else {
            return nil
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var cleaned: [String] = []
        cleaned.reserveCapacity(parts.count)
        for part in parts {
            let str = String(part)
            guard !str.isEmpty, str != ".", str != ".." else {
                return nil
            }
            cleaned.append(str)
        }
        return cleaned.joined(separator: "/")
    }

    static func resolvedSafeURL(root: URL, relativePath: String) -> URL? {
        guard let safe = sanitizeRelativePath(relativePath) else { return nil }
        var candidate = root
        for component in safe.split(separator: "/") {
            candidate.appendPathComponent(String(component), isDirectory: false)
        }
        let rootPath = root.standardizedFileURL.path
        let resolvedPath = candidate.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard resolvedPath.hasPrefix(prefix) else { return nil }
        return candidate
    }

    static func uniqueDestinationURL(
        in directory: URL,
        preferredName: String,
        isDirectory: Bool,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        let name = disambiguateName(preferredName, isDirectory: isDirectory) { candidate in
            fileExists(directory.appendingPathComponent(candidate, isDirectory: isDirectory))
        }
        return directory.appendingPathComponent(name, isDirectory: isDirectory)
    }

    static func disambiguateName(
        _ preferredName: String,
        isDirectory: Bool,
        isTaken: (String) -> Bool
    ) -> String {
        if !isTaken(preferredName) {
            return preferredName
        }
        let (stem, ext) = splitName(preferredName, isDirectory: isDirectory)
        var suffix = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) \(suffix)" : "\(stem) \(suffix).\(ext)"
            if !isTaken(candidate) {
                return candidate
            }
            suffix += 1
        }
    }

    private static func splitName(_ name: String, isDirectory: Bool) -> (stem: String, ext: String) {
        guard !isDirectory else { return (name, "") }
        let ns = name as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        // 避免把 `.gitignore` 拆成 `""` + `gitignore`
        if ext.isEmpty || stem.isEmpty {
            return (name, "")
        }
        return (stem, ext)
    }

    private static func posixPermissions(atPath path: String) -> UInt16? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return UInt16(st.st_mode & 0o7777)
    }

    struct ManifestEntry: Equatable {
        let localURL: URL
        let relativePath: String
        let isDirectory: Bool
        let size: UInt64
        let posixPermissions: UInt16?
        let modificationTime: Double?
    }

    struct Manifest: Equatable {
        let entries: [ManifestEntry]
        let totalBytes: UInt64
        let topLevelNames: [String]
    }

    static func buildManifest(from rawURLs: [URL]) -> Manifest {
        let fm = FileManager.default
        var entries: [ManifestEntry] = []
        var totalBytes: UInt64 = 0
        var topLevelNames: [String] = []
        var usedTopNames = Set<String>()
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]

        for rawURL in rawURLs {
            let url = rawURL.resolvingSymlinksInPath()
            var isDirObj: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirObj) else { continue }

            let isDir = isDirObj.boolValue
            let rootName = disambiguateName(url.lastPathComponent, isDirectory: isDir) {
                usedTopNames.contains($0)
            }
            usedTopNames.insert(rootName)
            guard sanitizeRelativePath(rootName) != nil else { continue }
            topLevelNames.append(rootName)

            let rootValues = try? url.resourceValues(forKeys: resourceKeys)
            let perms = posixPermissions(atPath: url.path)
            let mtime = rootValues?.contentModificationDate?.timeIntervalSince1970

            if !isDir {
                let size = UInt64(max(rootValues?.fileSize ?? 0, 0))
                entries.append(ManifestEntry(
                    localURL: url,
                    relativePath: rootName,
                    isDirectory: false,
                    size: size,
                    posixPermissions: perms,
                    modificationTime: mtime
                ))
                totalBytes &+= size
                continue
            }

            entries.append(ManifestEntry(
                localURL: url,
                relativePath: rootName,
                isDirectory: true,
                size: 0,
                posixPermissions: perms,
                modificationTime: mtime
            ))

            let basePath = url.standardizedFileURL.path
            let basePrefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
            guard let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: Array(resourceKeys),
                options: []
            ) else { continue }

            while let child = enumerator.nextObject() as? URL {
                let values = try? child.resourceValues(forKeys: resourceKeys)
                if values?.isSymbolicLink == true {
                    if values?.isDirectory == true {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                let childStdPath = child.standardizedFileURL.path
                guard childStdPath.hasPrefix(basePrefix) else { continue }
                let subRel = String(childStdPath.dropFirst(basePrefix.count))
                let fullRel = "\(rootName)/\(subRel)"
                guard sanitizeRelativePath(fullRel) != nil else { continue }

                let childPerms = posixPermissions(atPath: child.path)
                let childMtime = values?.contentModificationDate?.timeIntervalSince1970

                if values?.isDirectory == true {
                    entries.append(ManifestEntry(
                        localURL: child,
                        relativePath: fullRel,
                        isDirectory: true,
                        size: 0,
                        posixPermissions: childPerms,
                        modificationTime: childMtime
                    ))
                } else if values?.isRegularFile == true {
                    let size = UInt64(max(values?.fileSize ?? 0, 0))
                    entries.append(ManifestEntry(
                        localURL: child,
                        relativePath: fullRel,
                        isDirectory: false,
                        size: size,
                        posixPermissions: childPerms,
                        modificationTime: childMtime
                    ))
                    totalBytes &+= size
                }
            }
        }

        return Manifest(entries: entries, totalBytes: totalBytes, topLevelNames: topLevelNames)
    }
}

// MARK: - 被控端落点识别（访达窗口 / 桌面 / 下载兜底）

enum FileDropTargetResolver {

    struct WindowCandidate: Equatable {
        let ownerPID: Int32
        let bundleIdentifier: String?
        let layer: Int
        let bounds: CGRect
        let alpha: Double
        let isOnScreen: Bool
    }

    enum DropWindowDecision: Equatable {
        case finderWindow(ownerPID: Int32)
        case desktop
        case otherApp
    }

    struct ResolvedTarget: Equatable {
        let directory: URL
        let kind: FileDropDestinationKind
    }

    static let finderBundleID = "com.apple.finder"

    static func decideDropWindow(
        at point: CGPoint,
        windows: [WindowCandidate],
        selfPID: Int32
    ) -> DropWindowDecision {
        for window in windows {
            guard window.isOnScreen,
                  window.alpha > 0.01,
                  window.layer == 0,
                  window.bounds.contains(point) else {
                continue
            }
            if window.ownerPID == selfPID {
                return .otherApp
            }
            if window.bundleIdentifier == finderBundleID {
                return .finderWindow(ownerPID: window.ownerPID)
            }
            return .otherApp
        }
        return .desktop
    }

    static func resolve(at point: CGPoint) -> ResolvedTarget {
        let fm = FileManager.default
        let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        let desktop = fm.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)

        let candidates = currentWindowCandidates()
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let decision = decideDropWindow(at: point, windows: candidates, selfPID: selfPID)

        switch decision {
        case .finderWindow(let pid):
            if let finderDir = finderWindowDirectory(at: point, finderPID: pid),
               isWritableDirectory(finderDir) {
                return ResolvedTarget(directory: finderDir, kind: .finderWindow)
            }
            return ResolvedTarget(directory: downloads, kind: .downloads)
        case .desktop:
            if isWritableDirectory(desktop) {
                return ResolvedTarget(directory: desktop, kind: .desktop)
            }
            return ResolvedTarget(directory: downloads, kind: .downloads)
        case .otherApp:
            return ResolvedTarget(directory: downloads, kind: .downloads)
        }
    }

    static func isWritableDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue else {
            return false
        }
        return FileManager.default.isWritableFile(atPath: url.path)
    }

    private static func currentWindowCandidates() -> [WindowCandidate] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var bundleCache: [Int32: String?] = [:]
        var result: [WindowCandidate] = []
        result.reserveCapacity(rawList.count)

        for info in rawList {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            let isOnScreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true
            let bundleID: String?
            if let cached = bundleCache[pid] {
                bundleID = cached
            } else {
                let resolved = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                bundleCache[pid] = resolved
                bundleID = resolved
            }
            result.append(WindowCandidate(
                ownerPID: pid,
                bundleIdentifier: bundleID,
                layer: layer,
                bounds: bounds,
                alpha: alpha,
                isOnScreen: isOnScreen
            ))
        }
        return result
    }

    private static func finderWindowDirectory(at point: CGPoint, finderPID: Int32) -> URL? {
        guard AXIsProcessTrusted() else { return nil }
        let appElement = AXUIElementCreateApplication(finderPID)

        var hitElement: AXUIElement?
        if AXUIElementCopyElementAtPosition(appElement, Float(point.x), Float(point.y), &hitElement) == .success,
           let hitElement {
            if let windowEl = enclosingWindowElement(from: hitElement),
               let url = documentDirectoryURL(of: windowEl) {
                return url
            }
        }

        // 兜底：遍历 Finder 的 AXWindows，匹配包含该坐标的窗口
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement] else {
            return nil
        }
        for win in axWindows {
            if let frame = frameOfAXElement(win), frame.contains(point),
               let url = documentDirectoryURL(of: win) {
                return url
            }
        }
        return nil
    }

    private static func enclosingWindowElement(from element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<24 {
            guard let el = current else { break }
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success,
               let role = roleRef as? String,
               role == (kAXWindowRole as String) {
                return el
            }
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &winRef) == .success,
               let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() {
                return unsafeBitCast(winRef, to: AXUIElement.self)
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef, CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                break
            }
            current = unsafeBitCast(parentRef, to: AXUIElement.self)
        }
        return nil
    }

    private static func documentDirectoryURL(of windowElement: AXUIElement) -> URL? {
        var docRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(windowElement, kAXDocumentAttribute as CFString, &docRef) == .success,
              let docString = docRef as? String,
              let url = URL(string: docString),
              url.isFileURL else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }
        return url
    }

    private static func frameOfAXElement(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        let posVal = unsafeBitCast(posRef, to: AXValue.self)
        let sizeVal = unsafeBitCast(sizeRef, to: AXValue.self)
        guard AXValueGetValue(posVal, .cgPoint, &point),
              AXValueGetValue(sizeVal, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }
}

// MARK: - 被控端文件接收会话

final class HostFileReceiveSession: @unchecked Sendable {

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let pointMapper: (Double, Double) -> CGPoint
    private let tokenValidator: (Data) -> AuthorizedStreamSession?
    private let onFinished: () -> Void

    private var framer = FilePacketFramer()
    private var authBuffer = Data()
    private var authenticated = false
    private var authTimer: DispatchSourceTimer?
    private var cipher: SessionAESGCMCipher?
    private var stagingDir: URL?
    private var batchHeader: FileBatchHeader?
    private var resolvedTarget: FileDropTargetResolver.ResolvedTarget?
    private var topLevelRoots: [(name: String, isDirectory: Bool)] = []
    private var seenTopLevelNames = Set<String>()

    private var currentEntry: FileEntryHeader?
    private var currentFileHandle: FileHandle?
    private var currentEntryURL: URL?
    private var currentEntryBytes: UInt64 = 0
    private var finished = false

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        pointMapper: @escaping (Double, Double) -> CGPoint,
        tokenValidator: @escaping (Data) -> AuthorizedStreamSession?,
        onFinished: @escaping () -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.pointMapper = pointMapper
        self.tokenValidator = tokenValidator
        self.onFinished = onFinished
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.startAuthTimer()
                self.receiveNext()
            case .failed, .cancelled:
                self.abortCleanup()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        connection.cancel()
        abortCleanup()
    }

    private func startAuthTimer() {
        authTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 3.0)
        timer.setEventHandler { [weak self] in
            guard let self, !self.authenticated, !self.finished else { return }
            MRDLog.log("host file: auth timeout, dropping unauthenticated peer")
            self.connection.cancel()
            self.abortCleanup()
        }
        timer.resume()
        authTimer = timer
    }

    private func receiveNext() {
        guard !finished else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }

            if let data, !data.isEmpty {
                var packetInput = data
                if !self.authenticated {
                    self.authBuffer.append(data)
                    if self.authBuffer.count < StreamAuthPreamble.size {
                        if isComplete || error != nil {
                            self.connection.cancel()
                            self.abortCleanup()
                            return
                        }
                        self.receiveNext()
                        return
                    }
                    let preamble = self.authBuffer.prefix(StreamAuthPreamble.size)
                    guard let token = StreamAuthPreamble.decode(preamble),
                          let session = self.tokenValidator(token) else {
                        MRDLog.log("host file: unauthorized preamble, closing connection")
                        self.connection.cancel()
                        self.abortCleanup()
                        return
                    }
                    self.authenticated = true
                    self.authTimer?.cancel()
                    self.authTimer = nil
                    if session.useEncryption {
                        self.cipher = SessionAESGCMCipher(sessionKey: session.sessionKey, channel: "FILE", isHost: true)
                    }
                    packetInput = Data(self.authBuffer.dropFirst(StreamAuthPreamble.size))
                    self.authBuffer.removeAll(keepingCapacity: false)
                }

                if !packetInput.isEmpty {
                    let packets = self.framer.append(packetInput)
                    if self.framer.hasProtocolError {
                        self.failAndRespond("文件传输协议格式异常")
                        return
                    }
                    for (typeRaw, rawPayload) in packets {
                        guard let payload = FilePacketCodec.openPayload(rawPayload, typeRaw: typeRaw, cipher: self.cipher) else {
                            self.failAndRespond("文件传输加密校验失败")
                            return
                        }
                        if !self.handlePacket(typeRaw: typeRaw, payload: payload) {
                            return
                        }
                    }
                }
            }

            if let error {
                if self.authenticated {
                    self.failAndRespond("接收文件连接中断：\(error.localizedDescription)")
                } else {
                    self.connection.cancel()
                    self.abortCleanup()
                }
                return
            }
            if isComplete {
                if self.authenticated {
                    self.failAndRespond("文件传输未完成即断开")
                } else {
                    self.connection.cancel()
                    self.abortCleanup()
                }
                return
            }
            self.receiveNext()
        }
    }

    private func handlePacket(typeRaw: UInt8, payload: Data) -> Bool {
        guard let type = FilePacketType(rawValue: typeRaw) else {
            failAndRespond("未知文件包类型 \(typeRaw)")
            return false
        }

        switch type {
        case .batchStart:
            guard batchHeader == nil,
                  let header = try? JSONDecoder().decode(FileBatchHeader.self, from: payload) else {
                failAndRespond("批次头解析失败")
                return false
            }
            let staging = FileManager.default.temporaryDirectory
                .appendingPathComponent("MacRD-Drop-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            } catch {
                failAndRespond("创建暂存目录失败：\(error.localizedDescription)")
                return false
            }
            self.stagingDir = staging
            self.batchHeader = header
            let dropPoint = pointMapper(header.dropX, header.dropY)
            self.resolvedTarget = FileDropTargetResolver.resolve(at: dropPoint)
            MRDLog.log("host file: batchStart items=\(header.itemCount) bytes=\(header.totalBytes) drop=\(dropPoint) -> \(self.resolvedTarget?.kind.rawValue ?? "nil") \(self.resolvedTarget?.directory.path ?? "")")
            return true

        case .entryStart:
            guard let stagingDir, currentEntry == nil,
                  let entry = try? JSONDecoder().decode(FileEntryHeader.self, from: payload),
                  let safeRel = FileTransferPathHelper.sanitizeRelativePath(entry.relativePath),
                  let destURL = FileTransferPathHelper.resolvedSafeURL(root: stagingDir, relativePath: safeRel) else {
                failAndRespond("文件条目路径非法")
                return false
            }

            if let topName = safeRel.split(separator: "/").first.map(String.init),
               seenTopLevelNames.insert(topName).inserted {
                let isTopDir = entry.isDirectory || safeRel.contains("/")
                topLevelRoots.append((name: topName, isDirectory: isTopDir))
            }

            let fm = FileManager.default
            do {
                if entry.isDirectory {
                    try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                } else {
                    try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard fm.createFile(atPath: destURL.path, contents: nil) else {
                        failAndRespond("无法创建暂存文件 \(safeRel)")
                        return false
                    }
                    currentFileHandle = try FileHandle(forWritingTo: destURL)
                }
            } catch {
                failAndRespond("写入暂存路径失败：\(error.localizedDescription)")
                return false
            }

            currentEntry = entry
            currentEntryURL = destURL
            currentEntryBytes = 0
            return true

        case .fileChunk:
            guard let entry = currentEntry, !entry.isDirectory, let handle = currentFileHandle else {
                failAndRespond("收到意外的文件分块")
                return false
            }
            let nextBytes = currentEntryBytes &+ UInt64(payload.count)
            guard nextBytes <= entry.size else {
                failAndRespond("文件分块超出声明大小：\(entry.relativePath)")
                return false
            }
            do {
                if !payload.isEmpty {
                    try handle.write(contentsOf: payload)
                }
                currentEntryBytes = nextBytes
                return true
            } catch {
                failAndRespond("写入文件失败：\(error.localizedDescription)")
                return false
            }

        case .entryEnd:
            guard let entry = currentEntry, let destURL = currentEntryURL else {
                failAndRespond("收到意外的 entryEnd")
                return false
            }
            if !entry.isDirectory {
                do {
                    try currentFileHandle?.close()
                } catch {
                    failAndRespond("关闭文件失败：\(error.localizedDescription)")
                    return false
                }
                currentFileHandle = nil
                guard currentEntryBytes == entry.size else {
                    failAndRespond("文件大小不完整：\(entry.relativePath)")
                    return false
                }
            }
            applyMetadata(entry: entry, to: destURL)
            currentEntry = nil
            currentEntryURL = nil
            currentEntryBytes = 0
            return true

        case .batchEnd:
            guard currentEntry == nil, let stagingDir else {
                failAndRespond("批次结束时仍有未完成条目")
                return false
            }
            finalizeBatch(stagingDir: stagingDir)
            return false

        case .batchComplete:
            return true
        }
    }

    private func applyMetadata(entry: FileEntryHeader, to url: URL) {
        var attrs: [FileAttributeKey: Any] = [:]
        if let perms = entry.posixPermissions {
            attrs[.posixPermissions] = NSNumber(value: perms)
        }
        if let mtime = entry.modificationTime {
            attrs[.modificationDate] = Date(timeIntervalSince1970: mtime)
        }
        if !attrs.isEmpty {
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
        }
    }

    private func finalizeBatch(stagingDir: URL) {
        let fm = FileManager.default
        let downloadsDir = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        var target = resolvedTarget ?? FileDropTargetResolver.ResolvedTarget(directory: downloadsDir, kind: .downloads)

        var savedURLs: [URL] = []
        var savedNames: [String] = []

        do {
            try fm.createDirectory(at: target.directory, withIntermediateDirectories: true)
            for item in topLevelRoots {
                let stagedItem = stagingDir.appendingPathComponent(item.name, isDirectory: item.isDirectory)
                guard fm.fileExists(atPath: stagedItem.path) else { continue }
                let destURL = FileTransferPathHelper.uniqueDestinationURL(
                    in: target.directory,
                    preferredName: item.name,
                    isDirectory: item.isDirectory
                )
                do {
                    try fm.moveItem(at: stagedItem, to: destURL)
                    savedURLs.append(destURL)
                    savedNames.append(destURL.lastPathComponent)
                } catch {
                    // 若原目标目录不可写或跨卷移动失败，整体回退到 ~/Downloads（连同本批已移入原目录的项一起迁回，保持结果路径一致）
                    if target.directory != downloadsDir {
                        try fm.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
                        var relocatedURLs: [URL] = []
                        var relocatedNames: [String] = []
                        for prevURL in savedURLs {
                            let isPrevDir = (try? prevURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                            let reloc = FileTransferPathHelper.uniqueDestinationURL(
                                in: downloadsDir,
                                preferredName: prevURL.lastPathComponent,
                                isDirectory: isPrevDir
                            )
                            try fm.moveItem(at: prevURL, to: reloc)
                            relocatedURLs.append(reloc)
                            relocatedNames.append(reloc.lastPathComponent)
                        }
                        savedURLs = relocatedURLs
                        savedNames = relocatedNames

                        let fallbackURL = FileTransferPathHelper.uniqueDestinationURL(
                            in: downloadsDir,
                            preferredName: item.name,
                            isDirectory: item.isDirectory
                        )
                        try fm.moveItem(at: stagedItem, to: fallbackURL)
                        target = FileDropTargetResolver.ResolvedTarget(directory: downloadsDir, kind: .downloads)
                        savedURLs.append(fallbackURL)
                        savedNames.append(fallbackURL.lastPathComponent)
                    } else {
                        throw error
                    }
                }
            }
        } catch {
            failAndRespond("保存文件失败：\(error.localizedDescription)")
            return
        }

        try? fm.removeItem(at: stagingDir)
        self.stagingDir = nil

        if target.kind == .downloads, !savedURLs.isEmpty {
            let urlsToReveal = savedURLs
            DispatchQueue.main.async {
                NSWorkspace.shared.activateFileViewerSelecting(urlsToReveal)
            }
        }

        MRDLog.log("host file: saved \(savedNames.count) item(s) -> \(target.kind.rawValue) \(target.directory.path)")
        let result = FileBatchResult(
            success: true,
            destinationPath: target.directory.path,
            destinationKind: target.kind,
            savedNames: savedNames,
            errorMessage: nil
        )
        sendResultAndClose(result)
    }

    private func failAndRespond(_ message: String) {
        MRDLog.log("host file: failed \(message)")
        cleanupOpenResources()
        let result = FileBatchResult(
            success: false,
            destinationPath: nil,
            destinationKind: nil,
            savedNames: [],
            errorMessage: message
        )
        sendResultAndClose(result)
    }

    private func sendResultAndClose(_ result: FileBatchResult) {
        guard !finished else { return }
        finished = true
        authTimer?.cancel()
        authTimer = nil
        guard let rawPacket = FilePacketCodec.encodeJSON(type: .batchComplete, value: result),
              let packet = FilePacketCodec.sealPacket(rawPacket, cipher: cipher) else {
            connection.cancel()
            onFinished()
            return
        }
        connection.send(content: packet, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.connection.cancel()
            self.onFinished()
        })
    }

    private func abortCleanup() {
        guard !finished else { return }
        finished = true
        authTimer?.cancel()
        authTimer = nil
        cleanupOpenResources()
        onFinished()
    }

    private func cleanupOpenResources() {
        try? currentFileHandle?.close()
        currentFileHandle = nil
        currentEntry = nil
        currentEntryURL = nil
        if let stagingDir {
            try? FileManager.default.removeItem(at: stagingDir)
            self.stagingDir = nil
        }
    }
}

// MARK: - 主控端文件发送任务

final class ClientFileTransferJob: @unchecked Sendable {

    var onProgress: ((_ currentFile: String, _ bytesSent: UInt64, _ totalBytes: UInt64) -> Void)?
    var onFinished: ((FileBatchResult) -> Void)?

    private let host: String
    private let port: UInt16
    private let manifest: FileTransferPathHelper.Manifest
    private let dropX: Double
    private let dropY: Double
    private let sessionToken: Data
    private let cipher: SessionAESGCMCipher?
    private let queue = DispatchQueue(label: "macrd.client.file", qos: .utility)

    private var connection: NWConnection?
    private var framer = FilePacketFramer()
    private var entryIndex = 0
    private var currentFileHandle: FileHandle?
    private var currentFileRemaining: UInt64 = 0
    private var bytesSent: UInt64 = 0
    private var cancelled = false
    private var completed = false
    private var lastProgressEmit = Date.distantPast

    init(
        host: String,
        port: UInt16,
        manifest: FileTransferPathHelper.Manifest,
        dropX: Double,
        dropY: Double,
        sessionToken: Data,
        sessionKey: Data,
        useEncryption: Bool
    ) {
        self.host = host
        self.port = port
        self.manifest = manifest
        self.dropX = dropX
        self.dropY = dropY
        self.sessionToken = sessionToken
        self.cipher = useEncryption
            ? SessionAESGCMCipher(sessionKey: sessionKey, channel: "FILE", isHost: false)
            : nil
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
                self.finishWithError("无效的文件传输端口 \(self.port)")
                return
            }

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.enableKeepalive = true
            tcpOptions.connectionTimeout = 5
            let conn = NWConnection(
                to: .hostPort(host: NWEndpoint.Host(self.host), port: nwPort),
                using: NWParameters(tls: nil, tcp: tcpOptions)
            )
            self.connection = conn
            conn.stateUpdateHandler = { [weak self] state in
                guard let self, !self.completed else { return }
                switch state {
                case .ready:
                    self.sendAuthPreambleAndStart()
                case .failed(let error):
                    self.finishWithError("文件连接失败：\(error.localizedDescription)")
                case .waiting(let error):
                    if error.isTerminalWaitError {
                        self.finishWithError("无法连接文件端口：\(error.localizedDescription)")
                    }
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }
    }

    private func sendAuthPreambleAndStart() {
        guard let preamble = StreamAuthPreamble.encode(token: sessionToken) else {
            finishWithError("缺少文件会话认证令牌")
            return
        }
        connection?.send(content: preamble, completion: .contentProcessed { [weak self] error in
            guard let self, !self.completed else { return }
            if let error {
                self.finishWithError("发送文件鉴权头失败：\(error.localizedDescription)")
                return
            }
            self.sendBatchStart()
        })
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self, !self.completed else { return }
            self.cancelled = true
            self.finishWithError("已取消文件发送")
        }
    }

    private func sendBatchStart() {
        let header = FileBatchHeader(
            batchID: UUID().uuidString,
            dropX: dropX,
            dropY: dropY,
            totalBytes: manifest.totalBytes,
            itemCount: manifest.topLevelNames.count
        )
        guard let packet = FilePacketCodec.encodeJSON(type: .batchStart, value: header) else {
            finishWithError("无法编码批次头")
            return
        }
        sendPacket(packet) { [weak self] in
            self?.sendNextEntry()
        }
    }

    private func sendNextEntry() {
        guard !cancelled, !completed else { return }
        guard entryIndex < manifest.entries.count else {
            sendBatchEnd()
            return
        }

        let entry = manifest.entries[entryIndex]
        emitProgress(fileName: entry.localURL.lastPathComponent, force: true)

        let header = FileEntryHeader(
            relativePath: entry.relativePath,
            isDirectory: entry.isDirectory,
            size: entry.size,
            posixPermissions: entry.posixPermissions,
            modificationTime: entry.modificationTime
        )
        guard let packet = FilePacketCodec.encodeJSON(type: .entryStart, value: header) else {
            finishWithError("无法编码文件头：\(entry.relativePath)")
            return
        }

        if entry.isDirectory {
            sendPacket(packet) { [weak self] in
                guard let self else { return }
                let endPacket = FilePacketCodec.encode(type: .entryEnd)
                self.sendPacket(endPacket) { [weak self] in
                    guard let self else { return }
                    self.entryIndex += 1
                    self.sendNextEntry()
                }
            }
            return
        }

        do {
            currentFileHandle = try FileHandle(forReadingFrom: entry.localURL)
            currentFileRemaining = entry.size
        } catch {
            finishWithError("无法读取本地文件 \(entry.localURL.lastPathComponent)：\(error.localizedDescription)")
            return
        }

        sendPacket(packet) { [weak self] in
            self?.sendNextChunk(fileName: entry.localURL.lastPathComponent)
        }
    }

    private func sendNextChunk(fileName: String) {
        guard !cancelled, !completed else { return }
        guard currentFileRemaining > 0, let handle = currentFileHandle else {
            try? currentFileHandle?.close()
            currentFileHandle = nil
            let endPacket = FilePacketCodec.encode(type: .entryEnd)
            sendPacket(endPacket) { [weak self] in
                guard let self else { return }
                self.entryIndex += 1
                self.sendNextEntry()
            }
            return
        }

        let toRead = Int(min(UInt64(FilePacketCodec.chunkSize), currentFileRemaining))
        var packet = Data(count: 5 + toRead)
        let bytesRead: Int
        do {
            bytesRead = try packet.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                let fd = handle.fileDescriptor
                var n = 0
                repeat {
                    n = Darwin.read(fd, base.advanced(by: 5), toRead)
                } while n < 0 && errno == EINTR
                if n < 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                return n
            }
        } catch {
            finishWithError("读取文件失败 \(fileName)：\(error.localizedDescription)")
            return
        }

        if bytesRead == 0 {
            finishWithError("文件读取提前结束（文件可能被修改）：\(fileName)")
            return
        }

        if bytesRead < toRead {
            packet.removeSubrange((5 + bytesRead)..<(5 + toRead))
        }
        packet.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            base.storeBytes(of: FilePacketType.fileChunk.rawValue, toByteOffset: 0, as: UInt8.self)
            base.storeBytes(of: UInt32(bytesRead).bigEndian, toByteOffset: 1, as: UInt32.self)
        }

        currentFileRemaining -= UInt64(bytesRead)
        sendPacket(packet) { [weak self] in
            guard let self else { return }
            self.bytesSent &+= UInt64(bytesRead)
            self.emitProgress(fileName: fileName, force: false)
            self.sendNextChunk(fileName: fileName)
        }
    }

    private func sendBatchEnd() {
        let packet = FilePacketCodec.encode(type: .batchEnd)
        sendPacket(packet) { [weak self] in
            self?.emitProgress(fileName: "", force: true)
            self?.receiveBatchResult()
        }
    }

    private func receiveBatchResult() {
        guard let connection, !cancelled, !completed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.completed else { return }
            if let data, !data.isEmpty {
                for (typeRaw, rawPayload) in self.framer.append(data) {
                    guard let payload = FilePacketCodec.openPayload(rawPayload, typeRaw: typeRaw, cipher: self.cipher) else {
                        self.finishWithError("远程返回结果解密失败")
                        return
                    }
                    if typeRaw == FilePacketType.batchComplete.rawValue,
                       let result = try? JSONDecoder().decode(FileBatchResult.self, from: payload) {
                        self.finish(with: result)
                        return
                    }
                }
            }
            if let error {
                self.finishWithError("等待远程落盘确认失败：\(error.localizedDescription)")
                return
            }
            if isComplete {
                self.finishWithError("远程未返回保存结果即断开")
                return
            }
            self.receiveBatchResult()
        }
    }

    private func sendPacket(_ data: Data, completion: @escaping () -> Void) {
        guard let connection, !cancelled, !completed else { return }
        guard let wirePacket = FilePacketCodec.sealPacket(data, cipher: cipher) else {
            finishWithError("文件包加密失败")
            return
        }
        connection.send(content: wirePacket, completion: .contentProcessed { [weak self] error in
            guard let self, !self.completed else { return }
            if let error {
                self.finishWithError("发送数据失败：\(error.localizedDescription)")
                return
            }
            completion()
        })
    }

    private func emitProgress(fileName: String, force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastProgressEmit) >= 0.05 else { return }
        lastProgressEmit = now
        let sent = bytesSent
        let total = manifest.totalBytes
        DispatchQueue.main.async { [weak self] in
            self?.onProgress?(fileName, sent, total)
        }
    }

    private func finishWithError(_ message: String) {
        finish(with: FileBatchResult(
            success: false,
            destinationPath: nil,
            destinationKind: nil,
            savedNames: [],
            errorMessage: message
        ))
    }

    private func finish(with result: FileBatchResult) {
        guard !completed else { return }
        completed = true
        try? currentFileHandle?.close()
        currentFileHandle = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        DispatchQueue.main.async { [weak self] in
            self?.onFinished?(result)
        }
    }
}
