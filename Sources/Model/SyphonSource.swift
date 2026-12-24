import Foundation
import AppKit
import Metal
import Syphon

/// Thin Swift wrapper over SyphonServerDirectory + SyphonMetalClient.
/// Delivers frames as MTLTextures (BGRA, zero-copy via IOSurface).
final class SyphonSource {
    private var client: SyphonMetalClient?
    private var currentServer: [String: Any]?
    private let device: MTLDevice
    var isRunning: Bool { client != nil }

    /// Callback fires on Syphon's internal thread; wrap with your own queue
    /// if you touch anything shared. `texture` is live only for the duration
    /// of the call — if you need it longer, copy or retain.
    var onTexture: ((MTLTexture) -> Void)?

    init(device: MTLDevice) {
        self.device = device
    }

    static func listServers() -> [[String: Any]] {
        return SyphonServerDirectory.shared().servers as? [[String: Any]] ?? []
    }

    static func describe(_ server: [String: Any]) -> String {
        let name = server[SyphonServerDescriptionNameKey] as? String ?? ""
        let app  = server[SyphonServerDescriptionAppNameKey] as? String ?? "?"
        if name.isEmpty { return app }
        return "\(name) — \(app)"
    }

    static func uuid(_ server: [String: Any]) -> String? {
        return server[SyphonServerDescriptionUUIDKey] as? String
    }

    func start(server: [String: Any]) {
        stop()
        currentServer = server
        let desc = Self.describe(server)
        DLDiagnosticLog("SyphonSource.start -> \(desc)")
        let c = SyphonMetalClient(
            serverDescription: server,
            device: device,
            options: nil,
            newFrameHandler: { [weak self] c in
                guard let self else { return }
                guard let tex = c.newFrameImage() else { return }
                self.onTexture?(tex)
            }
        )
        client = c
    }

    func stop() {
        if client != nil {
            DLDiagnosticLog("SyphonSource.stop")
        }
        client?.stop()
        client = nil
        currentServer = nil
    }
}
