import Foundation

enum ResolutionPreset: String, CaseIterable, Identifiable {
    case uhd4kHiDPI
    case qhd2k
    case fhd1080p

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .uhd4kHiDPI: return 3840
        case .qhd2k: return 2560
        case .fhd1080p: return 1920
        }
    }

    var height: Int {
        switch self {
        case .uhd4kHiDPI: return 2160
        case .qhd2k: return 1440
        case .fhd1080p: return 1080
        }
    }

    var hiDPI: Bool {
        self == .uhd4kHiDPI
    }

    var title: String {
        switch self {
        case .uhd4kHiDPI: return "4K HiDPI (1080p)"
        case .qhd2k: return "2K (2560×1440)"
        case .fhd1080p: return "1080p (1920×1080)"
        }
    }
}

enum RefreshRateValidator {
    static let presets: [Double] = [60, 90, 120]
    static let defaultRate: Double = 60
    static let validRange: ClosedRange<Double> = 24...240

    static func parse(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let value = Double(trimmed),
              value.isFinite,
              validRange.contains(value) else {
            return nil
        }
        return value
    }

    static func format(_ hz: Double) -> String {
        if abs(hz - hz.rounded()) < 0.005 {
            return "\(Int(hz.rounded()))"
        }
        var text = String(format: "%.2f", hz)
        while text.contains(".") && (text.hasSuffix("0") || text.hasSuffix(".")) {
            text.removeLast()
        }
        return text
    }

    static func isPreset(_ hz: Double) -> Bool {
        presets.contains { abs($0 - hz) < 0.01 }
    }
}

final class DisplayPreferencesStore {
    enum Keys {
        static let resolutionPreset = "MRDVirtualDisplay.resolutionPreset"
        static let refreshRate = "MRDVirtualDisplay.refreshRate"
        static let autoStartVirtualDisplay = "MRDStartup.autoStartVirtualDisplay"
        static let autoStartHost = "MRDStartup.autoStartHost"
    }

    private let defaults: UserDefaults

    var resolutionPreset: ResolutionPreset {
        get {
            guard let raw = defaults.string(forKey: Keys.resolutionPreset),
                  let preset = ResolutionPreset(rawValue: raw) else {
                return .uhd4kHiDPI
            }
            return preset
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.resolutionPreset) }
    }

    var refreshRate: Double {
        get {
            guard let value = defaults.object(forKey: Keys.refreshRate) as? Double,
                  value.isFinite,
                  RefreshRateValidator.validRange.contains(value) else {
                return RefreshRateValidator.defaultRate
            }
            return value
        }
        set {
            let clamped = RefreshRateValidator.validRange.contains(newValue) && newValue.isFinite
                ? newValue
                : RefreshRateValidator.defaultRate
            defaults.set(clamped, forKey: Keys.refreshRate)
        }
    }

    var autoStartVirtualDisplay: Bool {
        get { defaults.object(forKey: Keys.autoStartVirtualDisplay) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.autoStartVirtualDisplay) }
    }

    var autoStartHost: Bool {
        get { defaults.object(forKey: Keys.autoStartHost) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.autoStartHost) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }
}

final class StreamTuningStore {
    enum Keys {
        static let uncoalescedMouse = "MRDTuning.uncoalescedMouse"
        static let constantFPS = "MRDTuning.constantFPS"
        static let captureSystemHotkeys = "MRDTuning.captureSystemHotkeys"
        static let showStatsOverlay = "MRDTuning.showStatsOverlay"
        static let targetFPSOverride = "MRDTuning.targetFPSOverride"
        static let wideGamut = "MRDTuning.wideGamut"
        static let audioMuted = "MRDTuning.audioMuted"
        static let showStreamToolbar = "MRDTuning.showStreamToolbar"
        static let muteHostAudio = "MRDTuning.muteHostAudio"
    }

    /// 目标帧率覆盖的可选值：0 = 自动跟随显示器刷新率
    static let allowedTargetFPSOverrides = [0, 60, 90, 120, 144]

    static func normalizedTargetFPSOverride(_ value: Int) -> Int {
        allowedTargetFPSOverrides.contains(value) ? value : 0
    }

    private let defaults: UserDefaults

    var uncoalescedMouse: Bool {
        get { defaults.object(forKey: Keys.uncoalescedMouse) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.uncoalescedMouse) }
    }

    var constantFPS: Bool {
        get { defaults.object(forKey: Keys.constantFPS) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.constantFPS) }
    }

    var captureSystemHotkeys: Bool {
        get { defaults.object(forKey: Keys.captureSystemHotkeys) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.captureSystemHotkeys) }
    }

    var showStatsOverlay: Bool {
        get { defaults.object(forKey: Keys.showStatsOverlay) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.showStatsOverlay) }
    }

    /// 广色域（Display P3）采集与标记。默认关：与历史行为（BT.709 / 显示器自身色彩空间）完全一致。
    /// 打开后要求两端都在 P3 屏上才看得出差别；sRGB 屏由系统色调映射回 sRGB，不会变色。
    var wideGamut: Bool {
        get { defaults.object(forKey: Keys.wideGamut) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.wideGamut) }
    }

    /// 主控端本地静音开关（默认不静音，收到音频流即播放）
    var audioMuted: Bool {
        get { defaults.object(forKey: Keys.audioMuted) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.audioMuted) }
    }

    /// 是否在远程画面右上角显示悬浮控制胶囊栏（默认关：全部放在菜单栏「体验开关」里，避免遮挡远端菜单栏）
    var showStreamToolbar: Bool {
        get { defaults.object(forKey: Keys.showStreamToolbar) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.showStreamToolbar) }
    }

    /// 被控端有远程音频连接时自动静音被控端本机扬声器（默认开，避免双端同时出声回响）
    var muteHostAudio: Bool {
        get { defaults.object(forKey: Keys.muteHostAudio) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.muteHostAudio) }
    }

    /// 被控端目标帧率覆盖（0 = 默认，沿用 ≤60 的原有行为）。
    /// 只允许 `allowedTargetFPSOverrides` 里的值，其它值（含历史脏数据）读出来一律当 0。
    var targetFPSOverride: Int {
        get {
            guard let value = defaults.object(forKey: Keys.targetFPSOverride) as? Int else { return 0 }
            return Self.normalizedTargetFPSOverride(value)
        }
        set { defaults.set(Self.normalizedTargetFPSOverride(newValue), forKey: Keys.targetFPSOverride) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }
}
