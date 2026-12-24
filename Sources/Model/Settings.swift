import Foundation
import AppKit

enum ScopeMode: String, CaseIterable {
    case peaking, zebra, falseColor
    var title: String {
        switch self {
        case .peaking: return "Focus Peaking"
        case .zebra: return "Zebra"
        case .falseColor: return "False Color"
        }
    }
    var subtitle: String {
        switch self {
        case .peaking: return "Highlight sharp edges"
        case .zebra: return "Expose above threshold"
        case .falseColor: return "IRE exposure map"
        }
    }
}

/// Fully-describes one input choice. Persisted as a string key.
enum SourceSelection: Hashable {
    case deckLink(deviceIdx: Int)   // index into DLManager.listDevices()
    case syphon(uuid: String)
    case pattern(GeneratedPattern)  // bars at a resolution, or black at an IRE

    func encode() -> String {
        switch self {
        case .deckLink(let i):               return "decklink:\(i)"
        case .syphon(let u):                 return "syphon:\(u)"
        case .pattern(.bars(let r)):         return "bars:\(r.rawValue)"
        case .pattern(.black(let ire)):      return "black:\(ire)"
        }
    }

    static func decode(_ s: String) -> SourceSelection? {
        let parts = s.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "decklink":
            return Int(parts[1]).map { .deckLink(deviceIdx: $0) }
        case "syphon":
            return .syphon(uuid: parts[1])
        case "bars":
            return ColorBarsResolution(rawValue: parts[1]).map { .pattern(.bars($0)) }
        case "black":
            return Double(parts[1]).map { .pattern(.black(ire: $0)) }
        default: return nil
        }
    }
}

final class Settings {
    static let shared = Settings()
    static let didChange = Notification.Name("SDIScope.Settings.didChange")

    private let defaults = UserDefaults.standard
    private init() {
        defaults.register(defaults: [
            "mode": "peaking",
            "selectedSource": "decklink:0",
            "inputDeviceIdx": 0,
            "inputConnectionIdx": 0,
            "outputDeviceIdx": 0,
            "outputConnectionIdx": 0,
            "peakingColorHex": "#ff0000",
            "peakingSensitivity": 300,
            "peakingBlackWhite": false,
            "peakingBgBrightness": 1.0,
            "zebraThreshold": 95,
            "zebraBgBrightness": 1.0,
            "zebraBlackWhite": false,
            "falseColorBins": Settings.defaultFalseColor,
            "outputEnabled": true,
            "barsResolution": ColorBarsResolution.hd1080.rawValue,
            "syphonServerUUID": ""
        ])
    }

    static let defaultFalseColor: [String] = [
        "#2c003e", "#4b0082",
        "#6a0dad", "#0000ff", "#1e90ff", "#00ced1", "#00ff00",
        "#adff2f", "#ffff00", "#ffa500", "#ff4500", "#ff0000",
        "#ffffff"
    ]

    private func notify() {
        NotificationCenter.default.post(name: Settings.didChange, object: self)
    }

    var mode: ScopeMode {
        get { ScopeMode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .peaking }
        set { defaults.set(newValue.rawValue, forKey: "mode"); notify() }
    }

    var selectedSource: SourceSelection {
        get {
            if let s = defaults.string(forKey: "selectedSource"),
               let decoded = SourceSelection.decode(s) {
                return decoded
            }
            return .deckLink(deviceIdx: 0)
        }
        set { defaults.set(newValue.encode(), forKey: "selectedSource"); notify() }
    }

    var barsResolution: ColorBarsResolution {
        get { ColorBarsResolution(rawValue: defaults.string(forKey: "barsResolution") ?? "") ?? .hd1080 }
        set { defaults.set(newValue.rawValue, forKey: "barsResolution"); notify() }
    }

    var syphonServerUUID: String {
        get { defaults.string(forKey: "syphonServerUUID") ?? "" }
        set { defaults.set(newValue, forKey: "syphonServerUUID"); notify() }
    }

    var inputDeviceIdx: Int {
        get { defaults.integer(forKey: "inputDeviceIdx") }
        set { defaults.set(newValue, forKey: "inputDeviceIdx"); notify() }
    }
    var inputConnectionIdx: Int {
        get { defaults.integer(forKey: "inputConnectionIdx") }
        set { defaults.set(newValue, forKey: "inputConnectionIdx"); notify() }
    }
    var outputDeviceIdx: Int {
        get { defaults.integer(forKey: "outputDeviceIdx") }
        set { defaults.set(newValue, forKey: "outputDeviceIdx"); notify() }
    }
    var outputConnectionIdx: Int {
        get { defaults.integer(forKey: "outputConnectionIdx") }
        set { defaults.set(newValue, forKey: "outputConnectionIdx"); notify() }
    }

    var peakingColor: NSColor {
        get { NSColor(hex: defaults.string(forKey: "peakingColorHex") ?? "#ff0000") }
        set { defaults.set(newValue.hexString, forKey: "peakingColorHex"); notify() }
    }
    /// Peaking sensitivity in the range [0.0, 1.0]. 0 = peaking fully off.
    /// Migration note: previous builds stored this in [0, 1000]; any value > 1
    /// found in UserDefaults is auto-scaled down.
    var peakingSensitivity: Double {
        get {
            let raw = defaults.object(forKey: "peakingSensitivity") as? Double
                ?? Double(defaults.integer(forKey: "peakingSensitivity"))
            var v = raw
            if v > 1 { v /= 1000.0 }  // old-format migration
            return max(0, min(1, v))
        }
        set { defaults.set(max(0, min(1, newValue)), forKey: "peakingSensitivity"); notify() }
    }
    var peakingBlackWhite: Bool {
        get { defaults.bool(forKey: "peakingBlackWhite") }
        set { defaults.set(newValue, forKey: "peakingBlackWhite"); notify() }
    }
    var peakingBgBrightness: Double {
        get { max(0, min(1, defaults.double(forKey: "peakingBgBrightness"))) }
        set { defaults.set(max(0, min(1, newValue)), forKey: "peakingBgBrightness"); notify() }
    }

    var zebraThreshold: Int {
        get { max(-20, min(120, defaults.integer(forKey: "zebraThreshold"))) }
        set { defaults.set(max(-20, min(120, newValue)), forKey: "zebraThreshold"); notify() }
    }
    var zebraBlackWhite: Bool {
        get { defaults.bool(forKey: "zebraBlackWhite") }
        set { defaults.set(newValue, forKey: "zebraBlackWhite"); notify() }
    }
    var zebraBgBrightness: Double {
        get { max(0, min(1, defaults.double(forKey: "zebraBgBrightness"))) }
        set { defaults.set(max(0, min(1, newValue)), forKey: "zebraBgBrightness"); notify() }
    }

    var falseColorBins: [NSColor] {
        get {
            let hexes = (defaults.array(forKey: "falseColorBins") as? [String]) ?? Settings.defaultFalseColor
            let sanitized = (hexes.count == 13 ? hexes : Settings.defaultFalseColor)
            return sanitized.map(NSColor.init(hex:))
        }
        set {
            let hexes = newValue.prefix(13).map { $0.hexString }
            defaults.set(Array(hexes), forKey: "falseColorBins")
            notify()
        }
    }
    func setFalseColorBin(_ index: Int, _ color: NSColor) {
        guard index >= 0, index < 13 else { return }
        var bins = falseColorBins
        bins[index] = color
        falseColorBins = bins
    }

    var outputEnabled: Bool {
        get { defaults.bool(forKey: "outputEnabled") }
        set { defaults.set(newValue, forKey: "outputEnabled"); notify() }
    }
}

extension NSColor {
    convenience init(hex: String) {
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let n = UInt32(s, radix: 16) else {
            self.init(red: 1, green: 0, blue: 0, alpha: 1); return
        }
        let r = CGFloat((n >> 16) & 0xff) / 255
        let g = CGFloat((n >> 8) & 0xff) / 255
        let b = CGFloat(n & 0xff) / 255
        self.init(srgbRed: r, green: g, blue: b, alpha: 1)
    }
    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        let r = Int(round(c.redComponent * 255))
        let g = Int(round(c.greenComponent * 255))
        let b = Int(round(c.blueComponent * 255))
        return String(format: "#%02x%02x%02x", r, g, b)
    }
    var rgbFloats: SIMD3<Float> {
        let c = usingColorSpace(.sRGB) ?? self
        return SIMD3<Float>(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
    }
}
