import AppKit

final class TopBarView: NSView {
    let sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let inputPortPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let outputDevicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let outputPortPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let statusLabel = NSTextField(labelWithString: "")  // retained for API compat; not shown
    let logsToggleButton = NSButton(title: "Logs", target: nil, action: nil)
    let modeTabHost = NSStackView()
    let inputInfoButton = InfoButton()
    let outputInfoButton = InfoButton()

    private static let rowHeight: CGFloat = 54

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.09, alpha: 1).cgColor
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: TopBarView.rowHeight).isActive = true

        // Keep the toolbar's natural width from becoming the window's minimum
        // width. On narrow windows its controls remain available by scrolling.
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = content
        addSubview(scroll)
        let preferredWidth = content.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        preferredWidth.priority = .defaultLow
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor),
            content.widthAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.widthAnchor),
            preferredWidth
        ])

        // Section header (tiny, uppercase, muted).
        func header(_ text: String) -> NSTextField {
            let t = NSTextField(labelWithString: text.uppercased())
            t.font = NSFont.systemFont(ofSize: 9, weight: .semibold)
            t.textColor = NSColor(white: 0.45, alpha: 1)
            t.setContentHuggingPriority(.required, for: .horizontal)
            return t
        }

        // Fixed-width popup with a header label stacked above it.
        func popupColumn(_ title: String, _ popup: NSPopUpButton, width: CGFloat) -> NSStackView {
            popup.translatesAutoresizingMaskIntoConstraints = false
            popup.widthAnchor.constraint(equalToConstant: width).isActive = true
            popup.setContentHuggingPriority(.required, for: .horizontal)
            popup.setContentCompressionResistancePriority(.required, for: .horizontal)
            let col = NSStackView(views: [header(title), popup])
            col.orientation = .vertical
            col.alignment = .leading
            col.spacing = 1
            return col
        }

        // ---- Brand ----------------------------------------------------
        let brand = NSTextField(labelWithString: "FEEDTAP")
        brand.font = NSFont.systemFont(ofSize: 13, weight: .heavy)
        brand.textColor = .labelColor
        let copyright = NSTextField(labelWithString: "©IanTech")
        copyright.font = NSFont.systemFont(ofSize: 9)
        copyright.textColor = NSColor(white: 0.55, alpha: 1)
        let brandColumn = NSStackView(views: [brand, copyright])
        brandColumn.orientation = .vertical
        brandColumn.alignment = .leading
        brandColumn.spacing = 1

        // ---- Input group ---------------------------------------------
        let srcCol  = popupColumn("Source", sourcePopup, width: 220)
        let portInCol = popupColumn("Port",   inputPortPopup,  width: 90)
        let inputGroup = NSStackView(views: [brandColumn, srcCol, portInCol, inputInfoButton])
        inputGroup.orientation = .horizontal
        // Bottom-align so the (i) icon lines up with the popup instead of the
        // SOURCE / PORT header text above it.
        inputGroup.alignment = .bottom
        inputGroup.spacing = 10

        // ---- Mode tabs (center) --------------------------------------
        modeTabHost.orientation = .horizontal
        modeTabHost.spacing = 10
        modeTabHost.alignment = .centerY

        // ---- Output group --------------------------------------------
        let outDevCol  = popupColumn("Output", outputDevicePopup, width: 140)
        let outPortCol = popupColumn("Port",   outputPortPopup,   width: 90)

        logsToggleButton.bezelStyle = .texturedRounded
        logsToggleButton.setButtonType(.pushOnPushOff)
        logsToggleButton.state = .off
        logsToggleButton.title = "Logs"

        let outputGroup = NSStackView(views: [outDevCol, outPortCol, outputInfoButton, logsToggleButton])
        outputGroup.orientation = .horizontal
        outputGroup.alignment = .bottom
        outputGroup.spacing = 10

        // Explicit constraints, no outer stack view (so nothing can stretch
        // vertically). Input pinned to leading, output to trailing, modeTabs
        // centered. All vertically centered within the fixed-height row.
        for g in [inputGroup, modeTabHost, outputGroup] {
            g.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(g)
        }
        NSLayoutConstraint.activate([
            inputGroup.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            inputGroup.centerYAnchor.constraint(equalTo: content.centerYAnchor),

            outputGroup.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            outputGroup.centerYAnchor.constraint(equalTo: content.centerYAnchor),

            modeTabHost.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            modeTabHost.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            // Keep the center tabs from colliding with the side groups.
            modeTabHost.leadingAnchor.constraint(greaterThanOrEqualTo: inputGroup.trailingAnchor, constant: 10),
            modeTabHost.trailingAnchor.constraint(lessThanOrEqualTo: outputGroup.leadingAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func setStatus(_ text: String, color: NSColor = NSColor(white: 0.55, alpha: 1)) {
        statusLabel.stringValue = text
        statusLabel.textColor = color
    }

    func setInputInfo(tooltip: String)  { inputInfoButton.popoverText  = tooltip }
    func setOutputInfo(tooltip: String) { outputInfoButton.popoverText = tooltip }
}

/// Circled-"i" icon that opens an NSPopover with its `popoverText` on click.
/// Tooltip still works on hover as a fallback.
final class InfoButton: NSControl {
    var popoverText: String = "" { didSet { toolTip = popoverText } }
    private var popover: NSPopover?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 18).isActive = true
        heightAnchor.constraint(equalToConstant: 18).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(ovalIn: r)
        NSColor(white: 0.30, alpha: 1).setStroke()
        path.lineWidth = 1
        path.stroke()
        let str = "i"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor(white: 0.55, alpha: 1)
        ]
        let size = (str as NSString).size(withAttributes: attrs)
        let origin = NSPoint(x: (bounds.width - size.width) / 2,
                             y: (bounds.height - size.height) / 2 - 1)
        (str as NSString).draw(at: origin, withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        showPopover()
    }

    private func showPopover() {
        guard !popoverText.isEmpty else { return }
        let text = NSTextField(wrappingLabelWithString: popoverText)
        text.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        text.translatesAutoresizingMaskIntoConstraints = false
        text.preferredMaxLayoutWidth = 260

        let vc = NSViewController()
        let host = NSView()
        host.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(text)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: host.topAnchor, constant: 10),
            text.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -10),
            text.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),
            host.widthAnchor.constraint(greaterThanOrEqualToConstant: 220)
        ])
        vc.view = host

        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = vc
        p.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        popover = p
    }
}
