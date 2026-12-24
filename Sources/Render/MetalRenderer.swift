import Foundation
import Metal
import MetalKit
import AppKit

final class MetalRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let library: MTLLibrary

    // Pipelines
    private let uyvyToBgraPipeline: MTLComputePipelineState
    private let bgraToUyvyPipeline: MTLComputePipelineState
    private let passthroughPipeline: MTLRenderPipelineState
    /// Same vertex+fragment as passthrough but outputs at `intermediatePixelFormat`.
    /// Used to ingest arbitrary-format textures (Syphon) into our sourceTexture.
    private let textureCopyPipeline: MTLRenderPipelineState
    private let peakingPipeline: MTLRenderPipelineState
    private let zebraPipeline: MTLRenderPipelineState
    private let falseColorPipeline: MTLRenderPipelineState

    // Intermediate texture format — try rgba16Float first (preserves sub-black
    // and super-white for false-color bins); fall back to bgra8Unorm if the
    // GPU can't build pipelines with it in this usage combination.
    private var intermediatePixelFormat: MTLPixelFormat = .rgba16Float
    private var sourceTexture: MTLTexture?    // full-res, written by uyvy_to_bgra
    private var processedTexture: MTLTexture? // full-res, written by scope fragment
    // Triple-buffered UYVY input. Without this, the shared-storage buffer gets
    // CPU-written (`memcpy` in draw()) while the previous frame's GPU compute
    // might still be reading it — the resulting half-updated bytes decode as
    // dark green through our BT.709 YUV→RGB matrix (Y=0 Cb=0 Cr=0 → ~(0,77,0)).
    private var uyvyInputBuffers: [MTLBuffer] = []
    private var uyvyInputIndex: Int = 0
    private let uyvyInputSemaphore = DispatchSemaphore(value: 3)
    private var uyvyOutputBuffer: MTLBuffer?  // UYVY bytes to push back to DeckLink

    private(set) var frameWidth: Int = 0
    private(set) var frameHeight: Int = 0

    // Frame delivery synchronization
    // A reusable byte scratch buffer avoids per-frame Data() allocations at
    // 60 fps (which at 1080p is ~4 MB * 60 = 240 MB/s of malloc churn — caused
    // long-term memory fragmentation and eventually freezes).
    private var pendingScratch: UnsafeMutableRawPointer?
    private var pendingScratchCapacity: Int = 0
    private var pendingByteCount: Int = 0
    private var pendingHasBytes: Bool = false
    private var pendingWidth: Int = 0
    private var pendingHeight: Int = 0
    private var pendingStride: Int = 0
    private var pendingTexture: MTLTexture?  // alternative to UYVY: a BGRA MTLTexture (Syphon)
    private let pendingLock = NSLock()

    /// Expose the Metal device so sources that need their own MTLTextures
    /// (e.g. Syphon) can create them on the same GPU we render on.
    var metalDevice: MTLDevice { device }

    /// Call when changing input sources. Any pending bytes/texture are
    /// dropped and sourceTexture is considered invalid — the draw loop will
    /// render a black frame until the new source delivers one, instead of
    /// showing stale content from the previous source (e.g. bars left over
    /// after switching Color Bars → Syphon).
    func invalidateSource() {
        pendingLock.lock()
        pendingHasBytes = false
        pendingTexture = nil
        pendingLock.unlock()
        frameWidth = 0
        frameHeight = 0
    }

    // Output configuration
    var outputHandler: ((Data, Int, Int) -> Void)?
    var outputEnabled: Bool = true

    private let startTime = CACurrentMediaTime()

    init?(metalView: MTKView) {
        func log(_ s: String) { DLDiagnosticLog("Metal: \(s)") }
        log("init start")
        guard let device = MTLCreateSystemDefaultDevice() else {
            log("MTLCreateSystemDefaultDevice returned nil"); return nil
        }
        self.device = device
        log("device=\(device.name) lowPower=\(device.isLowPower) headless=\(device.isHeadless)")
        guard let queue = device.makeCommandQueue() else { log("makeCommandQueue failed"); return nil }
        self.queue = queue

        var lib: MTLLibrary?
        if let url = Bundle.main.url(forResource: "default", withExtension: "metallib"),
           let l = try? device.makeLibrary(URL: url) {
            lib = l
            log("loaded metallib from bundle url=\(url.lastPathComponent)")
        } else {
            lib = try? device.makeDefaultLibrary(bundle: Bundle.main)
            log("using makeDefaultLibrary(bundle:)")
        }
        guard let library = lib else { log("failed to load metallib"); return nil }
        self.library = library

        guard
            let uyvyToBgraFn = library.makeFunction(name: "uyvy_to_bgra"),
            let bgraToUyvyFn = library.makeFunction(name: "bgra_to_uyvy"),
            let vertexFn = library.makeFunction(name: "fsq_vertex"),
            let passFn = library.makeFunction(name: "passthrough_fragment"),
            let passFlipFn = library.makeFunction(name: "passthrough_flipy_fragment"),
            let peakFn = library.makeFunction(name: "peaking_fragment"),
            let zebraFn = library.makeFunction(name: "zebra_fragment"),
            let fcFn = library.makeFunction(name: "falsecolor_fragment")
        else { log("library.makeFunction failed for one of the kernels/fragments"); return nil }

        let ubp: MTLComputePipelineState
        let bup: MTLComputePipelineState
        do {
            ubp = try device.makeComputePipelineState(function: uyvyToBgraFn)
            bup = try device.makeComputePipelineState(function: bgraToUyvyFn)
        } catch {
            log("compute pipeline build failed: \(error)"); return nil
        }
        uyvyToBgraPipeline = ubp
        bgraToUyvyPipeline = bup

        func renderPipelineThrowing(_ fragment: MTLFunction, pixelFormat: MTLPixelFormat) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragment
            desc.colorAttachments[0].pixelFormat = pixelFormat
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        // Try rgba16Float first; if any render pipeline fails to build, fall back to bgra8Unorm.
        let candidates: [MTLPixelFormat] = [.rgba16Float, .bgra8Unorm]
        var chosen: (MTLPixelFormat, MTLRenderPipelineState, MTLRenderPipelineState, MTLRenderPipelineState)? = nil
        for fmt in candidates {
            do {
                let p = try renderPipelineThrowing(peakFn, pixelFormat: fmt)
                let z = try renderPipelineThrowing(zebraFn, pixelFormat: fmt)
                let f = try renderPipelineThrowing(fcFn, pixelFormat: fmt)
                chosen = (fmt, p, z, f)
                log("intermediate pixel format: \(fmt == .rgba16Float ? "rgba16Float" : "bgra8Unorm")")
                break
            } catch {
                log("render pipelines failed on \(fmt == .rgba16Float ? "rgba16Float" : "bgra8Unorm"): \(error)")
            }
        }
        guard let (fmt, p, z, f) = chosen else {
            log("no intermediate pixel format worked — giving up"); return nil
        }
        intermediatePixelFormat = fmt
        peakingPipeline = p
        zebraPipeline = z
        falseColorPipeline = f

        do {
            passthroughPipeline = try renderPipelineThrowing(passFn, pixelFormat: metalView.colorPixelFormat)
        } catch {
            log("passthrough pipeline failed: \(error)"); return nil
        }
        // Use the Y-flip fragment for Syphon ingest — most Syphon publishers
        // are OpenGL-origin (bottom-left), so their IOSurface arrives upside
        // down relative to Metal's top-left convention. SDI (via uyvy_to_bgra)
        // writes top-down and does not use this pipeline.
        do {
            textureCopyPipeline = try renderPipelineThrowing(passFlipFn, pixelFormat: fmt)
        } catch {
            log("texture copy pipeline failed: \(error)"); return nil
        }

        super.init()
        metalView.device = device
        metalView.delegate = self
        metalView.colorPixelFormat = .bgra8Unorm
        metalView.framebufferOnly = false
        metalView.enableSetNeedsDisplay = false
        metalView.isPaused = false
        metalView.preferredFramesPerSecond = 60
    }

    // MARK: - frame ingest

    func submitUYVYFrame(bytes: UnsafeRawPointer, byteCount: Int,
                         width: Int, height: Int, stride: Int)
    {
        pendingLock.lock()
        // Grow the scratch buffer only if required (pathological case: source
        // resolution changed upward). Normal steady-state is zero-alloc memcpy.
        if pendingScratchCapacity < byteCount {
            if let old = pendingScratch { free(old) }
            pendingScratch = malloc(byteCount)
            pendingScratchCapacity = byteCount
        }
        if let dst = pendingScratch {
            memcpy(dst, bytes, byteCount)
            pendingByteCount = byteCount
            pendingHasBytes = true
            pendingWidth = width
            pendingHeight = height
            pendingStride = stride
            pendingTexture = nil
        }
        pendingLock.unlock()
    }

    deinit {
        if let old = pendingScratch { free(old) }
    }

    /// Hand off a BGRA (or other RGB) MTLTexture from a source like Syphon.
    /// The texture must live until the next MTKView.draw processes it; the
    /// caller should either retain it or (as Syphon does) create a fresh
    /// texture per frame.
    func submitTexture(_ texture: MTLTexture) {
        pendingLock.lock()
        pendingTexture = texture
        pendingWidth = texture.width
        pendingHeight = texture.height
        pendingHasBytes = false
        pendingLock.unlock()
    }

    private struct Pending {
        var bytesPtr: UnsafeRawPointer?
        var byteCount: Int
        var texture: MTLTexture?
        var width: Int
        var height: Int
        var stride: Int
    }

    private func drainPending() -> Pending? {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        if !pendingHasBytes && pendingTexture == nil { return nil }
        let p = Pending(
            bytesPtr: pendingHasBytes ? UnsafeRawPointer(pendingScratch) : nil,
            byteCount: pendingByteCount,
            texture: pendingTexture,
            width: pendingWidth, height: pendingHeight, stride: pendingStride)
        pendingHasBytes = false
        pendingTexture = nil
        return p
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// Largest centered preview that shows the entire input at its native ratio.
    /// Use drawable pixels, so the result also stays correct on Retina displays.
    static func previewViewport(sourceSize: CGSize, drawableSize: CGSize) -> MTLViewport {
        guard sourceSize.width > 0, sourceSize.height > 0,
              drawableSize.width > 0, drawableSize.height > 0 else {
            return MTLViewport(originX: 0, originY: 0, width: 0, height: 0, znear: 0, zfar: 1)
        }
        let scale = min(drawableSize.width / sourceSize.width,
                        drawableSize.height / sourceSize.height)
        let width = sourceSize.width * scale
        let height = sourceSize.height * scale
        return MTLViewport(originX: Double((drawableSize.width - width) / 2),
                           originY: Double((drawableSize.height - height) / 2),
                           width: Double(width), height: Double(height), znear: 0, zfar: 1)
    }

    func draw(in view: MTKView) {
        autoreleasepool {
            var newTexture: MTLTexture? = nil
            var uyvyBufForThisFrame: MTLBuffer? = nil
            // Hold the pending lock across upload so another submit can't
            // free the scratch pointer out from under us.
            pendingLock.lock()
            let hasBytes = pendingHasBytes
            let tex = pendingTexture
            let w = pendingWidth, h = pendingHeight
            let ptr = pendingScratch
            let bc = pendingByteCount
            if hasBytes || tex != nil {
                ensureTextures(width: w, height: h)
                if hasBytes, let ptr = ptr {
                    uyvyBufForThisFrame = acquireAndUploadUYVY(ptr, byteCount: bc,
                                                               width: w, height: h)
                } else if let t = tex {
                    newTexture = t
                }
                frameWidth = w
                frameHeight = h
                pendingHasBytes = false
                pendingTexture = nil
            }
            pendingLock.unlock()
            guard frameWidth > 0, frameHeight > 0 else {
                clearDrawable(view)
                return
            }
            guard let cmd = queue.makeCommandBuffer() else {
                // Semaphore must be balanced even if we bail.
                if uyvyBufForThisFrame != nil { uyvyInputSemaphore.signal() }
                return
            }

            // 1. Source population:
            //    - UYVY bytes path: run uyvy_to_bgra compute kernel on the
            //      freshly-acquired buffer. Only re-run when NEW data arrived
            //      this tick — re-running on the previous buffer every draw
            //      is wasteful and causes flashes when the buffer was just
            //      recycled into a different slot.
            //    - Direct-texture path (Syphon): blit the incoming texture
            //      into sourceTexture so the rest of the pipeline is identical.
            if let newTexture {
                if let src = sourceTexture {
                    let rpd = MTLRenderPassDescriptor()
                    rpd.colorAttachments[0].texture = src
                    rpd.colorAttachments[0].loadAction = .dontCare
                    rpd.colorAttachments[0].storeAction = .store
                    if let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) {
                        enc.setRenderPipelineState(textureCopyPipeline)
                        enc.setFragmentTexture(newTexture, index: 0)
                        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                        enc.endEncoding()
                    }
                }
            } else if let src = sourceTexture, let buf = uyvyBufForThisFrame {
                let enc = cmd.makeComputeCommandEncoder()
                enc?.setComputePipelineState(uyvyToBgraPipeline)
                enc?.setBuffer(buf, offset: 0, index: 0)
                enc?.setTexture(src, index: 0)
                var dims = SIMD2<UInt32>(UInt32(frameWidth), UInt32(frameHeight))
                enc?.setBytes(&dims, length: MemoryLayout<SIMD2<UInt32>>.size, index: 1)
                let tg = MTLSize(width: 16, height: 16, depth: 1)
                enc?.dispatchThreads(MTLSize(width: frameWidth / 2, height: frameHeight, depth: 1),
                                     threadsPerThreadgroup: tg)
                enc?.endEncoding()
            }
            // If this frame had no new source data, we re-use the last
            // populated sourceTexture — no need to re-run uyvy_to_bgra.

            // 2. Scope pass into processedTexture
            renderScope(commandBuffer: cmd)

            // 3. Aspect-fit the entire processed frame into the drawable.
            if let drawable = view.currentDrawable,
               let rpd = view.currentRenderPassDescriptor,
               let proc = processedTexture {
                rpd.colorAttachments[0].loadAction = .clear
                rpd.colorAttachments[0].clearColor = view.clearColor
                let enc = cmd.makeRenderCommandEncoder(descriptor: rpd)
                enc?.setViewport(Self.previewViewport(
                    sourceSize: CGSize(width: proc.width, height: proc.height),
                    drawableSize: CGSize(width: drawable.texture.width, height: drawable.texture.height)))
                enc?.setRenderPipelineState(passthroughPipeline)
                enc?.setFragmentTexture(proc, index: 0)
                enc?.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                enc?.endEncoding()
                cmd.present(drawable)
            }

            // 4. Processed -> UYVY back to DeckLink
            if outputEnabled, let proc = processedTexture, let outBuf = uyvyOutputBuffer {
                let enc = cmd.makeComputeCommandEncoder()
                enc?.setComputePipelineState(bgraToUyvyPipeline)
                enc?.setTexture(proc, index: 0)
                enc?.setBuffer(outBuf, offset: 0, index: 0)
                var dims = SIMD2<UInt32>(UInt32(frameWidth), UInt32(frameHeight))
                enc?.setBytes(&dims, length: MemoryLayout<SIMD2<UInt32>>.size, index: 1)
                let tg = MTLSize(width: 16, height: 16, depth: 1)
                enc?.dispatchThreads(MTLSize(width: frameWidth / 2, height: frameHeight, depth: 1),
                                     threadsPerThreadgroup: tg)
                enc?.endEncoding()

                let w = frameWidth, h = frameHeight
                cmd.addCompletedHandler { [weak self] _ in
                    guard let self, let buf = self.uyvyOutputBuffer else { return }
                    let length = w * h * 2
                    let data = Data(bytesNoCopy: buf.contents(), count: length, deallocator: .none)
                    self.outputHandler?(data, w, h)
                }
            }

            // Balance the semaphore acquired for this frame's UYVY input,
            // after the GPU is done reading it.
            if uyvyBufForThisFrame != nil {
                cmd.addCompletedHandler { [weak self] _ in
                    self?.uyvyInputSemaphore.signal()
                }
            }
            cmd.commit()
        }
    }

    private func clearDrawable(_ view: MTKView) {
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer() else { return }
        rpd.colorAttachments[0].clearColor = view.clearColor
        rpd.colorAttachments[0].loadAction = .clear
        let enc = cmd.makeRenderCommandEncoder(descriptor: rpd)
        enc?.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    // MARK: - texture/buffer allocation

    private func ensureTextures(width: Int, height: Int) {
        guard width != frameWidth || height != frameHeight || sourceTexture == nil else { return }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: intermediatePixelFormat, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
        sourceTexture = device.makeTexture(descriptor: desc)
        processedTexture = device.makeTexture(descriptor: desc)

        let uyvyBytes = width * height * 2
        uyvyInputBuffers = (0..<3).compactMap { _ in
            device.makeBuffer(length: uyvyBytes, options: .storageModeShared)
        }
        uyvyInputIndex = 0
        uyvyOutputBuffer = device.makeBuffer(length: uyvyBytes, options: .storageModeShared)
    }

    /// Acquires the next free UYVY input slot (blocking up to the semaphore
    /// count), writes bytes into it, and returns the buffer. The caller MUST
    /// signal the semaphore once the GPU work using this buffer completes
    /// (via cmd.addCompletedHandler).
    private func acquireAndUploadUYVY(_ src: UnsafeRawPointer, byteCount: Int,
                                      width: Int, height: Int) -> MTLBuffer? {
        guard !uyvyInputBuffers.isEmpty else { return nil }
        // Block until a buffer slot is free. In practice this only waits if
        // the GPU is 3+ frames behind.
        _ = uyvyInputSemaphore.wait(timeout: .distantFuture)
        let buf = uyvyInputBuffers[uyvyInputIndex]
        uyvyInputIndex = (uyvyInputIndex + 1) % uyvyInputBuffers.count
        let capacity = width * height * 2
        memcpy(buf.contents(), src, min(byteCount, capacity))
        return buf
    }

    // MARK: - scope pass

    private func renderScope(commandBuffer cmd: MTLCommandBuffer) {
        guard let src = sourceTexture, let dst = processedTexture else { return }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = dst
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.setFragmentTexture(src, index: 0)

        let s = Settings.shared
        switch s.mode {
        case .peaking:
            enc.setRenderPipelineState(peakingPipeline)
            var params = PeakingParams(
                sensitivity: Float(s.peakingSensitivity),  // Double → Float
                bgBright: Float(s.peakingBgBrightness),
                blackWhite: s.peakingBlackWhite ? 1 : 0,
                _pad: 0,
                peakColor: s.peakingColor.rgbFloats)
            enc.setFragmentBytes(&params, length: MemoryLayout<PeakingParams>.size, index: 0)
        case .zebra:
            enc.setRenderPipelineState(zebraPipeline)
            var params = ZebraParams(
                threshold: Float(s.zebraThreshold),
                bgBright: Float(s.zebraBgBrightness),
                time: Float(CACurrentMediaTime() - startTime),
                blackWhite: s.zebraBlackWhite ? 1 : 0,
                resolution: SIMD2<UInt32>(UInt32(frameWidth), UInt32(frameHeight)))
            enc.setFragmentBytes(&params, length: MemoryLayout<ZebraParams>.size, index: 0)
        case .falseColor:
            enc.setRenderPipelineState(falseColorPipeline)
            var params = FalseColorParams()
            let bins = s.falseColorBins
            withUnsafeMutablePointer(to: &params.bins) { ptr in
                let f3 = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: SIMD3<Float>.self)
                for i in 0..<13 {
                    f3[i] = bins[i].rgbFloats
                }
            }
            enc.setFragmentBytes(&params, length: MemoryLayout<FalseColorParams>.size, index: 0)
        }
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }
}

// MARK: - uniform structs (must match Shaders.metal layout)

struct PeakingParams {
    var sensitivity: Float
    var bgBright: Float
    var blackWhite: UInt32
    var _pad: UInt32
    var peakColor: SIMD3<Float>
}

struct ZebraParams {
    var threshold: Float
    var bgBright: Float
    var time: Float
    var blackWhite: UInt32
    var resolution: SIMD2<UInt32>
}

struct FalseColorParams {
    // 13 bins, each a float3. Matches `float3 bins[13]` in MSL.
    var bins: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>,
               SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>,
               SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>,
               SIMD3<Float>) = (
        .zero, .zero, .zero, .zero, .zero, .zero, .zero,
        .zero, .zero, .zero, .zero, .zero, .zero)
}
