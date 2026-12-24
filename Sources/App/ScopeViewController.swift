import AppKit
import MetalKit
import Syphon

final class ScopeViewController: NSViewController, DLCaptureDelegate {
    private let topBar = TopBarView()
    private let modeStack = ModeCardStack()
    private let metalContainer = NSView()
    private let metalView = MTKView()
    private let controls = ControlsContainer()
    private let logScroll = NSScrollView()
    private let logText = NSTextView()
    private var renderer: MetalRenderer?
    private var logHeightConstraint: NSLayoutConstraint!

    private var devices: [DLDeviceInfo] = []
    private var captureRunning = false
    private var outputRunning = false
    private let barsSource = BarsSource()
    private var syphonSource: SyphonSource?
    private var syphonServers: [[String: Any]] = []
    private var syphonDirObservers: [NSObjectProtocol] = []
    /// Parallel array to the titles in `topBar.sourcePopup` — selection index
    /// is used as a direct index into this.
    private var sourceOptions: [SourceSelection] = []
    private var currentSource: SourceSelection?

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1400, height: 920))
        root.wantsLayer = true
        let background = NSColor(srgbRed: 0.055, green: 0.055, blue: 0.055, alpha: 1)
        root.layer?.backgroundColor = background.cgColor

        topBar.translatesAutoresizingMaskIntoConstraints = false
        modeStack.translatesAutoresizingMaskIntoConstraints = false
        metalView.translatesAutoresizingMaskIntoConstraints = false
        controls.translatesAutoresizingMaskIntoConstraints = false

        metalContainer.translatesAutoresizingMaskIntoConstraints = false
        metalContainer.wantsLayer = true
        metalContainer.layer?.backgroundColor = background.cgColor
        metalContainer.layer?.cornerRadius = 6

        metalView.wantsLayer = true
        metalView.layer?.backgroundColor = background.cgColor
        metalView.clearColor = MTLClearColor(red: Double(background.redComponent),
                                            green: Double(background.greenComponent),
                                            blue: Double(background.blueComponent), alpha: 1)

        logScroll.translatesAutoresizingMaskIntoConstraints = false
        logScroll.hasVerticalScroller = true
        logScroll.borderType = .noBorder
        logScroll.drawsBackground = true
        logScroll.backgroundColor = NSColor(white: 0.03, alpha: 1)
        // NSTextView needs to be configured to grow vertically, track scroll
        // view width, and NOT use autoresizing-mask-into-constraints (the
        // scroll view sets its own frame). Without this, text won't render
        // in the scroll view.
        let initialSize = NSSize(width: 400, height: 140)
        logText.frame = NSRect(origin: .zero, size: initialSize)
        logText.minSize = NSSize(width: 0, height: 0)
        logText.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                 height: CGFloat.greatestFiniteMagnitude)
        logText.isVerticallyResizable = true
        logText.isHorizontallyResizable = false
        logText.autoresizingMask = [.width]
        logText.textContainer?.containerSize = NSSize(width: initialSize.width,
                                                      height: CGFloat.greatestFiniteMagnitude)
        logText.textContainer?.widthTracksTextView = true
        logText.isEditable = false
        logText.isSelectable = true
        logText.drawsBackground = true
        logText.backgroundColor = NSColor(white: 0.03, alpha: 1)
        logText.textColor = NSColor(white: 0.85, alpha: 1)
        logText.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        logText.textContainerInset = NSSize(width: 6, height: 4)
        logScroll.documentView = logText

        root.addSubview(topBar)
        root.addSubview(metalContainer)
        metalContainer.addSubview(metalView)
        root.addSubview(controls)
        root.addSubview(logScroll)

        // Mount the mode tab buttons inside the top bar's dedicated host.
        modeStack.translatesAutoresizingMaskIntoConstraints = false
        topBar.modeTabHost.addArrangedSubview(modeStack)
        modeStack.heightAnchor.constraint(equalToConstant: 46).isActive = true

        // Pin TopBar to its intrinsic content height — otherwise the vertical
        // stack inside it would get stretched, pushing everything else around
        // on window resize.
        topBar.setContentHuggingPriority(.required, for: .vertical)
        topBar.setContentCompressionResistancePriority(.required, for: .vertical)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            metalContainer.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 1),
            metalContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            metalContainer.bottomAnchor.constraint(equalTo: logScroll.topAnchor, constant: -8),
            metalContainer.trailingAnchor.constraint(equalTo: controls.leadingAnchor, constant: -16),
            metalContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 0),

            // The drawable follows the window freely. The renderer fits the
            // input inside it without feeding an aspect constraint into layout.
            metalView.topAnchor.constraint(equalTo: metalContainer.topAnchor),
            metalView.bottomAnchor.constraint(equalTo: metalContainer.bottomAnchor),
            metalView.leadingAnchor.constraint(equalTo: metalContainer.leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: metalContainer.trailingAnchor),

            controls.widthAnchor.constraint(equalToConstant: 340),
            controls.heightAnchor.constraint(greaterThanOrEqualToConstant: 64),
            controls.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 1),
            controls.bottomAnchor.constraint(equalTo: logScroll.topAnchor, constant: -8),
            controls.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            logScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            logScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            logScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            logScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
        ])
        // Logs start hidden; user toggles with the top-bar button.
        logHeightConstraint = logScroll.heightAnchor.constraint(equalToConstant: 0)
        logHeightConstraint.priority = .defaultHigh
        logHeightConstraint.isActive = true
        logScroll.isHidden = true

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        NotificationCenter.default.addObserver(forName: NSNotification.Name("DLDiagnosticNotification"),
                                               object: nil, queue: .main) { [weak self] n in
            guard let self, let msg = n.userInfo?["msg"] as? String else { return }
            self.appendLog(msg)
        }
        appendLog("=== session start — log also at ~/Library/Logs/FeedTap.log ===")

        renderer = MetalRenderer(metalView: metalView)
        if renderer == nil {
            topBar.setStatus("Metal unavailable", color: .systemRed)
            appendLog("ERROR: MetalRenderer initialization failed")
        } else {
            appendLog("MetalRenderer OK")
        }

        renderer?.outputHandler = { [weak self] data, w, h in
            guard let self, self.outputRunning else { return }
            data.withUnsafeBytes { raw in
                DLManager.shared().pushFrameBytes(raw.baseAddress!,
                                                  byteCount: UInt(data.count),
                                                  width: w,
                                                  height: h)
            }
        }

        DLManager.shared().delegate = self

        topBar.sourcePopup.target = self
        topBar.sourcePopup.action = #selector(onSourceChanged)
        topBar.inputPortPopup.target = self
        topBar.inputPortPopup.action = #selector(onInputPortChanged)
        topBar.outputDevicePopup.target = self
        topBar.outputDevicePopup.action = #selector(onOutputDeviceChanged)
        topBar.outputPortPopup.target = self
        topBar.outputPortPopup.action = #selector(onOutputPortChanged)
        topBar.logsToggleButton.target = self
        topBar.logsToggleButton.action = #selector(onToggleLogs)

        if let r = renderer { syphonSource = SyphonSource(device: r.metalDevice) }
        barsSource.onFrame = { [weak self] bytes, byteCount, w, h, stride in
            guard let self else { return }
            self.renderer?.submitUYVYFrame(bytes: bytes, byteCount: byteCount,
                                           width: w, height: h, stride: stride)
        }
        syphonSource?.onTexture = { [weak self] tex in
            guard let self else { return }
            self.renderer?.submitTexture(tex)
        }
        attachSyphonDirectoryObservers()

        refreshDevicesAndOutputs()
        refreshSyphonServerList()
        rebuildSourcePopup()
        activateSource(Settings.shared.selectedSource)

        // Re-enumerate devices every time the user opens the Source OR Output
        // popup. DeckLink and Syphon both have a "just-after-launch" window
        // where the OS hasn't fully announced their sources yet; if the saved
        // selection isn't live yet when we first activate it, the user would
        // otherwise have to pick it manually to retrigger capture / output.
        for menu in [topBar.sourcePopup.menu, topBar.outputDevicePopup.menu].compactMap({ $0 }) {
            NotificationCenter.default.addObserver(
                forName: NSMenu.didBeginTrackingNotification, object: menu, queue: .main
            ) { [weak self] _ in self?.rescanAndMaybeReactivate() }
        }

        // Belt and suspenders: 500 ms and 1.5 s after launch, if the selected
        // source or output hasn't started producing yet, try again.
        for delay in [0.5, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.rescanAndMaybeReactivate()
            }
        }
    }

    /// Re-enumerate devices + Syphon servers, rebuild the source popup, and
    /// re-activate the currently-selected source if it isn't already
    /// producing. Also retry SDI output startup if the output device wasn't
    /// present when we first tried.
    private func rescanAndMaybeReactivate() {
        refreshDevicesAndOutputs()
        syphonServers = SyphonSource.listServers()
        rebuildSourcePopup()
        let current = Settings.shared.selectedSource
        switch current {
        case .deckLink(let idx):
            if idx < devices.count && !captureRunning {
                activateSource(current)
            }
        case .syphon(let uuid):
            if syphonSource?.isRunning != true,
               syphonServers.contains(where: { SyphonSource.uuid($0) == uuid }) {
                activateSource(current)
            }
        case .pattern:
            break
        }
        // Output lives on its own startup path and can fail independently if
        // the output DeckLink wasn't ready at viewDidLoad. If we have an
        // output device picked and we're not currently outputting, start it.
        let outIdx = Settings.shared.outputDeviceIdx
        if !outputRunning, outIdx < devices.count,
           !devices[outIdx].outputConnections.isEmpty {
            startCurrentOutput()
        }
    }

    // MARK: - enumerations

    private func refreshDevicesAndOutputs() {
        devices = DLManager.shared().listDevices()
        topBar.outputDevicePopup.removeAllItems()
        if devices.isEmpty {
            topBar.outputDevicePopup.addItem(withTitle: "(no devices)")
            topBar.outputDevicePopup.isEnabled = false
            populatePorts(forInput: false, deviceIdx: -1, selected: 0)
            return
        }
        topBar.outputDevicePopup.isEnabled = true
        for d in devices { topBar.outputDevicePopup.addItem(withTitle: d.name) }
        let outIdx = clamp(Settings.shared.outputDeviceIdx, 0, devices.count - 1)
        topBar.outputDevicePopup.selectItem(at: outIdx)
        populatePorts(forInput: false, deviceIdx: outIdx, selected: Settings.shared.outputConnectionIdx)
    }

    /// Populate the single Source dropdown with every possible input:
    ///   - each DeckLink/UltraStudio device (by its real display name)
    ///   - each live Syphon server
    ///   - the three color-bar resolutions
    ///   - two black references (0 IRE, 7.5 IRE)
    private func rebuildSourcePopup() {
        sourceOptions.removeAll()
        topBar.sourcePopup.removeAllItems()

        for (i, d) in devices.enumerated() where !d.inputConnections.isEmpty {
            topBar.sourcePopup.addItem(withTitle: d.name)
            sourceOptions.append(.deckLink(deviceIdx: i))
        }
        for s in syphonServers {
            topBar.sourcePopup.addItem(withTitle: "Syphon: \(SyphonSource.describe(s))")
            sourceOptions.append(.syphon(uuid: SyphonSource.uuid(s) ?? ""))
        }
        // Single "Color Bars" entry — resolution follows the current output's
        // native size (default 1920×1080). Switching source to Bars starts
        // generation at that matching resolution, so SDI loopthrough stays
        // 1:1 with no scaling.
        topBar.sourcePopup.addItem(withTitle: "Color Bars")
        sourceOptions.append(.pattern(.bars(barsResolutionFromOutput())))
        for ire in [0.0, 7.5] {
            topBar.sourcePopup.addItem(withTitle: String(format: "Black %g IRE", ire))
            sourceOptions.append(.pattern(.black(ire: ire)))
        }
        if sourceOptions.isEmpty {
            topBar.sourcePopup.addItem(withTitle: "(no sources)")
            topBar.sourcePopup.isEnabled = false
        } else {
            topBar.sourcePopup.isEnabled = true
            // Reselect the current / saved source if it still exists in the list.
            let saved = Settings.shared.selectedSource
            if let idx = sourceOptions.firstIndex(of: saved) {
                topBar.sourcePopup.selectItem(at: idx)
            }
        }
        populateInputPortForSelectedSource()
    }

    /// The input Port popup only applies when the selected source is a
    /// DeckLink device with more than one physical port (SDI vs HDMI, etc.).
    private func populateInputPortForSelectedSource() {
        let selected = sourceOptions.indices.contains(topBar.sourcePopup.indexOfSelectedItem)
            ? sourceOptions[topBar.sourcePopup.indexOfSelectedItem] : .pattern(.bars(.hd1080))
        topBar.inputPortPopup.removeAllItems()
        if case .deckLink(let devIdx) = selected, devIdx < devices.count {
            let ports = devices[devIdx].inputConnections
            if ports.isEmpty {
                topBar.inputPortPopup.addItem(withTitle: "(none)")
                topBar.inputPortPopup.isEnabled = false
            } else {
                for p in ports { topBar.inputPortPopup.addItem(withTitle: p) }
                topBar.inputPortPopup.isEnabled = ports.count > 1
                let idx = clamp(Settings.shared.inputConnectionIdx, 0, ports.count - 1)
                topBar.inputPortPopup.selectItem(at: idx)
            }
        } else {
            topBar.inputPortPopup.addItem(withTitle: "—")
            topBar.inputPortPopup.isEnabled = false
        }
    }

    private func populatePorts(forInput: Bool, deviceIdx: Int, selected: Int) {
        // Only used for output side now.
        let popup = topBar.outputPortPopup
        popup.removeAllItems()
        guard deviceIdx >= 0, deviceIdx < devices.count else {
            popup.addItem(withTitle: "(none)")
            popup.isEnabled = false
            return
        }
        let list = devices[deviceIdx].outputConnections
        if list.isEmpty {
            popup.addItem(withTitle: "(none)")
            popup.isEnabled = false
            return
        }
        popup.isEnabled = list.count > 1
        for name in list { popup.addItem(withTitle: name) }
        popup.selectItem(at: clamp(selected, 0, list.count - 1))
    }

    // MARK: - actions

    @objc private func onSourceChanged() {
        let idx = max(0, topBar.sourcePopup.indexOfSelectedItem)
        guard idx < sourceOptions.count else { return }
        let picked = sourceOptions[idx]
        Settings.shared.selectedSource = picked
        populateInputPortForSelectedSource()
        activateSource(picked)
    }
    @objc private func onInputPortChanged() {
        Settings.shared.inputConnectionIdx = topBar.inputPortPopup.indexOfSelectedItem
        if case .deckLink = Settings.shared.selectedSource { startCurrentCapture() }
    }
    @objc private func onOutputDeviceChanged() {
        Settings.shared.outputDeviceIdx = topBar.outputDevicePopup.indexOfSelectedItem
        Settings.shared.outputConnectionIdx = 0
        populatePorts(forInput: false, deviceIdx: Settings.shared.outputDeviceIdx, selected: 0)
        startCurrentOutput()
    }
    @objc private func onOutputPortChanged() {
        Settings.shared.outputConnectionIdx = topBar.outputPortPopup.indexOfSelectedItem
        startCurrentOutput()
    }
    @objc private func onToggleLogs() {
        let visible = topBar.logsToggleButton.state == .on
        logScroll.isHidden = !visible
        logHeightConstraint.constant = visible ? 140 : 0
    }

    // MARK: - source switching

    private func activateSource(_ source: SourceSelection) {
        if captureRunning { DLManager.shared().stopCapture(); captureRunning = false }
        barsSource.stop()
        syphonSource?.stop()
        // Drop anything in the renderer from the previous source — otherwise
        // the first few frames show stale pixels (e.g. bars after switching
        // from Color Bars to Syphon). draw() will clearDrawable until the
        // new source delivers a frame.
        renderer?.invalidateSource()
        currentSource = source
        switch source {
        case .deckLink(let idx):
            Settings.shared.inputDeviceIdx = idx
            guard DLManager.shared().available() else {
                topBar.setStatus(DLManager.shared().loadError() ?? "DeckLink not available", color: .systemRed)
                topBar.setInputInfo(tooltip: "DeckLink framework not available")
                return
            }
            guard idx < devices.count else {
                topBar.setStatus("device no longer present", color: .systemOrange)
                topBar.setInputInfo(tooltip: "Device no longer present")
                return
            }
            startCurrentCapture()
            startCurrentOutput()
            let dev = devices[idx]
            let ports = dev.inputConnections
            let portName = ports.indices.contains(Settings.shared.inputConnectionIdx) ? ports[Settings.shared.inputConnectionIdx] : "port 1"
            topBar.setInputInfo(tooltip: """
                Device: \(dev.name)
                Port: \(portName)
                Color space: BT.709 YUV
                Pixel format: 8-bit 4:2:2 (UYVY)
                """)
        case .syphon(let uuid):
            if let s = syphonServers.first(where: { SyphonSource.uuid($0) == uuid }) ?? syphonServers.first {
                syphonSource?.start(server: s)
                topBar.setStatus("Syphon: \(SyphonSource.describe(s))", color: .systemGreen)
                topBar.setInputInfo(tooltip: """
                    Syphon server: \(SyphonSource.describe(s))
                    Transport: IOSurface (zero-copy)
                    Pixel format: BGRA 8-bit
                    """)
            } else {
                topBar.setStatus("no Syphon servers available", color: NSColor(white: 0.55, alpha: 1))
                topBar.setInputInfo(tooltip: "No Syphon servers published")
            }
        case .pattern(let pat):
            barsSource.start(pattern: pat, fps: 60)
            let (w, h) = pat.size
            switch pat {
            case .bars(let r):
                topBar.setStatus("Color Bars \(r.displayLabel)", color: .systemGreen)
                topBar.setInputInfo(tooltip: """
                    Pattern: SMPTE 75% color bars
                    Resolution: \(w)×\(h)
                    Standard: \(r.standard.name)
                    Frame rate: 60 fps
                    """)
            case .black(let ire):
                topBar.setStatus(String(format: "Black %g IRE", ire), color: .systemGreen)
                topBar.setInputInfo(tooltip: String(format: """
                    Pattern: Reference black
                    IRE: %g
                    Resolution: %d×%d
                    Standard: BT.709
                    Frame rate: 60 fps
                    """, ire, w, h))
            }
        }
        updateOutputInfoTooltip()
    }

    private func updateOutputInfoTooltip() {
        let devIdx = Settings.shared.outputDeviceIdx
        guard devIdx >= 0 && devIdx < devices.count else {
            topBar.setOutputInfo(tooltip: "No output device"); return
        }
        let dev = devices[devIdx]
        let ports = dev.outputConnections
        let portName = ports.indices.contains(Settings.shared.outputConnectionIdx) ? ports[Settings.shared.outputConnectionIdx] : "(n/a)"
        if ports.isEmpty {
            topBar.setOutputInfo(tooltip: "Device: \(dev.name) (no SDI output)")
        } else {
            topBar.setOutputInfo(tooltip: """
                Device: \(dev.name)
                Port: \(portName)
                Mode: 1080p59.94
                Pixel format: 8-bit 4:2:2 (UYVY)
                """)
        }
    }

    // MARK: - Syphon directory

    private func attachSyphonDirectoryObservers() {
        let nc = NotificationCenter.default
        let names: [NSNotification.Name] = [
            .SyphonServerAnnounce,
            .SyphonServerUpdate,
            .SyphonServerRetire
        ]
        for name in names {
            let tok = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshSyphonServerList()
            }
            syphonDirObservers.append(tok)
        }
    }

    /// Pick a resolution for Color Bars that matches the current output's
    /// native resolution. For now output is hardcoded to 1080p59.94 (the
    /// DeckLink output mode we always configure) so always HD1080 here —
    /// when variable output is wired up, this can read from the device.
    private func barsResolutionFromOutput() -> ColorBarsResolution {
        return .hd1080
    }

    private func refreshSyphonServerList() {
        syphonServers = SyphonSource.listServers()
        rebuildSourcePopup()
        // If the live selection is a Syphon server:
        //   - just arrived after startup → activate it now
        //   - just disappeared → stop and show a status message
        if case .syphon(let uuid) = Settings.shared.selectedSource {
            if let s = syphonServers.first(where: { SyphonSource.uuid($0) == uuid }) ?? syphonServers.first {
                if syphonSource?.isRunning != true {
                    activateSource(.syphon(uuid: SyphonSource.uuid(s) ?? uuid))
                }
            } else {
                syphonSource?.stop()
                topBar.setStatus("Syphon source lost", color: .systemOrange)
            }
        }
    }

    // MARK: - capture / output lifecycle

    private func startCurrentCapture() {
        if captureRunning {
            DLManager.shared().stopCapture()
            captureRunning = false
        }
        let devIdx = Settings.shared.inputDeviceIdx
        let connIdx = Settings.shared.inputConnectionIdx
        guard devIdx < devices.count else { return }
        do {
            try DLManager.shared().startCapture(withDeviceIndex: devIdx,
                                                connectionIndex: connIdx)
            captureRunning = true
            armNoFrameAlarm()
            let dev = devices[devIdx]
            let suffix = dev.outputConnections.isEmpty ? " (preview only, no SDI out)" : ""
            let portName = dev.inputConnections.indices.contains(connIdx) ? dev.inputConnections[connIdx] : "port \(connIdx+1)"
            topBar.setStatus("capture: \(dev.name) / \(portName)\(suffix)", color: .systemGreen)
        } catch {
            topBar.setStatus("capture failed: \(error.localizedDescription)", color: .systemRed)
            appendLog("startCapture threw: \(error.localizedDescription)")
        }
    }

    private func startCurrentOutput() {
        if outputRunning {
            DLManager.shared().stopOutput()
            outputRunning = false
        }
        let devIdx = Settings.shared.outputDeviceIdx
        let connIdx = Settings.shared.outputConnectionIdx
        guard devIdx < devices.count else { return }
        // Skip entirely for input-only devices (e.g. UltraStudio Recorder 3G).
        // Preview still runs because the renderer consumes capture frames
        // directly; the SDI loop-through is simply unavailable.
        guard !devices[devIdx].outputConnections.isEmpty else { return }
        let w = renderer?.frameWidth ?? 1920
        let h = renderer?.frameHeight ?? 1080
        do {
            try DLManager.shared().startOutput(withDeviceIndex: devIdx,
                                               connectionIndex: connIdx,
                                               width: w, height: h)
            outputRunning = true
        } catch {
            outputRunning = false
        }
    }

    // MARK: - DLCaptureDelegate

    private var swiftFrameCount = 0
    private var noFrameAlarmFired = false
    private func armNoFrameAlarm() {
        noFrameAlarmFired = false
        swiftFrameCount = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, !self.noFrameAlarmFired else { return }
            if self.swiftFrameCount == 0 {
                self.appendLog("!! no frames after 3s — StartStreams succeeded but device delivered nothing. "
                               + "Common causes: input signal is not 1080p59.94 and Recorder 3G isn't firing "
                               + "format-change callback; or no SDI signal connected.")
            }
        }
    }

    func capture(_ manager: DLManager,
                 didReceiveFrameBytes bytes: UnsafeRawPointer,
                 byteCount: UInt,
                 width: Int,
                 height: Int,
                 stride: Int,
                 pixelFormat pf: DLPixelFormat)
    {
        swiftFrameCount += 1
        if swiftFrameCount == 1 || swiftFrameCount % 300 == 0 {
            let n = swiftFrameCount
            DispatchQueue.main.async { [weak self] in
                self?.appendLog("Swift delegate got frame #\(n) \(width)x\(height) stride=\(stride) bytes=\(byteCount)")
            }
        }
        renderer?.submitUYVYFrame(bytes: bytes, byteCount: Int(byteCount),
                                  width: width, height: height, stride: stride)
    }

    // MARK: - log view

    private var logBuffer: String = ""
    private func appendLog(_ line: String) {
        let ts = ScopeViewController.logFormatter.string(from: Date())
        logBuffer += "[\(ts)] \(line)\n"
        // Keep buffer bounded.
        if logBuffer.count > 32000 {
            logBuffer = String(logBuffer.suffix(20000))
        }
        logText.string = logBuffer
        logText.scrollToEndOfDocument(nil)
    }

    private static let logFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
}

private func clamp(_ v: Int, _ lo: Int, _ hi: Int) -> Int {
    return max(lo, min(hi, v))
}
