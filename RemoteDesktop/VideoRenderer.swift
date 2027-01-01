//
//  VideoRenderer.swift
//  MacRemoteDesktop
//
//  主控端的渲染与输入捕获：
//    裸 HEVC(4字节长度前缀) → CMSampleBuffer → AVSampleBufferDisplayLayer → 硬解上屏（零拷贝）
//    同时这个 NSView 负责把鼠标/键盘事件归一化后交给上层发送。
//

import SwiftUI
import AppKit
import AVFoundation
import VideoToolbox
import CoreMedia
import CoreVideo

// MARK: - 参数集 → 格式描述

enum VideoFormatBuilder {

    /// 用 VPS/SPS/PPS 构造 HEVC 的 CMVideoFormatDescription。
    /// nalUnitHeaderLength 必须是 4，因为 VideoToolbox 输出 & 我们透传的就是 4 字节长度前缀。
    ///
    /// `wideGamut` 必须与被控端编码时的标签一致（来自 config 包的 `wideGamutFlag`）：
    /// 参数集本身不带色彩信息，`extensions` 是这条流唯一的色彩来源；写错就等于让显示层
    /// 按错的原色/传递函数解释像素。
    static func makeFormat(parameterSets: [[UInt8]], wideGamut: Bool = false) -> CMVideoFormatDescription? {
        guard !parameterSets.isEmpty, parameterSets.count <= 8 else { return nil }

        var storage: [UnsafeMutablePointer<UInt8>] = []
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []

        defer { storage.forEach { $0.deallocate() } }

        for set in parameterSets {
            guard !set.isEmpty else { return nil }
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            buffer.initialize(repeating: 0, count: set.count)
            set.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    buffer.update(from: base, count: set.count)
                }
            }
            storage.append(buffer)
            pointers.append(UnsafePointer(buffer))
            sizes.append(set.count)
        }

        var description: CMVideoFormatDescription?
        let extensions = VideoColorTags.resolved(wideGamut: wideGamut).formatDescriptionExtensions
        let status = pointers.withUnsafeBufferPointer { pointerBuffer in
            sizes.withUnsafeBufferPointer { sizeBuffer in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointerBuffer.baseAddress!,
                    parameterSetSizes: sizeBuffer.baseAddress!,
                    nalUnitHeaderLength: 4,
                    extensions: extensions as CFDictionary,
                    formatDescriptionOut: &description)
            }
        }
        return status == noErr ? description : nil
    }

    static func makeProResFormat(
        width: Int32,
        height: Int32,
        codecType: CMVideoCodecType = kCMVideoCodecType_AppleProRes422Proxy,
        wideGamut: Bool = false
    ) -> CMVideoFormatDescription? {
        var ext = VideoColorTags.resolved(wideGamut: wideGamut).formatDescriptionExtensions
        if codecType == kCMVideoCodecType_AppleProRes4444 {
            ext[kCMFormatDescriptionExtension_Depth] = NSNumber(value: 24)
        }
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                    codecType: codecType,
                                                    width: width,
                                                    height: height,
                                                    extensions: ext as CFDictionary,
                                                    formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }
}

// MARK: - 裸 HEVC → CMSampleBuffer

enum VideoSampleFactory {

    static func makeSampleBuffer(blockBuffer: CMBlockBuffer,
                                 byteLength: Int,
                                 format: CMVideoFormatDescription,
                                 timestampMicros: UInt64,
                                 isKeyframe: Bool) -> CMSampleBuffer? {
        guard byteLength > 0 else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(timestampMicros),
                                                                      timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var sampleSize = byteLength
        var sampleBuffer: CMSampleBuffer?

        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                               dataBuffer: blockBuffer,
                                               formatDescription: format,
                                               sampleCount: 1,
                                               sampleTimingEntryCount: 1,
                                               sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1,
                                               sampleSizeArray: &sampleSize,
                                               sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else { return nil }

        // ★ 低延迟关键：忽略 PTS，帧一到就上屏，不排队等时钟
        CMSetAttachment(sampleBuffer,
                        key: kCMSampleAttachmentKey_DisplayImmediately,
                        value: kCFBooleanTrue,
                        attachmentMode: kCMAttachmentMode_ShouldPropagate)

        // 非关键帧标记 NotSync，告诉解码器这帧不能作为参考起点
        if !isKeyframe {
            CMSetAttachment(sampleBuffer,
                            key: kCMSampleAttachmentKey_NotSync,
                            value: kCFBooleanTrue,
                            attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        return sampleBuffer
    }
}

// MARK: - 系统级快捷键接管（CGEventTap）

/// 在远端画面窗口获焦时拦截被 macOS WindowServer 提前截走的系统快捷键
/// （如 ⌘Space 聚焦、⌘Tab 切应用、⌃↑ 调度中心、⌃Space 切换输入法、⌘H / ⌘M、⌘⇧3/4/5 截屏等），
/// 吞掉本机响应并原样透传给被控端；失焦、断连或按 ⌃⌥Esc 立即还给本机。
final class SystemHotkeyCapture {
    var onHotkeyEvent: ((ControlMessage) -> Void)?
    var onEscapeToggle: (() -> Void)?
    var onTapStatusChanged: ((Bool, Bool) -> Void)?
    /// 每次事件到达时实时复核前置与聚焦条件；任一时刻返回 false 都立即透传本机并摘掉 tap，
    /// 杜绝焦点切换瞬间或切空间时误截其他应用/窗口的快捷键。
    var shouldInterceptNow: (() -> Bool)?

    /// macOS IOKit 设备相关左右修饰键位（CGEventFlags 与 NSEvent.ModifierFlags 共用同一低位布局）
    static let leftControlDeviceMask: UInt64  = 0x0000_0001
    static let leftShiftDeviceMask: UInt64    = 0x0000_0002
    static let rightShiftDeviceMask: UInt64   = 0x0000_0004
    static let leftCommandDeviceMask: UInt64  = 0x0000_0008
    static let rightCommandDeviceMask: UInt64 = 0x0000_0010
    static let leftOptionDeviceMask: UInt64   = 0x0000_0020
    static let rightOptionDeviceMask: UInt64  = 0x0000_0040
    static let rightControlDeviceMask: UInt64 = 0x0000_2000
    static let deviceDependentModifierMask: UInt64 = 0x0000_207F

    /// 需要在 CGEventTap 阶段提前接管的独立修饰键（右 Command = 54，右 Option = 61）
    static let specialModifierKeyCodes: Set<UInt16> = [54, 61]

    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var active = false
    private var interceptedKeyCodes: Set<UInt16> = []
    private var interceptedModifierKeyCodes: Set<UInt16> = []
    private var localEscapeSwallowed = false

    var isRunning: Bool {
        active && machPort != nil
    }

    deinit {
        stop()
    }

    static func shouldInterceptSystemHotkey(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        let mods = flags.intersection([.command, .control, .option, .shift])
        // ⌘Space / ⌥Space / ⌃Space（聚焦搜索 / 第三方启动器 / 输入法切换）
        if keyCode == 49 && !mods.intersection([.command, .option, .control]).isEmpty {
            return true
        }
        // ⌘Tab / ⌘⇧Tab（应用切换）
        if keyCode == 48 && mods.contains(.command) {
            return true
        }
        // ⌘H / ⌘⌥H / ⌘M（隐藏/最小化窗口，防止本机误藏远程窗口）
        if (keyCode == 4 || keyCode == 46) && mods.contains(.command) {
            return true
        }
        // ⌘⌃F（全屏切换）
        if keyCode == 3 && mods.contains([.command, .control]) {
            return true
        }
        // ⌃方向键（调度中心 / 桌面空间切换）
        if (123...126).contains(keyCode) && mods.contains(.control) {
            return true
        }
        // ⌘⇧3 / 4 / 5 / 6（系统截屏）
        if [20, 21, 23, 22].contains(keyCode) && mods.contains([.command, .shift]) {
            return true
        }
        // ⌘⌥D（程序坞隐藏）/ ⌘⌥Esc（强制退出）
        if (keyCode == 2 || keyCode == 53) && mods.contains([.command, .option]) {
            return true
        }
        // 功能键（调度中心 F3 / 启动台 F4 / 显示桌面 F11）
        if [99, 160, 131, 130, 177, 103].contains(keyCode) {
            return true
        }
        return false
    }

    static func shouldInterceptSpecialModifierKey(keyCode: UInt16) -> Bool {
        specialModifierKeyCodes.contains(keyCode)
    }

    static func modifierDownState(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        let raw = UInt64(flags.rawValue)
        switch keyCode {
        case 54:
            let cmdDeviceBits = leftCommandDeviceMask | rightCommandDeviceMask
            if (raw & cmdDeviceBits) != 0 {
                return (raw & rightCommandDeviceMask) != 0
            }
            return flags.contains(.command)
        case 61:
            let optDeviceBits = leftOptionDeviceMask | rightOptionDeviceMask
            if (raw & optDeviceBits) != 0 {
                return (raw & rightOptionDeviceMask) != 0
            }
            return flags.contains(.option)
        default:
            return false
        }
    }

    static func isLocalEscapeToggle(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        let mods = flags.intersection([.command, .control, .option, .shift])
        return keyCode == 53 && mods == [.control, .option]
    }

    static func modifierFlags(from cgFlags: CGEventFlags) -> NSEvent.ModifierFlags {
        var result: NSEvent.ModifierFlags = []
        if cgFlags.contains(.maskCommand) { result.insert(.command) }
        if cgFlags.contains(.maskShift) { result.insert(.shift) }
        if cgFlags.contains(.maskAlternate) { result.insert(.option) }
        if cgFlags.contains(.maskControl) { result.insert(.control) }
        if cgFlags.contains(.maskAlphaShift) { result.insert(.capsLock) }
        if cgFlags.contains(.maskSecondaryFn) { result.insert(.function) }
        let deviceBits = UInt(cgFlags.rawValue & deviceDependentModifierMask)
        if deviceBits != 0 {
            result = NSEvent.ModifierFlags(rawValue: result.rawValue | deviceBits)
        }
        return result
    }

    private func applyingInterceptedModifiers(to mods: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        guard !interceptedModifierKeyCodes.isEmpty else { return mods }
        var raw = mods.rawValue
        if interceptedModifierKeyCodes.contains(54) {
            raw |= NSEvent.ModifierFlags.command.rawValue
            raw |= UInt(Self.rightCommandDeviceMask)
        }
        if interceptedModifierKeyCodes.contains(61) {
            raw |= NSEvent.ModifierFlags.option.rawValue
            raw |= UInt(Self.rightOptionDeviceMask)
        }
        return NSEvent.ModifierFlags(rawValue: raw)
    }

    private var tapLocationLabel = "none"

    private func notifyStatus(active: Bool, trusted: Bool) {
        let callback = onTapStatusChanged
        DispatchQueue.main.async {
            callback?(active, trusted)
        }
    }

    func setActive(_ enabled: Bool, promptIfUntrusted: Bool = false) {
        if enabled {
            start(promptIfUntrusted: promptIfUntrusted)
        } else {
            stop()
        }
    }

    private func start(promptIfUntrusted: Bool) {
        active = true
        if let machPort {
            CGEvent.tapEnable(tap: machPort, enable: true)
            notifyStatus(active: true, trusted: true)
            return
        }

        let trusted: Bool
        if promptIfUntrusted {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(options)
        } else {
            trusted = AXIsProcessTrusted()
        }
        let listenAccess = CGPreflightListenEventAccess()

        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<SystemHotkeyCapture>.fromOpaque(refcon).takeUnretainedValue()
            return owner.handleTapEvent(type: type, event: event)
        }

        var createdTap: CFMachPort?
        var chosenLabel = "none"
        for (label, location) in [("cghid", CGEventTapLocation.cghidEventTap), ("cgSession", CGEventTapLocation.cgSessionEventTap)] {
            if let tap = CGEvent.tapCreate(
                tap: location,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: CGEventMask(mask),
                callback: callback,
                userInfo: refcon
            ) {
                createdTap = tap
                chosenLabel = label
                break
            }
        }

        guard let tap = createdTap else {
            active = false
            tapLocationLabel = "none"
            MRDLog.log("hotkey: CGEvent.tapCreate FAILED (axTrusted=\(trusted), listenAccess=\(listenAccess), prompt=\(promptIfUntrusted))")
            notifyStatus(active: false, trusted: trusted)
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        machPort = tap
        runLoopSource = source
        tapLocationLabel = chosenLabel
        MRDLog.log("hotkey: tap active via \(chosenLabel) (axTrusted=\(trusted), listenAccess=\(listenAccess))")
        notifyStatus(active: true, trusted: true)
    }

    func stop() {
        let wasActive = active || machPort != nil
        active = false
        localEscapeSwallowed = false
        if !interceptedKeyCodes.isEmpty {
            let held = interceptedKeyCodes.sorted()
            interceptedKeyCodes.removeAll()
            for code in held {
                emit(keyCode: code, down: false, flags: [])
            }
        }
        if !interceptedModifierKeyCodes.isEmpty {
            let heldMods = interceptedModifierKeyCodes.sorted()
            interceptedModifierKeyCodes.removeAll()
            for code in heldMods {
                emit(keyCode: code, down: false, flags: [])
            }
        }
        if let machPort {
            CGEvent.tapEnable(tap: machPort, enable: false)
            CFMachPortInvalidate(machPort)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        machPort = nil
        runLoopSource = nil
        tapLocationLabel = "none"
        if wasActive {
            MRDLog.log("hotkey: tap stopped")
        }
        notifyStatus(active: false, trusted: AXIsProcessTrusted())
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            MRDLog.log("hotkey: tap disabled (\(type.rawValue)), re-enabling=\(active)")
            if active, let machPort {
                CGEvent.tapEnable(tap: machPort, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let mods = Self.modifierFlags(from: event.flags)
        let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
        let swallowed = processKeyEvent(type: type, keyCode: keyCode, flags: mods, sourcePID: sourcePID)
        return swallowed ? nil : Unmanaged.passUnretained(event)
    }

    func processKeyEvent(
        type: CGEventType,
        keyCode: UInt16,
        flags mods: NSEvent.ModifierFlags,
        sourcePID: Int64,
        ignoreActiveFlag: Bool = false
    ) -> Bool {
        guard ignoreActiveFlag || active else { return false }
        // 避免误拦自己进程注入的合成事件
        if sourcePID == Int64(getpid()) {
            return false
        }
        // 运行时二次复核：非当前活跃/key 窗口（或切了空间/最小化/弹了 sheet）时绝不吞键
        if let shouldInterceptNow, !shouldInterceptNow() {
            if active {
                DispatchQueue.main.async { [weak self] in
                    self?.stop()
                }
            }
            return false
        }

        if type == .flagsChanged {
            guard Self.shouldInterceptSpecialModifierKey(keyCode: keyCode) else {
                return false
            }
            let down = Self.modifierDownState(keyCode: keyCode, flags: mods)
            if down {
                interceptedModifierKeyCodes.insert(keyCode)
            } else {
                interceptedModifierKeyCodes.remove(keyCode)
            }
            let emittedMods = applyingInterceptedModifiers(to: mods)
            MRDLog.log("hotkey: intercept modifier keyCode=\(keyCode) down=\(down) mods=0x\(String(emittedMods.rawValue, radix: 16)) via \(tapLocationLabel)")
            emit(keyCode: keyCode, down: down, flags: emittedMods)
            return true
        }

        if Self.isLocalEscapeToggle(keyCode: keyCode, flags: mods) {
            if type == .keyDown {
                MRDLog.log("hotkey: local escape toggle pressed")
                localEscapeSwallowed = true
                DispatchQueue.main.async { [weak self] in
                    self?.onEscapeToggle?()
                }
            } else {
                localEscapeSwallowed = false
            }
            return true
        }

        if type == .keyUp, localEscapeSwallowed, keyCode == 53 {
            localEscapeSwallowed = false
            return true
        }

        let effectiveMods = applyingInterceptedModifiers(to: mods)

        if type == .keyDown {
            let shouldIntercept = !interceptedModifierKeyCodes.isEmpty
                || Self.shouldInterceptSystemHotkey(keyCode: keyCode, flags: effectiveMods)
            guard shouldIntercept else {
                return false
            }
            MRDLog.log("hotkey: intercept down keyCode=\(keyCode) mods=0x\(String(effectiveMods.rawValue, radix: 16)) via \(tapLocationLabel)")
            interceptedKeyCodes.insert(keyCode)
            emit(keyCode: keyCode, down: true, flags: effectiveMods)
            return true
        }

        if type == .keyUp, interceptedKeyCodes.remove(keyCode) != nil {
            emit(keyCode: keyCode, down: false, flags: effectiveMods)
            return true
        }

        return false
    }

    private func emit(keyCode: UInt16, down: Bool, flags: NSEvent.ModifierFlags) {
        var message = ControlMessage(type: Msg.key)
        message.keyCode = keyCode
        message.down = down
        message.flags = UInt64(flags.rawValue)
        onHotkeyEvent?(message)
    }
}

// MARK: - 渲染 + 输入画布

/// 同时承担两件事：
/// 1. 以 AVSampleBufferDisplayLayer 作为 backing layer 做硬解渲染（零拷贝上屏）
/// 2. 捕获本地鼠标/键盘，转成归一化控制消息（保留本地原生光标实现零延迟跟手）
final class RemoteCanvasView: NSView {

    var onControl: ((ControlMessage) -> Void)?
    weak var session: ClientSession?

    /// 屏幕真实刷新节拍：CADisplayLink 按需采样（附着/切屏/每 10s 采样 1.15s，窗口不可见时暂停）。
    /// 避免长期以 120Hz 唤醒主线程并反复抢锁，同时保留真实的显示刷新率测量。
    private var refreshLink: CADisplayLink?
    private var refreshSamplingStopWorkItem: DispatchWorkItem?
    private var refreshSamplingPeriodicTimer: Timer?
    private var displayTicksSinceStart = 0
    private var viewportPauseWorkItem: DispatchWorkItem?
    private var reportedViewportVisible = true

    var uncoalescedMouse: Bool = false {
        didSet {
            if oldValue != uncoalescedMouse {
                applyMouseCoalescing()
            }
        }
    }

    var captureSystemHotkeys: Bool = true {
        didSet {
            if oldValue != captureSystemHotkeys {
                syncSystemHotkeyTap()
            }
        }
    }

    let hotkeyCapture = SystemHotkeyCapture()

    var displayLayer: AVSampleBufferDisplayLayer? {
        layer as? AVSampleBufferDisplayLayer
    }

    private var trackingAreaRef: NSTrackingArea?
    private(set) var remoteCursor: NSCursor?
    /// 远端把光标烧进了视频：隐藏本地光标（否则会看到两个指针）。
    private var remoteCursorInVideo = false
    private var windowObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var hasPromptedAccessibility = false
    private var retryTapTimer: Timer?
    private var leftDown = false
    private var rightDown = false
    private var otherDown = false
    private var dragHasValidFiles = false

    private var isForegroundKeyCanvas: Bool {
        guard captureSystemHotkeys, let window else { return false }
        return NSApp.isActive
            && window.isKeyWindow
            && !window.isMiniaturized
            && window.isOnActiveSpace
            && window.attachedSheet == nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        registerForDraggedTypes([.fileURL])
        hotkeyCapture.shouldInterceptNow = { [weak self] in
            self?.isForegroundKeyCanvas ?? false
        }
        hotkeyCapture.onHotkeyEvent = { [weak self] msg in
            self?.onControl?(msg)
        }
    }

    deinit {
        retryTapTimer?.invalidate()
        viewportPauseWorkItem?.cancel()
        removeWindowObservers()
        hotkeyCapture.stop()
        stopRefreshLink()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 让 NSView 的 backing layer 直接就是视频层
    override func makeBackingLayer() -> CALayer {
        let displayLayer = AVSampleBufferDisplayLayer()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        displayLayer.isOpaque = true
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                           sourceClock: CMClockGetHostTimeClock(),
                                           timebaseOut: &timebase) == noErr,
           let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1.0)
            displayLayer.controlTimebase = timebase
        }
        return displayLayer
    }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        removeWindowObservers()
        if newWindow == nil {
            retryTapTimer?.invalidate()
            retryTapTimer = nil
            viewportPauseWorkItem?.cancel()
            viewportPauseWorkItem = nil
            releasePressedButtons()
            hotkeyCapture.stop()
            stopRefreshLink()
            NSEvent.isMouseCoalescingEnabled = true
        }
    }

    private func applyMouseCoalescing() {
        if window != nil {
            NSEvent.isMouseCoalescingEnabled = !uncoalescedMouse
        } else {
            NSEvent.isMouseCoalescingEnabled = true
        }
    }

    private func releasePressedButtons() {
        if leftDown {
            leftDown = false
            emitSyntheticButton(button: 0, down: false)
        }
        if rightDown {
            rightDown = false
            emitSyntheticButton(button: 1, down: false)
        }
        if otherDown {
            otherDown = false
            emitSyntheticButton(button: 2, down: false)
        }
    }

    private func emitSyntheticButton(button: Int, down: Bool) {
        var message = ControlMessage(type: Msg.button)
        message.x = 0.5
        message.y = 0.5
        message.button = button
        message.down = down
        message.count = 1
        onControl?(message)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        applyMouseCoalescing()
        if let window {
            window.makeFirstResponder(self)
            reportScreenResolution(for: window)
            installWindowObservers(for: window)
            syncSystemHotkeyTap()
            startRefreshLink()
            evaluateViewportVisibility()
            session?.syncClipboardNow()
            // hello 可能早于视图挂窗到达（那时 invalidateCursorRects 无效），挂窗后补一次。
            refreshCursorRects()
        } else {
            retryTapTimer?.invalidate()
            retryTapTimer = nil
            viewportPauseWorkItem?.cancel()
            viewportPauseWorkItem = nil
            hotkeyCapture.stop()
            stopRefreshLink()
        }
    }

    private func installWindowObservers(for window: NSWindow) {
        let nc = NotificationCenter.default
        let onActivate: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncSystemHotkeyTap()
                self?.session?.syncClipboardNow()
                // 切回本 App / 本窗口重新变 key 时 AppKit 会重置成系统箭头，必须重新铺 cursor rects。
                self?.refreshCursorRects()
            }
        }
        let onDeactivate: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.retryTapTimer?.invalidate()
                self?.retryTapTimer = nil
                self?.releasePressedButtons()
                self?.hotkeyCapture.stop()
            }
        }
        let onSpaceOrScreen: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncSystemHotkeyTap()
                self?.evaluateViewportVisibility()
                // 切 Space / 进出全屏后窗口会重建 cursor rects，embedded 的透明光标要重新挂上。
                self?.refreshCursorRects()
            }
        }
        let onVisibility: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateViewportVisibility()
            }
        }
        let onScreenChanged: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else { return }
                self.reportScreenResolution(for: window)
                self.session?.invalidateDisplayHz()
                self.beginRefreshSamplingWindow()
                self.refreshCursorRects()
            }
        }

        windowObservers = [
            nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main, using: onActivate),
            nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main, using: onActivate),
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main, using: onDeactivate),
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main, using: onDeactivate),
            nc.addObserver(forName: NSWindow.willMiniaturizeNotification, object: window, queue: .main, using: onDeactivate),
            nc.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main, using: onVisibility),
            nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main, using: onVisibility),
            nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main, using: onVisibility),
            nc.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main, using: onScreenChanged),
            nc.addObserver(forName: NSApplication.didHideNotification, object: NSApp, queue: .main, using: { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.retryTapTimer?.invalidate()
                    self?.retryTapTimer = nil
                    self?.releasePressedButtons()
                    self?.hotkeyCapture.stop()
                    self?.evaluateViewportVisibility()
                }
            }),
            nc.addObserver(forName: NSApplication.didUnhideNotification, object: NSApp, queue: .main, using: onVisibility),
            nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main, using: onSpaceOrScreen),
            nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main, using: onSpaceOrScreen)
        ]

        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: onSpaceOrScreen)
        ]
    }

    private func removeWindowObservers() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        let ws = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            ws.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    // MARK: - 窗口可见性（后台/最小化自适应暂停）

    static func isViewportVisible(
        hasWindow: Bool,
        isMiniaturized: Bool,
        isAppHidden: Bool,
        isOcclusionVisible: Bool
    ) -> Bool {
        hasWindow && !isMiniaturized && !isAppHidden && isOcclusionVisible
    }

    private var isCurrentlyViewportVisible: Bool {
        guard let window else { return false }
        return Self.isViewportVisible(
            hasWindow: true,
            isMiniaturized: window.isMiniaturized,
            isAppHidden: NSApp.isHidden,
            isOcclusionVisible: window.occlusionState.contains(.visible)
        )
    }

    private func evaluateViewportVisibility() {
        let visible = isCurrentlyViewportVisible
        if visible {
            viewportPauseWorkItem?.cancel()
            viewportPauseWorkItem = nil
            beginRefreshSamplingWindow()
            if !reportedViewportVisible {
                reportedViewportVisible = true
                session?.setViewportPaused(false)
            }
        } else {
            pauseRefreshLink()
            guard reportedViewportVisible, viewportPauseWorkItem == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.viewportPauseWorkItem = nil
                guard !self.isCurrentlyViewportVisible, self.reportedViewportVisible else { return }
                self.reportedViewportVisible = false
                self.session?.setViewportPaused(true)
            }
            viewportPauseWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
        }
    }

    // MARK: - 屏幕刷新节拍（按需采样，避免 120Hz 空跑锁竞争）

    private func startRefreshLink() {
        if refreshLink == nil {
            let link = displayLink(target: self, selector: #selector(handleDisplayTick))
            link.add(to: .main, forMode: .common)
            refreshLink = link
        }
        if refreshSamplingPeriodicTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
                self?.beginRefreshSamplingWindow()
            }
            RunLoop.main.add(timer, forMode: .common)
            refreshSamplingPeriodicTimer = timer
        }
        beginRefreshSamplingWindow()
    }

    private func beginRefreshSamplingWindow() {
        guard isCurrentlyViewportVisible else {
            pauseRefreshLink()
            return
        }
        if refreshLink == nil {
            let link = displayLink(target: self, selector: #selector(handleDisplayTick))
            link.add(to: .main, forMode: .common)
            refreshLink = link
        }
        refreshLink?.isPaused = false
        refreshSamplingStopWorkItem?.cancel()
        let stopItem = DispatchWorkItem { [weak self] in
            self?.refreshLink?.isPaused = true
            self?.refreshSamplingStopWorkItem = nil
        }
        refreshSamplingStopWorkItem = stopItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15, execute: stopItem)
    }

    private func pauseRefreshLink() {
        refreshSamplingStopWorkItem?.cancel()
        refreshSamplingStopWorkItem = nil
        refreshLink?.isPaused = true
    }

    private func stopRefreshLink() {
        refreshSamplingStopWorkItem?.cancel()
        refreshSamplingStopWorkItem = nil
        refreshSamplingPeriodicTimer?.invalidate()
        refreshSamplingPeriodicTimer = nil
        refreshLink?.invalidate()
        refreshLink = nil
    }

    /// 每个 vsync 一次：交给 session 统计「真实刷新率」。
    @objc private func handleDisplayTick() {
        displayTicksSinceStart &+= 1
        session?.noteDisplayTick()
    }

    private func syncSystemHotkeyTap() {
        guard isForegroundKeyCanvas else {
            retryTapTimer?.invalidate()
            retryTapTimer = nil
            hotkeyCapture.setActive(false, promptIfUntrusted: false)
            return
        }
        let prompt = !hasPromptedAccessibility
        if prompt {
            hasPromptedAccessibility = true
        }
        hotkeyCapture.setActive(true, promptIfUntrusted: prompt)
        if hotkeyCapture.isRunning {
            retryTapTimer?.invalidate()
            retryTapTimer = nil
        } else if retryTapTimer == nil {
            // 若用户切去「系统设置」勾选辅助功能，回到窗口前每 1.5s 自动重检一次并立即激活
            retryTapTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
                guard let self else {
                    timer.invalidate()
                    return
                }
                guard self.isForegroundKeyCanvas else {
                    timer.invalidate()
                    self.retryTapTimer = nil
                    return
                }
                self.hotkeyCapture.setActive(true, promptIfUntrusted: false)
                if self.hotkeyCapture.isRunning {
                    timer.invalidate()
                    self.retryTapTimer = nil
                }
            }
        }
    }

    private func reportScreenResolution(for window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let scale = Double(screen.backingScaleFactor)
        let width = Int((screen.frame.width * screen.backingScaleFactor).rounded())
        let height = Int((screen.frame.height * screen.backingScaleFactor).rounded())
        // 画布所在屏的实际刷新率（ProMotion 上限），被控端用它决定虚拟屏刷新率。
        let refreshHz = screen.maximumFramesPerSecond
        session?.updateClientScreen(width: width, height: height, scale: scale, refreshHz: refreshHz)
    }

    // MARK: 追踪区域（移动事件）

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
        refreshCursorRects()
    }

    /// 被控端把光标烧进视频时，隐藏本地光标（用全透明光标占位）。
    ///
    /// 关键：不能用裸的 `NSImage(size:)`——它只有画布尺寸、没有任何 bitmap representation，
    /// AppKit 无法把这样的图栅格化成光标，`NSCursor(image:hotSpot:)` 会静默回落到系统箭头，
    /// 于是本地光标照样可见，和视频里烧进去的那个光标形成"两个鼠标"。
    /// 必须显式挂一张全零 alpha 的位图（SDL/Flutter 的 invisible cursor 也是这个做法）。
    static let invisibleCursor: NSCursor = makeInvisibleCursor()

    /// 32×32、alpha 全 0 的透明光标，供 embedded 模式隐藏本地光标。
    static func makeInvisibleCursor() -> NSCursor {
        let side = 32
        let image = NSImage(size: NSSize(width: side, height: side))
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: side * 4,
            bitsPerPixel: 32
        ) {
            if let bitmap = rep.bitmapData {
                memset(bitmap, 0, rep.bytesPerRow * rep.pixelsHigh)
            }
            image.addRepresentation(rep)
        }
        return NSCursor(image: image, hotSpot: .zero)
    }

    func updateRemoteCursorInVideo(_ embedded: Bool) {
        guard remoteCursorInVideo != embedded else {
            refreshCursorRects()
            return
        }
        remoteCursorInVideo = embedded
        refreshCursorRects()
    }

    func updateRemoteCursor(_ cursor: NSCursor?) {
        remoteCursor = cursor
        refreshCursorRects()
    }

    /// 重算 cursor rects；若指针此刻已经停在画布内，AppKit 不会等下一次鼠标移动才换光标，
    /// 这里主动 set 一次，保证 embedded 开关（含重连后 hello 再下发）立即生效。
    private func refreshCursorRects() {
        guard let window else { return }
        window.invalidateCursorRects(for: self)
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard window.isKeyWindow, NSApp.isActive, bounds.contains(point) else { return }
        if remoteCursorInVideo {
            Self.invisibleCursor.set()
        } else if let remoteCursor {
            remoteCursor.set()
        }
    }

    /// cursor rect 命中时 AppKit 会发 cursorUpdate；SwiftUI 重建 cursor rects 后也能靠它兜底。
    override func cursorUpdate(with event: NSEvent) {
        guard remoteCursorInVideo || remoteCursor != nil else {
            super.cursorUpdate(with: event)
            return
        }
        if remoteCursorInVideo {
            Self.invisibleCursor.set()
        } else if let remoteCursor {
            remoteCursor.set()
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if remoteCursorInVideo {
            // embedded 模式铺满整个画布（含 resizeAspect 黑边）：黑边里也不留系统箭头，
            // 否则视频内光标被夹在边缘时，会和黑边上的本地箭头同屏，看起来仍是两个鼠标。
            addCursorRect(bounds, cursor: Self.invisibleCursor)
        } else if let remoteCursor {
            addCursorRect(videoRect(), cursor: remoteCursor)
        }
    }

    // MARK: 坐标归一化

    /// 视频实际显示区域（`.resizeAspect` 会留黑边，坐标必须按视频矩形算，否则越靠边越偏）
    static func videoRect(in bounds: CGRect, remoteSize: CGSize) -> CGRect {
        guard remoteSize.width > 0, remoteSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let aspect = remoteSize.width / remoteSize.height
        let viewAspect = bounds.width / bounds.height
        if viewAspect > aspect {
            let w = bounds.height * aspect
            return CGRect(x: (bounds.width - w) / 2, y: 0, width: w, height: bounds.height)
        } else {
            let h = bounds.width / aspect
            return CGRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
        }
    }

    static func normalizedPoint(_ point: CGPoint, in bounds: CGRect, remoteSize: CGSize) -> (Double, Double) {
        let rect = videoRect(in: bounds, remoteSize: remoteSize)
        guard rect.width > 0, rect.height > 0 else { return (0.5, 0.5) }
        let x = min(max((point.x - rect.minX) / rect.width, 0), 1)
        let y = min(max(1 - (point.y - rect.minY) / rect.height, 0), 1)
        return (Double(x), Double(y))
    }

    private func videoRect() -> CGRect {
        Self.videoRect(in: bounds, remoteSize: session?.remoteSize ?? .zero)
    }

    /// 把窗口内坐标转成 0...1 的相对比例，y 轴翻成「左上角为原点」，
    /// 被控端再乘以自己的屏幕尺寸，这样两边分辨率/缩放不同也不会点歪。
    private func normalized(_ point: NSPoint) -> (Double, Double) {
        Self.normalizedPoint(point, in: bounds, remoteSize: session?.remoteSize ?? .zero)
    }

    private func emitMove(_ event: NSEvent) {
        emitMove(atWindowPoint: event.locationInWindow)
    }

    private func emitMove(atWindowPoint windowPoint: NSPoint) {
        let point = convert(windowPoint, from: nil)
        let (x, y) = normalized(point)
        var message = ControlMessage(type: Msg.mouse)
        message.x = x
        message.y = y
        onControl?(message)
    }

    // MARK: 拖放文件接收（NSDraggingDestination）

    private func draggedFileURLs(from sender: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let items = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
        return items ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = draggedFileURLs(from: sender)
        dragHasValidFiles = !urls.isEmpty && session?.canSendFiles == true
        guard dragHasValidFiles else { return [] }
        emitMove(atWindowPoint: sender.draggingLocation)
        session?.updateDraggingState(isOver: true, itemCount: urls.count)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard dragHasValidFiles, session?.canSendFiles == true else { return [] }
        emitMove(atWindowPoint: sender.draggingLocation)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dragHasValidFiles = false
        session?.updateDraggingState(isOver: false, itemCount: 0)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dragHasValidFiles = false
        let urls = draggedFileURLs(from: sender)
        guard !urls.isEmpty else {
            session?.updateDraggingState(isOver: false, itemCount: 0)
            return false
        }
        let point = convert(sender.draggingLocation, from: nil)
        let (dropX, dropY) = normalized(point)
        emitMove(atWindowPoint: sender.draggingLocation)
        session?.sendDroppedFiles(urls, dropX: dropX, dropY: dropY)
        return true
    }

    // MARK: 鼠标

    override func mouseMoved(with event: NSEvent) { emitMove(event) }
    override func mouseDragged(with event: NSEvent) { emitMove(event) }
    override func rightMouseDragged(with event: NSEvent) { emitMove(event) }
    override func otherMouseDragged(with event: NSEvent) { emitMove(event) }

    override func mouseDown(with event: NSEvent) { handleButton(event, button: 0, down: true) }
    override func mouseUp(with event: NSEvent) { handleButton(event, button: 0, down: false) }
    override func rightMouseDown(with event: NSEvent) { handleButton(event, button: 1, down: true) }
    override func rightMouseUp(with event: NSEvent) { handleButton(event, button: 1, down: false) }
    override func otherMouseDown(with event: NSEvent) { handleButton(event, button: 2, down: true) }
    override func otherMouseUp(with event: NSEvent) { handleButton(event, button: 2, down: false) }

    private func handleButton(_ event: NSEvent, button: Int, down: Bool) {
        if down { window?.makeFirstResponder(self) }
        switch button {
        case 0: leftDown = down
        case 1: rightDown = down
        default: otherDown = down
        }
        emitButton(event, button: button, down: down)
    }

    private func emitButton(_ event: NSEvent, button: Int, down: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        let (x, y) = normalized(point)
        var message = ControlMessage(type: Msg.button)
        message.x = x
        message.y = y
        message.button = button
        message.down = down
        message.count = event.clickCount
        onControl?(message)
    }

    override func scrollWheel(with event: NSEvent) {
        var dx = Double(event.scrollingDeltaX)
        var dy = Double(event.scrollingDeltaY)
        if event.hasPreciseScrollingDeltas == false {
            dx *= 10
            dy *= 10
        }
        guard abs(dx) > 0.01 || abs(dy) > 0.01 else { return }
        var message = ControlMessage(type: Msg.scroll)
        message.dx = dx
        message.dy = dy
        onControl?(message)
    }

    // MARK: 键盘

    override func keyDown(with event: NSEvent) {
        emitKey(event, down: true)
    }

    override func keyUp(with event: NSEvent) {
        emitKey(event, down: false)
    }

    /// 修饰键（Shift/Cmd/Option/Ctrl/CapsLock）走 flagsChanged，
    /// 这里根据当前 flags 判断是按下还是抬起，被控端据此注入对应事件。
    override func flagsChanged(with event: NSEvent) {
        let mask = Self.modifierMask(for: event.keyCode)
        let flags = event.modifierFlags
        let down = mask.map { flags.contains($0) } ?? false
        emitKey(event, down: down)
    }

    /// Cmd+Q / Cmd+W 这类快捷键必须被截住转发给远端，否则会被本机 App 吃掉
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        emitKey(event, down: true)
        return true
    }

    private func emitKey(_ event: NSEvent, down: Bool) {
        var message = ControlMessage(type: Msg.key)
        message.keyCode = event.keyCode
        message.down = down
        message.flags = UInt64(event.modifierFlags.rawValue)
        onControl?(message)
    }

    private static func modifierMask(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch keyCode {
        case 55, 54: return .command      // 左/右 Command
        case 56, 60: return .shift        // 左/右 Shift
        case 58, 61: return .option       // 左/右 Option
        case 59, 62: return .control      // 左/右 Control
        case 57: return .capsLock         // Caps Lock
        case 63: return .function         // Fn
        default: return nil
        }
    }
}

// MARK: - SwiftUI 包装

struct CanvasView: NSViewRepresentable {
    let session: ClientSession
    let uncoalescedMouse: Bool
    let captureSystemHotkeys: Bool
    let onEscapeHotkeyToggle: () -> Void
    let onHotkeyTapStatusChanged: (Bool, Bool) -> Void

    func makeNSView(context: Context) -> RemoteCanvasView {
        let view = RemoteCanvasView(frame: .zero)
        view.session = session
        view.uncoalescedMouse = uncoalescedMouse
        view.hotkeyCapture.onEscapeToggle = onEscapeHotkeyToggle
        view.hotkeyCapture.onTapStatusChanged = onHotkeyTapStatusChanged
        view.captureSystemHotkeys = captureSystemHotkeys
        view.onControl = { [weak session] message in
            session?.send(message)
        }
        session.onCursorShape = { [weak view] cursor in
            view?.updateRemoteCursor(cursor)
        }
        session.onCursorInVideo = { [weak view] embedded in
            view?.updateRemoteCursorInVideo(embedded)
        }
        view.updateRemoteCursorInVideo(session.remoteCursorInVideo)
        view.updateRemoteCursor(session.currentRemoteCursor)
        if let displayLayer = view.displayLayer {
            session.attach(layer: displayLayer)
        }
        return view
    }

    func updateNSView(_ nsView: RemoteCanvasView, context: Context) {
        nsView.uncoalescedMouse = uncoalescedMouse
        nsView.hotkeyCapture.onEscapeToggle = onEscapeHotkeyToggle
        nsView.hotkeyCapture.onTapStatusChanged = onHotkeyTapStatusChanged
        nsView.captureSystemHotkeys = captureSystemHotkeys
    }

    func makeCoordinator() -> ClientSession {
        session
    }

    static func dismantleNSView(_ nsView: RemoteCanvasView, coordinator: ClientSession) {
        nsView.hotkeyCapture.onTapStatusChanged = nil
        nsView.hotkeyCapture.onEscapeToggle = nil
        nsView.hotkeyCapture.stop()
        nsView.onControl = nil
        nsView.updateRemoteCursor(nil)
        // 退出推流时恢复本地光标，避免透明光标残留到下一屏。
        nsView.updateRemoteCursorInVideo(false)
        coordinator.onCursorShape = nil
        coordinator.onCursorInVideo = nil
        coordinator.detach()
    }
}
