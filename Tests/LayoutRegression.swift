import AppKit
import MetalKit

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

private func descendants<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
    view.subviews.flatMap { child in
        (child as? T).map { [$0] } ?? []
    } + view.subviews.flatMap { descendants($0, of: type) }
}

@main
struct LayoutRegression {
    static func main() {
        _ = NSApplication.shared
        verifyPreviewScaling()
        // Keep the test's settings separate from the installed application's defaults.
        let defaults = UserDefaults.standard
        let saved = defaults.persistentDomain(forName: ProcessInfo.processInfo.processName)
        defer {
            if let saved { defaults.setPersistentDomain(saved, forName: ProcessInfo.processInfo.processName) }
            else { defaults.removePersistentDomain(forName: ProcessInfo.processInfo.processName) }
        }

        for startingMode in ScopeMode.allCases {
            Settings.shared.mode = startingMode
            let controller = ScopeViewController()
            // Exercise the production view hierarchy without starting capture/output.
            controller.loadView()
            let window = AppDelegate.makeWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            require(window.contentAspectRatio == .zero && window.aspectRatio == .zero,
                    "Window must allow independent width and height resizing")
            let root = controller.view
            let controls = descendants(root, of: ControlsContainer.self).first!
            let topBar = descendants(root, of: TopBarView.self).first!
            let modes = descendants(root, of: ModeCardStack.self).first!
            let preview = descendants(root, of: MTKView.self).first!
            let previewContainer = preview.superview!
            let background = NSColor(cgColor: root.layer!.backgroundColor!)!.usingColorSpace(.sRGB)!
            require(abs(preview.clearColor.red - background.redComponent) < 0.0001 &&
                    abs(preview.clearColor.green - background.greenComponent) < 0.0001 &&
                    abs(preview.clearColor.blue - background.blueComponent) < 0.0001,
                    "Unused preview space must match the app background")

            func verifyHit(_ control: NSView) {
                control.scrollToVisible(control.bounds)
                root.layoutSubtreeIfNeeded()
                let rect = control.convert(control.bounds, to: root)
                let hit = root.hitTest(NSPoint(x: rect.midX, y: rect.midY))
                require(hit === control || hit?.isDescendant(of: control) == true,
                        "\(type(of: control)) doesn't receive clicks in \(Settings.shared.mode): rect=\(rect), hit=\(String(describing: hit))")
            }

            func verifyPanel(_ mode: ScopeMode) {
                root.layoutSubtreeIfNeeded()
                let panels = descendants(controls, of: NSView.self).filter {
                    $0 is PeakingControlsView || $0 is ZebraControlsView || $0 is FalseColorControlsView
                }
                require(panels.count == 1, "Expected exactly one attached panel")
                let panel = panels[0]
                let parent = panel.superview
                require(panel.frame.height > 0, "Panel collapsed to zero height")
                let sliders = descendants(panel, of: NSSlider.self)
                let swatches = descendants(panel, of: ColorSwatch.self)
                let buttons = descendants(panel, of: NSButton.self)
                for control in sliders as [NSView] + swatches as [NSView] + buttons as [NSView] {
                    verifyHit(control)
                }
                if let peaking = panel as? PeakingControlsView {
                    peaking.sensitivitySlider.doubleValue = 0.617
                    require(peaking.sensitivitySlider.sendAction(peaking.sensitivitySlider.action, to: peaking.sensitivitySlider.target), "Sensitivity action failed")
                    require(abs(Settings.shared.peakingSensitivity - 0.617) < 0.001 && peaking.sensitivityField.stringValue == "0.617", "Sensitivity didn't update")
                    peaking.blackWhiteCheckbox.performClick(nil)
                    require((peaking.blackWhiteCheckbox.state == .on) == Settings.shared.peakingBlackWhite, "Checkbox didn't update")
                    peaking.bgSlider.integerValue = 43
                    peaking.bgSlider.sendAction(peaking.bgSlider.action, to: peaking.bgSlider.target)
                    require(abs(Settings.shared.peakingBgBrightness - 0.43) < 0.001, "Peaking brightness didn't update")
                }
                if let zebra = panel as? ZebraControlsView {
                    zebra.thresholdSlider.integerValue = 82
                    zebra.thresholdSlider.sendAction(zebra.thresholdSlider.action, to: zebra.thresholdSlider.target)
                    require(Settings.shared.zebraThreshold == 82 && zebra.thresholdValue.stringValue == "82 IRE", "Zebra threshold didn't update")
                    zebra.bgSlider.integerValue = 56
                    zebra.bgSlider.sendAction(zebra.bgSlider.action, to: zebra.bgSlider.target)
                    require(abs(Settings.shared.zebraBgBrightness - 0.56) < 0.001, "Zebra brightness didn't update")
                }
                require(panel.superview === parent && panel.isDescendant(of: controls), "Settings edit detached active panel")
                for swatch in swatches {
                    swatch.onChange?(.green)
                }
                if mode == .peaking { require(Settings.shared.peakingColor.hexString == "#00ff00", "Peaking color didn't update") }
                if mode == .falseColor { require(Settings.shared.falseColorBins.allSatisfy { $0.hexString == "#00ff00" }, "False color bins didn't update") }
            }

            root.layoutSubtreeIfNeeded()
            verifyPanel(startingMode)
            for size in [NSSize(width: 1400, height: 942), NSSize(width: 1600, height: 450),
                         NSSize(width: 800, height: 900), NSSize(width: 600, height: 450)] {
                let requestedFrame = NSRect(origin: NSPoint(x: 100, y: 100), size: size)
                window.setFrame(requestedFrame, display: false)
                for _ in 0..<3 { root.layoutSubtreeIfNeeded() }
                require(window.frame.origin == requestedFrame.origin, "Window jumped during layout")
                require(abs(window.frame.width - size.width) < 1 && abs(window.frame.height - size.height) < 1,
                        "Window refused size \(size): \(window.frame)")
                require(abs(root.frame.width - size.width) < 1, "Root didn't resize with window")
                topBar.setStatus(String(repeating: "Long device status ", count: 20))
                topBar.sourcePopup.addItem(withTitle: String(repeating: "Long device name ", count: 10))
                topBar.outputDevicePopup.addItem(withTitle: String(repeating: "Long device name ", count: 10))
                for showLogs in [false, true] {
                    // Toggle through the production action connected by viewDidLoad.
                    topBar.logsToggleButton.state = showLogs ? .on : .off
                    controller.perform(NSSelectorFromString("onToggleLogs"))
                    root.layoutSubtreeIfNeeded()
                    require(preview.frame == previewContainer.bounds, "Preview drawable didn't follow the available space")
                    for popup in [topBar.sourcePopup, topBar.inputPortPopup, topBar.outputDevicePopup, topBar.outputPortPopup] {
                        verifyHit(popup)
                    }
                    require(controls.frame.height >= 64, "Controls lost their viewport")
                    for _ in 0..<3 {
                        for mode in ScopeMode.allCases {
                            let card = modes.columns.first { $0.mode == mode }!.iconButton
                            verifyHit(card)
                            card.sendAction(card.action, to: card.target)
                            verifyPanel(mode)
                        }
                    }
                }
            }
            print("PASS: startup in \(startingMode.rawValue), tab switches, control actions/hit testing, scrolling, and 600×450 resizing with logs")
        }
    }

    private static func verifyPreviewScaling() {
        for source in [CGSize(width: 1920, height: 1080), CGSize(width: 1440, height: 1080),
                       CGSize(width: 1080, height: 1920), CGSize(width: 1000, height: 1000)] {
            for drawable in [CGSize(width: 1000, height: 1000), CGSize(width: 1600, height: 200),
                             CGSize(width: 200, height: 1200), CGSize(width: 2048, height: 1152)] {
                let viewport = MetalRenderer.previewViewport(sourceSize: source, drawableSize: drawable)
                let epsilon = 0.0001
                require(abs(viewport.width / viewport.height - source.width / source.height) < epsilon,
                        "Preview stretched the source")
                require(viewport.originX >= -epsilon && viewport.originY >= -epsilon &&
                        viewport.originX + viewport.width <= drawable.width + epsilon &&
                        viewport.originY + viewport.height <= drawable.height + epsilon,
                        "Preview cropped the input")
                require(abs(viewport.width - drawable.width) < epsilon || abs(viewport.height - drawable.height) < epsilon,
                        "Preview didn't fill the limiting dimension")
                require(abs(viewport.originX * 2 + viewport.width - drawable.width) < epsilon &&
                        abs(viewport.originY * 2 + viewport.height - drawable.height) < epsilon,
                        "Preview isn't centered")
            }
        }
        print("PASS: uncropped, centered input aspect ratio at wide, tall, square, and Retina drawable sizes")
    }
}
