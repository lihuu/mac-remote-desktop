//
//  VirtualDisplay.swift
//  MacRemoteDesktop
//
//  无头模式（Headless Mac mini）虚拟显示器兜底：
//    当检测到当前没有任何物理/虚拟显示器时，通过 CoreGraphics 私有类 CGVirtualDisplay
//    原地创建一块支持 HiDPI 的虚拟显示器，使 ScreenCaptureKit 与 WindowServer 可正常工作；
//    并支持在握手阶段按主控端显示器像素分辨率动态调整，实现 1:1 点对点输出。
//

import Foundation
import CoreGraphics
import ObjectiveC

protocol VirtualDisplayManaging: AnyObject {
    var isActive: Bool { get }
    var displayID: CGDirectDisplayID { get }
    var currentWidth: Int { get }
    var currentHeight: Int { get }
    var currentRefreshRate: Double { get }
    var currentHiDPI: Bool { get }

    func ensureDisplay(width: Int, height: Int, refreshRate: Double, hiDPI: Bool) -> CGDirectDisplayID?
    @discardableResult
    func updateMode(width: Int, height: Int, refreshRate: Double, hiDPI: Bool) -> Bool
    func teardown()
}

final class VirtualDisplayManager: VirtualDisplayManaging, @unchecked Sendable {

    private let displayName: String
    private let serialNum: UInt32
    private let logHandler: (String) -> Void

    private var displayObject: NSObject?
    private(set) var displayID: CGDirectDisplayID = 0
    private(set) var currentWidth = 0
    private(set) var currentHeight = 0
    private(set) var currentRefreshRate: Double = 0
    private(set) var currentHiDPI = true

    var isActive: Bool {
        displayObject != nil && displayID != 0
    }

    private let queue = DispatchQueue(label: "macrd.virtualdisplay", qos: .userInteractive)

    init(
        displayName: String = "MacRD Virtual Display",
        serialNum: UInt32 = 1,
        logHandler: @escaping (String) -> Void = { NSLog("%@", $0) }
    ) {
        self.displayName = displayName
        self.serialNum = serialNum
        self.logHandler = logHandler
    }

    static func shouldApplyMode(
        currentWidth: Int,
        currentHeight: Int,
        currentRefreshRate: Double,
        currentHiDPI: Bool,
        targetWidth: Int,
        targetHeight: Int,
        targetRefreshRate: Double,
        targetHiDPI: Bool
    ) -> Bool {
        currentWidth != targetWidth
            || currentHeight != targetHeight
            || currentHiDPI != targetHiDPI
            || abs(currentRefreshRate - targetRefreshRate) >= 0.01
    }

    /// 创建虚拟显示器并应用初始模式；已激活时直接返回现有 displayID。
    func ensureDisplay(width: Int = 3840, height: Int = 2160, refreshRate: Double = 60, hiDPI: Bool = true) -> CGDirectDisplayID? {
        if let existing = displayObject, displayID != 0 {
            _ = existing
            return displayID
        }

        guard let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let dispClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            logHandler("vdisp: CGVirtualDisplay 类不可用")
            return nil
        }

        let w = clampEven(width, min: 1280, max: 7680)
        let h = clampEven(height, min: 720, max: 4320)

        let descriptor = descClass.init()
        descriptor.setValue(displayName, forKey: "name")
        descriptor.setValue(NSNumber(value: 0x1E6D), forKey: "vendorID")
        descriptor.setValue(NSNumber(value: 0x5B11), forKey: "productID")
        descriptor.setValue(NSNumber(value: serialNum), forKey: "serialNum")
        descriptor.setValue(NSNumber(value: 7680), forKey: "maxPixelsWide")
        descriptor.setValue(NSNumber(value: 4320), forKey: "maxPixelsHigh")
        descriptor.setValue(NSValue(size: NSSize(width: 600, height: 340)), forKey: "sizeInMillimeters")
        Self.applyDisplayP3Primaries(to: descriptor)
        descriptor.setValue(queue, forKey: "queue")

        guard let created = allocAndInitWithDescriptor(dispClass: dispClass, descriptor: descriptor) else {
            logHandler("vdisp: initWithDescriptor 失败")
            return nil
        }

        let id = (created.value(forKey: "displayID") as? UInt32) ?? 0
        guard id != 0 else {
            logHandler("vdisp: 获取 displayID 为 0")
            return nil
        }

        let applied = applyMode(to: created, width: w, height: h, refreshRate: refreshRate, hiDPI: hiDPI)
        return commitInitialDisplay(
            created,
            displayID: id,
            width: w,
            height: h,
            refreshRate: refreshRate,
            hiDPI: hiDPI,
            applySucceeded: applied
        )
    }

    func commitInitialDisplay(
        _ created: NSObject,
        displayID id: CGDirectDisplayID,
        width w: Int,
        height h: Int,
        refreshRate: Double,
        hiDPI: Bool,
        applySucceeded: Bool
    ) -> CGDirectDisplayID? {
        guard applySucceeded else {
            teardown()
            logHandler("vdisp: 初始显示模式应用失败 \(w)x\(h)@\(formatRate(refreshRate))Hz hiDPI=\(hiDPI)")
            return nil
        }

        displayObject = created
        displayID = id
        currentWidth = w
        currentHeight = h
        currentRefreshRate = refreshRate
        currentHiDPI = hiDPI
        logHandler("vdisp: 已创建虚拟屏 id=\(id) \(w)x\(h)@\(formatRate(refreshRate))Hz hiDPI=\(hiDPI)")
        return id
    }

    @discardableResult
    func updateMode(width: Int, height: Int, refreshRate: Double = 60, hiDPI: Bool = true) -> Bool {
        guard let displayObject else { return false }
        let w = clampEven(width, min: 1280, max: 7680)
        let h = clampEven(height, min: 720, max: 4320)
        guard Self.shouldApplyMode(
            currentWidth: currentWidth,
            currentHeight: currentHeight,
            currentRefreshRate: currentRefreshRate,
            currentHiDPI: currentHiDPI,
            targetWidth: w,
            targetHeight: h,
            targetRefreshRate: refreshRate,
            targetHiDPI: hiDPI
        ) else {
            return false
        }
        let ok = applyMode(to: displayObject, width: w, height: h, refreshRate: refreshRate, hiDPI: hiDPI)
        if ok {
            currentWidth = w
            currentHeight = h
            currentRefreshRate = refreshRate
            currentHiDPI = hiDPI
            logHandler("vdisp: 虚拟屏切换为 \(w)x\(h)@\(formatRate(refreshRate))Hz hiDPI=\(hiDPI)")
        }
        return ok
    }

    func teardown() {
        displayObject = nil
        displayID = 0
        currentWidth = 0
        currentHeight = 0
        currentRefreshRate = 0
    }

    // MARK: - ObjC Runtime 桥接

    private func formatRate(_ hz: Double) -> String {
        abs(hz - hz.rounded()) < 0.01 ? "\(Int(hz.rounded()))" : String(format: "%.2f", hz)
    }

    private func clampEven(_ value: Int, min lo: Int, max hi: Int) -> Int {
        let clamped = Swift.min(Swift.max(value, lo), hi)
        return clamped - (clamped % 2)
    }

    private func allocObject(_ cls: AnyClass) -> UnsafeMutableRawPointer? {
        let sel = NSSelectorFromString("alloc")
        guard let m = class_getClassMethod(cls, sel) else { return nil }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        let fn = unsafeBitCast(method_getImplementation(m), to: AllocFn.self)
        return fn(cls, sel)
    }

    private func allocAndInitWithDescriptor(dispClass: AnyClass, descriptor: NSObject) -> NSObject? {
        guard let rawAlloc = allocObject(dispClass) else { return nil }
        let sel = NSSelectorFromString("initWithDescriptor:")
        guard let m = class_getInstanceMethod(dispClass, sel) else { return nil }
        typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector, NSObject) -> UnsafeMutableRawPointer?
        let fn = unsafeBitCast(method_getImplementation(m), to: InitFn.self)
        guard let rawInited = fn(rawAlloc, sel, descriptor) else { return nil }
        return Unmanaged<NSObject>.fromOpaque(rawInited).takeRetainedValue()
    }

    private func applyMode(to display: NSObject, width: Int, height: Int, refreshRate: Double, hiDPI: Bool) -> Bool {
        guard let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type else {
            return false
        }
        guard let rawModeAlloc = allocObject(modeClass) else { return false }
        let modeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let modeMethod = class_getInstanceMethod(modeClass, modeSel) else { return false }
        typealias InitModeFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt, UInt, Double) -> UnsafeMutableRawPointer?
        let modeFn = unsafeBitCast(method_getImplementation(modeMethod), to: InitModeFn.self)
        // HiDPI 模式下虚拟屏逻辑分辨率按像素的一半暴露，再由 hiDPI=1 开启 2x 渲染
        let modeW = hiDPI ? UInt(width / 2) : UInt(width)
        let modeH = hiDPI ? UInt(height / 2) : UInt(height)
        guard let rawMode = modeFn(rawModeAlloc, modeSel, modeW, modeH, refreshRate) else { return false }
        let mode = Unmanaged<NSObject>.fromOpaque(rawMode).takeRetainedValue()

        let settings = settingsClass.init()
        settings.setValue(NSNumber(value: hiDPI ? 1 : 0), forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")

        let applySel = NSSelectorFromString("applySettings:")
        guard let applyMethod = class_getInstanceMethod(object_getClass(display), applySel) else { return false }
        typealias ApplyFn = @convention(c) (NSObject, Selector, NSObject) -> Bool
        let applyFn = unsafeBitCast(method_getImplementation(applyMethod), to: ApplyFn.self)
        return applyFn(display, applySel, settings)
    }

    /// Display P3（P3-D65）CIE 1931 xy 原色坐标：
    /// 不设时 `CGVirtualDisplay` 默认回退到 sRGB 色域，WindowServer 会把广色域窗口提前裁成 sRGB。
    static func applyDisplayP3Primaries(to descriptor: NSObject) {
        let entries: [(selector: String, key: String, point: NSPoint)] = [
            ("setRedPrimary:", "redPrimary", NSPoint(x: 0.680, y: 0.320)),
            ("setGreenPrimary:", "greenPrimary", NSPoint(x: 0.265, y: 0.690)),
            ("setBluePrimary:", "bluePrimary", NSPoint(x: 0.150, y: 0.060)),
            ("setWhitePoint:", "whitePoint", NSPoint(x: 0.3127, y: 0.3290))
        ]
        for entry in entries where descriptor.responds(to: NSSelectorFromString(entry.selector)) {
            descriptor.setValue(NSValue(point: entry.point), forKey: entry.key)
        }
    }
}
