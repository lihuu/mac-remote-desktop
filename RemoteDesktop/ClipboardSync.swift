//
//  ClipboardSync.swift
//  MacRemoteDesktop
//
//  双向剪贴板同步（纯文本 + 图片 PNG）：
//    · 通过已建立的控制通道（TCP 59100）直接同步，不依赖系统蓝牙/Wi-Fi 接力；
//    · 使用 changeCount + 最近一次同步指纹双向防回环，避免互相触发死循环；
//    · 仅在活跃连接期间轮询（被控端 0 连接待机时零开销）。
//

import Foundation
import AppKit

enum ClipboardPayload: Equatable {
    case text(String)
    case png(Data)
}

enum ClipboardSyncCodec {
    static let maxTextUTF8Bytes = 1 * 1024 * 1024
    static let maxPNGBytes = 2_500_000

    static func readPayload(from pasteboard: NSPasteboard) -> ClipboardPayload? {
        let types = pasteboard.types ?? []
        let hasFileURL = types.contains(.fileURL)

        // 若是纯图片复制（如截图 Cmd+Shift+4 或网页复制图片，不含文件 URL 缩略图），优先同步无损 PNG
        if !hasFileURL {
            if let png = pasteboard.data(forType: .png), !png.isEmpty, png.count <= maxPNGBytes {
                return .png(png)
            }
            if let tiff = pasteboard.data(forType: .tiff),
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]),
               !png.isEmpty, png.count <= maxPNGBytes {
                return .png(png)
            }
        }

        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            let utf8 = text.utf8.count
            if utf8 <= maxTextUTF8Bytes {
                return .text(text)
            }
        }
        return nil
    }

    static func makeMessage(from payload: ClipboardPayload) -> ControlMessage {
        var msg = ControlMessage(type: Msg.clipboard)
        switch payload {
        case .text(let str):
            msg.clipboardText = str
        case .png(let data):
            msg.clipboardPNGData = data
        }
        return msg
    }

    static func payload(from message: ControlMessage) -> ClipboardPayload? {
        guard message.type == Msg.clipboard else { return nil }
        if let png = message.clipboardPNGData, !png.isEmpty, png.count <= maxPNGBytes {
            return .png(png)
        }
        if let text = message.clipboardText, !text.isEmpty, text.utf8.count <= maxTextUTF8Bytes {
            return .text(text)
        }
        return nil
    }

    @discardableResult
    static func write(_ payload: ClipboardPayload, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        switch payload {
        case .text(let str):
            return pasteboard.setString(str, forType: .string)
        case .png(let data):
            return pasteboard.setData(data, forType: .png)
        }
    }
}

final class ClipboardMonitor: @unchecked Sendable {
    var onLocalChange: ((ControlMessage) -> Void)?

    private let pasteboard: NSPasteboard
    private let pollInterval: TimeInterval
    private var timer: Timer?
    private var lastObservedChangeCount: Int
    private var lastSyncedPayload: ClipboardPayload?
    private var running = false

    init(pasteboard: NSPasteboard = .general, pollInterval: TimeInterval = 0.25) {
        self.pasteboard = pasteboard
        self.pollInterval = pollInterval
        self.lastObservedChangeCount = pasteboard.changeCount
    }

    func start() {
        DispatchQueue.main.async {
            guard !self.running else { return }
            self.running = true
            self.lastObservedChangeCount = self.pasteboard.changeCount
            self.timer?.invalidate()
            let t = Timer.scheduledTimer(withTimeInterval: self.pollInterval, repeats: true) { [weak self] _ in
                self?.checkLocalPasteboardOnMain()
            }
            RunLoop.main.add(t, forMode: .common)
            self.timer = t
        }
    }

    func stop() {
        DispatchQueue.main.async {
            self.running = false
            self.timer?.invalidate()
            self.timer = nil
            self.lastSyncedPayload = nil
        }
    }

    func triggerImmediateCheck(afterDelay delay: TimeInterval = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.running else { return }
            self.checkLocalPasteboardOnMain()
        }
    }

    /// 供主线程/单元测试同步检查：若有变化则返回待发消息
    @discardableResult
    func pollAndBuildMessageIfChanged() -> ControlMessage? {
        let count = pasteboard.changeCount
        guard count != lastObservedChangeCount else { return nil }
        lastObservedChangeCount = count
        guard let payload = ClipboardSyncCodec.readPayload(from: pasteboard) else { return nil }
        guard payload != lastSyncedPayload else { return nil }
        lastSyncedPayload = payload
        return ClipboardSyncCodec.makeMessage(from: payload)
    }

    func applyRemote(_ message: ControlMessage) {
        guard let payload = ClipboardSyncCodec.payload(from: message) else { return }
        if Thread.isMainThread {
            applyPayloadOnMain(payload)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.applyPayloadOnMain(payload)
            }
        }
    }

    func applyPayloadOnMain(_ payload: ClipboardPayload) {
        if let current = ClipboardSyncCodec.readPayload(from: pasteboard), current == payload {
            lastObservedChangeCount = pasteboard.changeCount
            lastSyncedPayload = payload
            return
        }
        if ClipboardSyncCodec.write(payload, to: pasteboard) {
            lastObservedChangeCount = pasteboard.changeCount
            lastSyncedPayload = payload
        }
    }

    private func checkLocalPasteboardOnMain() {
        guard running, let msg = pollAndBuildMessageIfChanged() else { return }
        onLocalChange?(msg)
    }
}
