//
//  CursorShapeSync.swift
//  MacRemoteDesktop
//
//  远端光标形状同步（被控端采集形状 → 控制通道下发 → 主控端局部更换 NSCursor）：
//    · 保持 0ms 本地分离光标（视频流继续 showsCursor = false），绝不因移动鼠标多抓帧；
//    · 被控端仅在 CGSCurrentCursorSeed() 变化时读取 NSCursor.currentSystem 并压 PNG；
//    · 主控端仅在 RemoteCanvasView 的 videoRect() 内通过 cursorRects 显示远端光标形状。
//

import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import Darwin

struct CursorShapeSnapshot: Equatable {
    let pngData: Data
    let width: Double
    let height: Double
    let hotSpotX: Double
    let hotSpotY: Double

    func makeMessage() -> ControlMessage {
        var msg = ControlMessage(type: Msg.cursorShape)
        msg.cursorPNG = pngData
        msg.cursorWidth = width
        msg.cursorHeight = height
        msg.hotSpotX = hotSpotX
        msg.hotSpotY = hotSpotY
        return msg
    }
}

final class CursorShapeMonitor: @unchecked Sendable {

    static let pollInterval: TimeInterval = 1.0 / 30.0
    static let maxPNGBytes = 262_144

    var onShapeChange: ((ControlMessage) -> Void)?

    private var timer: Timer?
    private var lastObservedSeed: Int32?
    private var lastSentSnapshot: CursorShapeSnapshot?
    private var running = false

    private static let currentCursorSeedFn: (@convention(c) () -> Int32)? = {
        guard let handle = dlopen(
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            RTLD_LAZY
        ),
        let sym = dlsym(handle, "CGSCurrentCursorSeed") else {
            return nil
        }
        return unsafeBitCast(sym, to: (@convention(c) () -> Int32).self)
    }()

    static func shouldSendShape(previous: CursorShapeSnapshot?, next: CursorShapeSnapshot) -> Bool {
        previous != next
    }

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard !self.running else { return }
            self.running = true
            self.lastObservedSeed = nil
            self.lastSentSnapshot = nil
            self.poll(forceCapture: true, forceEmit: false)
            let timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
                self?.poll(forceCapture: false, forceEmit: false)
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.running = false
            self.timer?.invalidate()
            self.timer = nil
            self.lastObservedSeed = nil
            self.lastSentSnapshot = nil
        }
    }

    /// 新主控端接入握手后立刻推一次当前光标，避免静止悬停在输入框上时首帧之前还是默认箭头
    func emitCurrentSnapshot() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running else { return }
            self.poll(forceCapture: true, forceEmit: true)
        }
    }

    private func poll(forceCapture: Bool, forceEmit: Bool) {
        if let seed = Self.currentCursorSeedFn?() {
            if !forceCapture, !forceEmit, lastObservedSeed == seed, lastSentSnapshot != nil {
                return
            }
            lastObservedSeed = seed
        } else if !forceCapture && !forceEmit && lastSentSnapshot != nil {
            return
        }

        guard let snapshot = Self.captureCurrentSystemSnapshot() else { return }
        if forceEmit || Self.shouldSendShape(previous: lastSentSnapshot, next: snapshot) {
            lastSentSnapshot = snapshot
            onShapeChange?(snapshot.makeMessage())
        }
    }

    static func captureCurrentSystemSnapshot() -> CursorShapeSnapshot? {
        guard let cursor = NSCursor.currentSystem else { return nil }
        let image = cursor.image
        let pointSize = image.size
        guard pointSize.width > 0, pointSize.height > 0,
              pointSize.width <= 512, pointSize.height <= 512 else {
            return nil
        }
        guard let cgImage = bestCGImage(from: image),
              let pngData = encodePNG(cgImage),
              !pngData.isEmpty,
              pngData.count <= maxPNGBytes else {
            return nil
        }
        return CursorShapeSnapshot(
            pngData: pngData,
            width: Double(pointSize.width),
            height: Double(pointSize.height),
            hotSpotX: Double(cursor.hotSpot.x),
            hotSpotY: Double(cursor.hotSpot.y)
        )
    }

    private static func bestCGImage(from image: NSImage) -> CGImage? {
        var bestImage: CGImage?
        var bestArea = 0
        for rep in image.representations {
            guard let cg = rep.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let area = cg.width * cg.height
            if area > bestArea {
                bestArea = area
                bestImage = cg
            }
        }
        return bestImage ?? image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private static func encodePNG(_ cgImage: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

enum CursorShapeBuilder {
    static let maxLogicalDimension: Double = 512

    static func makeCursor(
        pngData: Data?,
        width: Double?,
        height: Double?,
        hotSpotX: Double?,
        hotSpotY: Double?
    ) -> NSCursor? {
        guard let pngData, !pngData.isEmpty,
              pngData.count <= CursorShapeMonitor.maxPNGBytes,
              let width, let height,
              width.isFinite, height.isFinite,
              width > 0, height > 0,
              width <= maxLogicalDimension, height <= maxLogicalDimension else {
            return nil
        }
        guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let clampedX = min(max(hotSpotX?.isFinite == true ? (hotSpotX ?? 0) : 0, 0), width)
        let clampedY = min(max(hotSpotY?.isFinite == true ? (hotSpotY ?? 0) : 0, 0), height)
        let image = NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
        return NSCursor(image: image, hotSpot: NSPoint(x: clampedX, y: clampedY))
    }
}
