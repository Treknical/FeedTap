import AppKit

/// Plain NSView color swatch that opens NSColorPanel on click.
/// Avoids NSColorWell entirely — its internal composite subviews (especially
/// with the modern `.minimal` / `.expanded` styles) swallow mouseDown before
/// a subclass's override can run.
final class ColorSwatch: NSView {
    var color: NSColor {
        didSet { needsDisplay = true }
    }
    var onChange: ((NSColor) -> Void)?

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        NotificationCenter.default.post(name: NSNotification.Name("DLDiagnosticNotification"),
                                        object: nil,
                                        userInfo: ["msg": "ColorSwatch.mouseDown on \(Unmanaged.passUnretained(self).toOpaque())"])
        let panel = NSColorPanel.shared
        panel.setTarget(self)
        panel.setAction(#selector(pickerChanged(_:)))
        panel.color = self.color
        panel.isContinuous = true
        panel.showsAlpha = false
        panel.makeKeyAndOrderFront(self)
    }

    @objc private func pickerChanged(_ panel: NSColorPanel) {
        self.color = panel.color
        onChange?(panel.color)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4)
        color.setFill()
        path.fill()
        NSColor(white: 0.35, alpha: 1).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// Keeps the active panel at its content height, with scrolling in short windows.
final class ControlsContainer: NSView {
    private let scrollView = NSScrollView()
    private let documentView = FlippedControlsView()
    private let peakingPanel = PeakingControlsView()
    private let zebraPanel = ZebraControlsView()
    private let falseColorPanel = FalseColorControlsView()
    private var currentPanel: NSView?
    private var settingsObserver: NSObjectProtocol?

    private final class FlippedControlsView: NSView {
        override var isFlipped: Bool { true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor(white: 0.09, alpha: 1).cgColor
        layer?.borderColor = NSColor(white: 0.18, alpha: 1).cgColor
        layer?.borderWidth = 1

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
        ])

        showPanel(for: Settings.shared.mode)
        settingsObserver = NotificationCenter.default.addObserver(forName: Settings.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.showPanel(for: Settings.shared.mode)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
    }

    func showPanel(for mode: ScopeMode) {
        let target: NSView
        switch mode {
        case .peaking:    target = peakingPanel
        case .zebra:      target = zebraPanel
        case .falseColor: target = falseColorPanel
        }
        // Slider/color edits also notify; keep the active control attached mid-drag.
        if currentPanel === target { return }
        currentPanel?.removeFromSuperview()
        target.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(target)
        NSLayoutConstraint.activate([
            target.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 16),
            target.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -16),
            target.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 16),
            target.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -16)
        ])
        currentPanel = target
        documentView.layoutSubtreeIfNeeded()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        DLDiagnosticLog("showPanel(\(mode.rawValue))")
    }
}

// MARK: - Shared row builders

private func headerLabel(_ text: String) -> NSTextField {
    let t = NSTextField(labelWithString: text.uppercased())
    t.font = NSFont.systemFont(ofSize: 13, weight: .bold)
    t.textColor = NSColor(srgbRed: 1.0, green: 0.42, blue: 0.21, alpha: 1)
    return t
}

private func rowLabel(_ text: String) -> NSTextField {
    let t = NSTextField(labelWithString: text)
    t.font = NSFont.systemFont(ofSize: 11)
    t.textColor = NSColor(white: 0.65, alpha: 1)
    return t
}

private func valueLabel(_ text: String) -> NSTextField {
    let t = NSTextField(labelWithString: text)
    t.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    t.textColor = .labelColor
    return t
}

// MARK: - Focus Peaking

final class PeakingControlsView: NSView {
    let colorWell = ColorSwatch(color: Settings.shared.peakingColor)
    let sensitivitySlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    let sensitivityField = NSTextField()
    let blackWhiteCheckbox = NSButton(checkboxWithTitle: "Black & white feed", target: nil, action: nil)
    let bgSlider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    let bgValue = valueLabel("100%")

    init() {
        super.init(frame: .zero)

        colorWell.onChange = { Settings.shared.peakingColor = $0 }

        sensitivitySlider.target = self; sensitivitySlider.action = #selector(onSensitivitySlider)
        sensitivitySlider.doubleValue = Settings.shared.peakingSensitivity

        sensitivityField.target = self
        sensitivityField.action = #selector(onSensitivityField)
        sensitivityField.isEditable = true
        sensitivityField.isSelectable = true
        sensitivityField.isBordered = true
        sensitivityField.bezelStyle = .roundedBezel
        sensitivityField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        sensitivityField.alignment = .right
        sensitivityField.placeholderString = "0.000"
        sensitivityField.toolTip = "0 = off · max 1.000 · decimals OK (e.g. 0.350)"
        sensitivityField.stringValue = PeakingControlsView.formatSensitivity(Settings.shared.peakingSensitivity)

        blackWhiteCheckbox.target = self; blackWhiteCheckbox.action = #selector(onBlackWhite)
        blackWhiteCheckbox.state = Settings.shared.peakingBlackWhite ? .on : .off

        bgSlider.target = self; bgSlider.action = #selector(onBg)
        bgSlider.integerValue = Int(Settings.shared.peakingBgBrightness * 100)
        bgValue.stringValue = "\(Int(Settings.shared.peakingBgBrightness * 100))%"

        let colorRow = row(label: "Peak color", control: colorWell, trailingValue: nil)
        let sensRow  = row(label: "Sensitivity", control: sensitivitySlider, trailingValue: sensitivityField)
        let bwRow    = row(label: "", control: blackWhiteCheckbox, trailingValue: nil)
        let bgRow    = row(label: "Background brightness", control: bgSlider, trailingValue: bgValue)

        let stack = NSStackView(views: [headerLabel("Focus Peaking"), colorRow, sensRow, bwRow, bgRow])
        stack.orientation = .vertical
        stack.alignment = .leading  // vertical stack's cross-axis — children have their own width
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            colorRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sensRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bwRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bgRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            colorWell.heightAnchor.constraint(equalToConstant: 28),
            colorWell.widthAnchor.constraint(equalToConstant: 80),
            sensitivityField.widthAnchor.constraint(equalToConstant: 62)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Row layout:  [label  …  trailing value / input]  on top
    ///              [        control (slider)         ]  below, full width
    /// Sliders always stretch edge-to-edge of the container.
    private func row(label: String, control: NSView, trailingValue: NSView?) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        let header = NSStackView()
        header.orientation = .horizontal
        header.distribution = .fill
        header.spacing = 8
        if !label.isEmpty { header.addArrangedSubview(rowLabel(label)) }
        let spacer = NSView(); spacer.translatesAutoresizingMaskIntoConstraints = false
        header.addArrangedSubview(spacer)
        if let tv = trailingValue { header.addArrangedSubview(tv) }
        header.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(header)
        container.addSubview(control)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            header.topAnchor.constraint(equalTo: container.topAnchor),
            control.topAnchor.constraint(equalTo: (label.isEmpty && trailingValue == nil) ? container.topAnchor : header.bottomAnchor, constant: (label.isEmpty && trailingValue == nil) ? 0 : 4),
            control.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            control.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            control.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    private static func formatSensitivity(_ v: Double) -> String {
        return String(format: "%.3f", v)
    }

    @objc private func onSensitivitySlider() {
        let v = sensitivitySlider.doubleValue
        Settings.shared.peakingSensitivity = v
        sensitivityField.stringValue = PeakingControlsView.formatSensitivity(v)
    }
    @objc private func onSensitivityField() {
        let raw = sensitivityField.stringValue.trimmingCharacters(in: .whitespaces)
        if let parsed = Double(raw) {
            let clamped = max(0, min(1, parsed))
            Settings.shared.peakingSensitivity = clamped
            sensitivitySlider.doubleValue = clamped
            sensitivityField.stringValue = PeakingControlsView.formatSensitivity(clamped)
        } else {
            sensitivityField.stringValue = PeakingControlsView.formatSensitivity(Settings.shared.peakingSensitivity)
        }
    }
    @objc private func onBlackWhite() {
        Settings.shared.peakingBlackWhite = (blackWhiteCheckbox.state == .on)
    }
    @objc private func onBg() {
        let v = bgSlider.integerValue
        Settings.shared.peakingBgBrightness = Double(v) / 100.0
        bgValue.stringValue = "\(v)%"
    }
}

// MARK: - Zebra

final class ZebraControlsView: NSView {
    let thresholdSlider = NSSlider(value: 0, minValue: -20, maxValue: 120, target: nil, action: nil)
    let thresholdValue = valueLabel("0 IRE")
    let bgSlider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    let bgValue = valueLabel("100%")
    let blackWhiteCheckbox = NSButton(checkboxWithTitle: "Black & white feed", target: nil, action: nil)

    init() {
        super.init(frame: .zero)

        thresholdSlider.target = self; thresholdSlider.action = #selector(onThreshold)
        thresholdSlider.integerValue = Settings.shared.zebraThreshold
        thresholdValue.stringValue = "\(Settings.shared.zebraThreshold) IRE"

        bgSlider.target = self; bgSlider.action = #selector(onBg)
        bgSlider.integerValue = Int(Settings.shared.zebraBgBrightness * 100)
        bgValue.stringValue = "\(Int(Settings.shared.zebraBgBrightness * 100))%"

        blackWhiteCheckbox.target = self; blackWhiteCheckbox.action = #selector(onBlackWhite)
        blackWhiteCheckbox.state = Settings.shared.zebraBlackWhite ? .on : .off

        let threshRow = fullWidthRow("Threshold", thresholdSlider, thresholdValue)
        let bgRow = fullWidthRow("Background brightness", bgSlider, bgValue)
        let hint = NSTextField(wrappingLabelWithString: "Zebra stripes are drawn on pixels at or above the IRE threshold.")
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = NSColor(white: 0.55, alpha: 1)

        let stack = NSStackView(views: [headerLabel("Zebra"), threshRow, bgRow, blackWhiteCheckbox, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            threshRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bgRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hint.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Header line + full-width control below. Slider always stretches
    /// edge-to-edge of the parent.
    private func fullWidthRow(_ label: String, _ control: NSView, _ value: NSTextField) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        let labelLbl = rowLabel(label)
        let spacer = NSView(); spacer.translatesAutoresizingMaskIntoConstraints = false
        let header = NSStackView(views: [labelLbl, spacer, value])
        header.orientation = .horizontal
        header.spacing = 8
        header.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(header)
        container.addSubview(control)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            header.topAnchor.constraint(equalTo: container.topAnchor),
            control.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            control.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            control.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            control.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    @objc private func onThreshold() {
        let v = thresholdSlider.integerValue
        Settings.shared.zebraThreshold = v
        thresholdValue.stringValue = "\(v) IRE"
    }
    @objc private func onBg() {
        let v = bgSlider.integerValue
        Settings.shared.zebraBgBrightness = Double(v) / 100.0
        bgValue.stringValue = "\(v)%"
    }
    @objc private func onBlackWhite() {
        Settings.shared.zebraBlackWhite = (blackWhiteCheckbox.state == .on)
    }
}

// MARK: - False color

final class FalseColorControlsView: NSView {
    private let labels: [String] = [
        "≤ -11 IRE", "-10 to -1",
        "0–9", "10–19", "20–29", "30–39", "40–49",
        "50–59", "60–69", "70–79", "80–89", "90–99",
        "≥ 100 IRE"
    ]
    private var wells: [ColorSwatch] = []

    init() {
        super.init(frame: .zero)

        let header = headerLabel("False Color")
        let hint = NSTextField(wrappingLabelWithString: "Luma binned in 10-IRE groups, including sub-black and super-white. Click a swatch to recolor the bin.")
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = NSColor(white: 0.55, alpha: 1)

        let strip = NSStackView()
        strip.orientation = .vertical
        strip.spacing = 2
        strip.alignment = .leading

        let bins = Settings.shared.falseColorBins
        for i in 0..<13 {
            let rangeLabel = NSTextField(labelWithString: labels[i])
            rangeLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
            rangeLabel.textColor = NSColor(white: 0.6, alpha: 1)
            rangeLabel.translatesAutoresizingMaskIntoConstraints = false
            rangeLabel.widthAnchor.constraint(equalToConstant: 80).isActive = true

            let well = ColorSwatch(color: bins[i])
            let binIdx = i
            well.onChange = { Settings.shared.setFalseColorBin(binIdx, $0) }
            well.translatesAutoresizingMaskIntoConstraints = false
            well.heightAnchor.constraint(equalToConstant: 22).isActive = true
            well.widthAnchor.constraint(equalToConstant: 200).isActive = true
            wells.append(well)

            let row = NSStackView(views: [rangeLabel, well])
            row.orientation = .horizontal
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            strip.addArrangedSubview(row)
        }

        let stack = NSStackView(views: [header, hint, strip])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            hint.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}
