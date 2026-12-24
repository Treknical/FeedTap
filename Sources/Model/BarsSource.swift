import Foundation

/// Color-bars standards the generator knows how to produce. The resolution
/// chosen drives which one applies, following broadcast practice.
enum SMPTEBarsStandard {
    /// HD / SD BT.709 (SMPTE RP 219-1). Applies to 720p, 1080i, 1080p.
    case rp219_bt709
    /// UHD BT.2020 narrow-range per ITU-R BT.2111. Applies to 2160p+. Same
    /// bar colours, but YUV coefficients are BT.2020's (0.2627, 0.6780, 0.0593)
    /// so the Y' values differ from BT.709.
    case bt2111_bt2020

    /// (Kr, Kg, Kb) for the colourspace. Used in Y' = Kr·R' + Kg·G' + Kb·B'.
    var coefficients: (kr: Double, kg: Double, kb: Double) {
        switch self {
        case .rp219_bt709:   return (0.2126, 0.7152, 0.0722)
        case .bt2111_bt2020: return (0.2627, 0.6780, 0.0593)
        }
    }

    var name: String {
        switch self {
        case .rp219_bt709:   return "SMPTE RP 219 / BT.709"
        case .bt2111_bt2020: return "BT.2111 / BT.2020"
        }
    }
}

/// Supported color-bar resolutions. Each one picks the correct standard.
enum ColorBarsResolution: String, CaseIterable {
    case hd720   = "1280x720"
    case hd1080  = "1920x1080"
    case uhd4k   = "3840x2160"

    var size: (width: Int, height: Int) {
        switch self {
        case .hd720:  return (1280, 720)
        case .hd1080: return (1920, 1080)
        case .uhd4k:  return (3840, 2160)
        }
    }

    var standard: SMPTEBarsStandard {
        switch self {
        case .hd720, .hd1080: return .rp219_bt709
        case .uhd4k:          return .bt2111_bt2020
        }
    }

    var displayLabel: String { rawValue }
}

/// What BarsSource should emit.
enum GeneratedPattern: Equatable, Hashable {
    case bars(ColorBarsResolution)
    case black(ire: Double)   // 0.0 or 7.5 typically

    var size: (width: Int, height: Int) {
        switch self {
        case .bars(let r): return r.size
        case .black:       return (1920, 1080)
        }
    }

    var standard: SMPTEBarsStandard {
        switch self {
        case .bars(let r): return r.standard
        case .black:       return .rp219_bt709
        }
    }
}

/// Produces one row of 75% SMPTE colour bars encoded as UYVY (8-bit,
/// limited range per ITU-R BT.601/709/2020). Packed row = width*2 bytes.
///
/// 75% bars: gray, yellow, cyan, green, magenta, red, blue — each 1/7 width.
/// Chroma for each 2-pixel UYVY macroblock is the average of the two pixels'
/// Cb/Cr, which only matters at the vertical bar boundary (where it
/// correctly ramps between neighbouring bars' chroma values).
/// Fill a UYVY frame with a single luma value (IRE in percent, 0..100).
/// Chroma is neutral (128 both channels).
enum SolidGenerator {
    static func generate(ire: Double, width: Int, height: Int) -> Data {
        precondition((width % 2) == 0, "UYVY requires even width")
        // Y' = 16 + 219 * (ire / 100).  IRE 0 -> Y=16 (reference black),
        // IRE 7.5 -> Y=32.4, IRE 100 -> Y=235.
        let y = UInt8(clamping: Int((16.0 + 219.0 * (ire / 100.0)).rounded()))
        let rowBytes = width * 2
        var row = [UInt8](repeating: 0, count: rowBytes)
        for x in stride(from: 0, to: width, by: 2) {
            let off = x * 2
            row[off + 0] = 128  // U (Cb)
            row[off + 1] = y    // Y0
            row[off + 2] = 128  // V (Cr)
            row[off + 3] = y    // Y1
        }
        var out = Data(count: rowBytes * height)
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            row.withUnsafeBufferPointer { src in
                guard let s = src.baseAddress else { return }
                for y in 0..<height { memcpy(base.advanced(by: y * rowBytes), s, rowBytes) }
            }
        }
        return out
    }
}

enum SMPTEBarsGenerator {
    static func generate75PercentBars(width: Int, height: Int,
                                      standard: SMPTEBarsStandard) -> Data
    {
        precondition(width > 0 && height > 0 && (width % 2) == 0,
                     "UYVY requires an even-pixel width")
        let (kr, _, kb) = standard.coefficients
        // R'G'B' values for the 7 bars (75% SMPTE), in [0, 1].
        let rgbBars: [(Double, Double, Double)] = [
            (0.75, 0.75, 0.75),  // gray / 75% white
            (0.75, 0.75, 0.00),  // yellow
            (0.00, 0.75, 0.75),  // cyan
            (0.00, 0.75, 0.00),  // green
            (0.75, 0.00, 0.75),  // magenta
            (0.75, 0.00, 0.00),  // red
            (0.00, 0.00, 0.75)   // blue
        ]
        // Convert each bar to limited-range 8-bit Y'CbCr. Y' scaled to
        // [16, 235]; Cb, Cr scaled to [16, 240] with 128 as neutral.
        let yuvBars: [(UInt8, UInt8, UInt8)] = rgbBars.map { (r, g, b) in
            let (kr, kg, kb) = standard.coefficients
            let y = kr * r + kg * g + kb * b
            let pb = (b - y) / (2.0 * (1.0 - kb))
            let pr = (r - y) / (2.0 * (1.0 - kr))
            let yByte  = UInt8(clamping: Int((16.0 + 219.0 * y).rounded()))
            let cbByte = UInt8(clamping: Int((128.0 + 224.0 * pb).rounded()))
            let crByte = UInt8(clamping: Int((128.0 + 224.0 * pr).rounded()))
            return (yByte, cbByte, crByte)
        }
        _ = kr; _ = kb  // silence unused-destructure warning

        // Build a single UYVY row, then memcpy it for every row (bars are
        // vertical so every scan line is identical).
        let rowBytes = width * 2
        var row = [UInt8](repeating: 0, count: rowBytes)
        for xp in stride(from: 0, to: width, by: 2) {
            let barIdx0 = min(xp * 7 / width, 6)
            let barIdx1 = min((xp + 1) * 7 / width, 6)
            let a = yuvBars[barIdx0]
            let b = yuvBars[barIdx1]
            let u = UInt8((Int(a.1) + Int(b.1)) / 2)
            let v = UInt8((Int(a.2) + Int(b.2)) / 2)
            let off = xp * 2
            row[off + 0] = u     // U (Cb)
            row[off + 1] = a.0   // Y0
            row[off + 2] = v     // V (Cr)
            row[off + 3] = b.0   // Y1
        }
        var out = Data(count: rowBytes * height)
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            row.withUnsafeBufferPointer { srcBuf in
                guard let src = srcBuf.baseAddress else { return }
                for y in 0..<height {
                    memcpy(base.advanced(by: y * rowBytes), src, rowBytes)
                }
            }
        }
        return out
    }
}

/// Timer-driven color-bars source. Generates one frame of bars for the
/// chosen resolution at init and ticks it to the delegate at `fps`. The
/// frame is cached; only timer wakeups do work.
final class BarsSource {
    private(set) var width: Int = 0
    private(set) var height: Int = 0
    private(set) var stride: Int = 0
    private var frame: Data = Data()
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "dev.iantech.feedtap.bars")

    /// Invoked on an internal serial queue — same contract as the DLBridge
    /// capture callback. Caller must not retain the buffer past return.
    var onFrame: ((UnsafeRawPointer, Int /*byteCount*/, Int /*w*/, Int /*h*/, Int /*stride*/) -> Void)?

    func start(pattern: GeneratedPattern, fps: Double = 60.0) {
        stop()
        let (w, h) = pattern.size
        width = w; height = h; stride = w * 2
        switch pattern {
        case .bars(let res):
            frame = SMPTEBarsGenerator.generate75PercentBars(
                width: w, height: h, standard: res.standard)
            DLDiagnosticLog("BarsSource.start bars \(w)x\(h) @ \(fps), std=\(res.standard.name)")
        case .black(let ire):
            frame = SolidGenerator.generate(ire: ire, width: w, height: h)
            DLDiagnosticLog("BarsSource.start black \(w)x\(h) @ \(ire) IRE")
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        let interval = DispatchTimeInterval.microseconds(Int(1_000_000.0 / fps))
        t.schedule(deadline: .now(), repeating: interval)
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        guard !frame.isEmpty, let cb = onFrame else { return }
        let w = width, h = height, s = stride
        frame.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            cb(base, raw.count, w, h, s)
        }
    }
}
