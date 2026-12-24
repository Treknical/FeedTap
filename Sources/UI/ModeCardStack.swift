import AppKit

/// Just the clickable icon square. Label lives outside, in ModeTabColumn.
final class ModeIconButton: NSControl {
    let mode: ScopeMode
    private let iconView = NSImageView()
    private(set) var isSelected: Bool = false { didSet { applyColors() } }

    init(mode: ScopeMode) {
        self.mode = mode
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1

        iconView.image = ModeIconButton.iconImage(for: mode)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),
            widthAnchor.constraint(equalToConstant: 30),
            heightAnchor.constraint(equalToConstant: 30)
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        var inside = true
        let mask: NSEvent.EventTypeMask = [.leftMouseUp, .leftMouseDragged]
        while let e = window?.nextEvent(matching: mask, until: .distantFuture,
                                        inMode: .eventTracking, dequeue: true) {
            inside = bounds.contains(convert(e.locationInWindow, from: nil))
            if e.type == .leftMouseUp { break }
        }
        if inside, let action, let target {
            NSApp.sendAction(action, to: target, from: self)
        }
    }

    func setSelected(_ selected: Bool) { isSelected = selected }

    private func applyColors() {
        if isSelected {
            layer?.backgroundColor = NSColor(white: 0.14, alpha: 1).cgColor
            layer?.borderColor = NSColor.white.cgColor
            iconView.contentTintColor = .white
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderColor = NSColor.clear.cgColor
            iconView.contentTintColor = NSColor(white: 0.60, alpha: 1)
        }
    }

    private static func iconImage(for mode: ScopeMode) -> NSImage? {
        let name: String
        let sfFallback: String
        switch mode {
        case .peaking:    name = "focus";      sfFallback = "camera.viewfinder"
        case .zebra:      name = "zebra";      sfFallback = "square.stack.3d.down.right"
        case .falseColor: name = "falsecolor"; sfFallback = "paintpalette"
        }
        if let url = Bundle.main.url(forResource: name, withExtension: "svg", subdirectory: "Icons"),
           let img = NSImage(contentsOf: url) {
            img.isTemplate = true
            return img
        }
        return NSImage(systemSymbolName: sfFallback, accessibilityDescription: name)
    }
}

/// Vertical pairing: icon button on top, text label underneath (not clickable).
final class ModeTabColumn: NSView {
    let mode: ScopeMode
    let iconButton: ModeIconButton
    let label: NSTextField

    init(mode: ScopeMode) {
        self.mode = mode
        self.iconButton = ModeIconButton(mode: mode)
        self.label = NSTextField(labelWithString: mode.compactTitle)
        super.init(frame: .zero)

        label.font = NSFont.systemFont(ofSize: 9, weight: .semibold)
        label.textColor = NSColor(white: 0.60, alpha: 1)
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)

        iconButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconButton)
        addSubview(label)
        NSLayoutConstraint.activate([
            iconButton.topAnchor.constraint(equalTo: topAnchor),
            iconButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.topAnchor.constraint(equalTo: iconButton.bottomAnchor, constant: 2),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
            // Width must accommodate "FALSE COLOR" on a single line.
            widthAnchor.constraint(equalToConstant: 80),
            heightAnchor.constraint(equalToConstant: 46)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func setSelected(_ s: Bool) {
        iconButton.setSelected(s)
        label.textColor = s ? .white : NSColor(white: 0.60, alpha: 1)
    }
}

final class ModeCardStack: NSView {
    var onSelect: ((ScopeMode) -> Void)?
    private(set) var columns: [ModeTabColumn] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
        for mode in ScopeMode.allCases {
            let col = ModeTabColumn(mode: mode)
            col.iconButton.target = self
            col.iconButton.action = #selector(tabClicked(_:))
            columns.append(col)
            stack.addArrangedSubview(col)
        }
        refreshSelection()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func tabClicked(_ sender: ModeIconButton) {
        Settings.shared.mode = sender.mode
        refreshSelection()
        onSelect?(sender.mode)
    }

    func refreshSelection() {
        let current = Settings.shared.mode
        for col in columns { col.setSelected(col.mode == current) }
    }
}

// Older name kept for callers that reference ModeCardButton.
typealias ModeCardButton = ModeIconButton

private extension ScopeMode {
    /// Single-line uppercase labels.
    var compactTitle: String {
        switch self {
        case .peaking:    return "PEAKING"
        case .zebra:      return "ZEBRA"
        case .falseColor: return "FALSE COLOR"
        }
    }
}
