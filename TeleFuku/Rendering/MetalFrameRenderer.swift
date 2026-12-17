import Foundation
import Metal
import QuartzCore
import os
import simd

/// Ultra-low-latency direct CAMetalLayer renderer designed for Apple Silicon Unified Memory.
///
/// Key optimizations:
/// 1. Bypasses MTKView/AppKit `setNeedsDisplay` main-thread cycle by presenting directly to `CAMetalLayer`
///    from a `.userInteractive` serial Metal render queue.
/// 2. Triple-buffered `.storageModeShared` texture ring with per-slot dirty-rect tracking:
///    FreeRDP's network thread only copies the dirty rectangle into RAM and triggers a lock-free
///    `DispatchSourceUserDataOr` signal, never stalling on GPU or vsync.
/// 3. Zero-overhead idle: zero timers or display links run when the remote screen is unchanged (< 0.1% CPU).
/// 4. Optional `lowLatencyMode` disables CAMetalLayer vsync wait (`displaySyncEnabled = false`) for
///    immediate sub-frame presentation.
public final class MetalFrameRenderer: @unchecked Sendable {
    private struct RenderUniforms {
        var scale: SIMD2<Float>
        var offset: SIMD2<Float>
        var useNearestFilter: UInt32
        var _pad: UInt32 = 0
    }

    private static let ringCount = 3

    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState

    private let renderQueue = DispatchQueue(label: "com.telefuku.metal.render", qos: .userInteractive)
    private let renderSignal: DispatchSourceUserDataOr
    private let inFlightSemaphore = DispatchSemaphore(value: MetalFrameRenderer.ringCount)

    private var stateLock = os_unfair_lock()
    private var cpuMirror: UnsafeMutableRawPointer?
    private var cpuMirrorCapacity: Int = 0
    private var framebufferWidth: Int = 0
    private var framebufferHeight: Int = 0
    private var framebufferStride: Int = 0
    private var slotDirtyRects: [CGRect?] = Array(repeating: nil, count: MetalFrameRenderer.ringCount)
    private var needsFullUpload: [Bool] = Array(repeating: true, count: MetalFrameRenderer.ringCount)

    // Owned exclusively by `renderQueue`
    private var ringTextures: [MTLTexture?] = Array(repeating: nil, count: MetalFrameRenderer.ringCount)
    private var ringIndex: Int = 0

    private weak var metalLayer: CAMetalLayer?
    private var drawableSize: CGSize = .zero
    private var _lowLatencyMode: Bool = true

    // Live telemetry
    private var frameCountWindow: Int = 0
    private var accumulatedLatencyMs: Double = 0
    private var lastMetricsTimestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    public var onMetricsUpdate: (@Sendable (_ fps: Double, _ latencyMs: Double, _ width: Int, _ height: Int) -> Void)?

    public var lowLatencyMode: Bool {
        get {
            os_unfair_lock_lock(&stateLock)
            defer { os_unfair_lock_unlock(&stateLock) }
            return _lowLatencyMode
        }
        set {
            os_unfair_lock_lock(&stateLock)
            _lowLatencyMode = newValue
            os_unfair_lock_unlock(&stateLock)
            DispatchQueue.main.async { [weak self] in
                self?.metalLayer?.displaySyncEnabled = !newValue
            }
        }
    }

    public init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let mtlDevice = device,
              let queue = mtlDevice.makeCommandQueue() else {
            return nil
        }
        self.device = mtlDevice
        self.commandQueue = queue

        let library: MTLLibrary
        if let shaderURL = Bundle.main.url(forResource: "Shaders", withExtension: "msl"),
           let shaderSource = try? String(contentsOf: shaderURL, encoding: .utf8),
           let bundledLib = try? mtlDevice.makeLibrary(source: shaderSource, options: nil) {
            library = bundledLib
        } else if let defaultLib = mtlDevice.makeDefaultLibrary() {
            library = defaultLib
        } else if let fallbackLib = try? mtlDevice.makeLibrary(source: Self.fallbackShaderSource, options: nil) {
            library = fallbackLib
        } else {
            return nil
        }

        guard let vertexFn = library.makeFunction(name: "rdpVertexShader"),
              let fragmentFn = library.makeFunction(name: "rdpFragmentShader") else {
            return nil
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFn
        descriptor.fragmentFunction = fragmentFn
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm

        guard let pipeline = try? mtlDevice.makeRenderPipelineState(descriptor: descriptor) else {
            return nil
        }
        self.pipelineState = pipeline

        self.renderSignal = DispatchSource.makeUserDataOrSource(queue: renderQueue)
        self.renderSignal.setEventHandler { [weak self] in
            self?.renderNextFrameOnRenderQueue()
        }
        self.renderSignal.resume()
    }

    deinit {
        renderSignal.cancel()
        os_unfair_lock_lock(&stateLock)
        if let ptr = cpuMirror {
            free(ptr)
            cpuMirror = nil
        }
        os_unfair_lock_unlock(&stateLock)
    }

    @MainActor
    public func attach(to layer: CAMetalLayer, drawableSize: CGSize) {
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.maximumDrawableCount = Self.ringCount
        layer.presentsWithTransaction = false
        layer.displaySyncEnabled = !lowLatencyMode
        layer.allowsNextDrawableTimeout = false
        if drawableSize.width > 0 && drawableSize.height > 0 && layer.drawableSize != drawableSize {
            layer.drawableSize = drawableSize
        }

        os_unfair_lock_lock(&stateLock)
        self.metalLayer = layer
        self.drawableSize = drawableSize
        os_unfair_lock_unlock(&stateLock)

        requestRedraw()
    }

    @MainActor
    public func updateDrawableSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        os_unfair_lock_lock(&stateLock)
        let unchanged = (self.drawableSize == size)
        if !unchanged {
            self.drawableSize = size
        }
        let layer = self.metalLayer
        os_unfair_lock_unlock(&stateLock)

        guard !unchanged else { return }
        if let layer, layer.drawableSize != size {
            layer.drawableSize = size
        }
        requestRedraw()
    }

    /// Computes the exact integer-aligned pixel rectangle covering `dirty ∩ [0, width) × [0, height)`.
    /// Returns `nil` when `dirty` is disjoint from the framebuffer or has non-positive area.
    public static func clampDirtyRect(_ dirty: CGRect?, width: Int, height: Int) -> CGRect? {
        guard width > 0, height > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let dirty else { return bounds }
        guard !dirty.isNull, !dirty.isInfinite, dirty.size.width > 0, dirty.size.height > 0 else {
            return nil
        }
        let clipped = dirty.intersection(bounds)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width > 0, clipped.height > 0 else {
            return nil
        }
        let minX = max(0, min(width - 1, Int(floor(clipped.minX))))
        let minY = max(0, min(height - 1, Int(floor(clipped.minY))))
        let maxX = max(minX + 1, min(width, Int(ceil(clipped.maxX))))
        let maxY = max(minY + 1, min(height, Int(ceil(clipped.maxY))))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Copies only the dirty rectangle rows from FreeRDP's GDI primary buffer into the fast RAM mirror.
    /// When `commit` is false, tiles accumulate atomically in RAM until `commitFrame()` is invoked,
    /// eliminating visible tile-by-tile ("一格一格") partial painting.
    public func updateFramebuffer(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        dirtyRect: CGRect?,
        commit: Bool = true
    ) {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return }

        os_unfair_lock_lock(&stateLock)

        let totalBytes = bytesPerRow * height
        let sizeChanged = (width != framebufferWidth || height != framebufferHeight || bytesPerRow != framebufferStride)

        if sizeChanged || cpuMirror == nil || cpuMirrorCapacity < totalBytes {
            if let existing = cpuMirror {
                free(existing)
            }
            cpuMirror = malloc(totalBytes)
            cpuMirrorCapacity = totalBytes
            framebufferWidth = width
            framebufferHeight = height
            framebufferStride = bytesPerRow
            for i in 0..<Self.ringCount {
                needsFullUpload[i] = true
                slotDirtyRects[i] = CGRect(x: 0, y: 0, width: width, height: height)
            }
            if let dst = cpuMirror {
                memcpy(dst, baseAddress, totalBytes)
            }
        } else if let dst = cpuMirror {
            guard let rect = Self.clampDirtyRect(dirtyRect, width: width, height: height) else {
                os_unfair_lock_unlock(&stateLock)
                if commit {
                    renderSignal.or(data: 1)
                }
                return
            }

            let originX = Int(rect.origin.x)
            let originY = Int(rect.origin.y)
            let regionW = Int(rect.size.width)
            let regionH = Int(rect.size.height)

            if originX == 0 && regionW == width {
                // Single contiguous memcpy for full-width bands
                let offset = originY * bytesPerRow
                memcpy(dst.advanced(by: offset), baseAddress.advanced(by: offset), regionH * bytesPerRow)
            } else {
                let rowBytes = regionW * 4
                let xByteOffset = originX * 4
                for row in 0..<regionH {
                    let offset = (originY + row) * bytesPerRow + xByteOffset
                    memcpy(dst.advanced(by: offset), baseAddress.advanced(by: offset), rowBytes)
                }
            }

            for i in 0..<Self.ringCount {
                if let existing = slotDirtyRects[i] {
                    slotDirtyRects[i] = existing.union(rect)
                } else {
                    slotDirtyRects[i] = rect
                }
            }
        }

        os_unfair_lock_unlock(&stateLock)

        if commit {
            // Coalesced, lock-free signal to the .userInteractive Metal render queue
            renderSignal.or(data: 1)
        }
    }

    /// Presents all dirty rectangles accumulated since the previous commit as a single atomic frame.
    public func commitFrame() {
        renderSignal.or(data: 1)
    }

    public func clear() {
        os_unfair_lock_lock(&stateLock)
        framebufferWidth = 0
        framebufferHeight = 0
        framebufferStride = 0
        for i in 0..<Self.ringCount {
            slotDirtyRects[i] = nil
            needsFullUpload[i] = true
        }
        os_unfair_lock_unlock(&stateLock)
        requestRedraw()
    }

    public func requestRedraw() {
        renderSignal.or(data: 1)
    }

    public var currentFramebufferSize: CGSize {
        os_unfair_lock_lock(&stateLock)
        defer { os_unfair_lock_unlock(&stateLock) }
        return CGSize(width: framebufferWidth, height: framebufferHeight)
    }

    /// Converts a point in NSView coordinates (bottom-left origin) to remote RDP pixel coordinates (top-left origin).
    public func convertViewPointToRemote(_ pointInView: CGPoint, viewBounds: CGRect) -> CGPoint? {
        os_unfair_lock_lock(&stateLock)
        let texW = CGFloat(framebufferWidth)
        let texH = CGFloat(framebufferHeight)
        os_unfair_lock_unlock(&stateLock)

        guard texW > 0, texH > 0, viewBounds.width > 0, viewBounds.height > 0 else {
            return nil
        }

        let (scaleX, scaleY) = computeAspectScale(
            textureWidth: texW,
            textureHeight: texH,
            viewportWidth: viewBounds.width,
            viewportHeight: viewBounds.height
        )

        let renderedWidth = viewBounds.width * CGFloat(scaleX)
        let renderedHeight = viewBounds.height * CGFloat(scaleY)
        let originX = (viewBounds.width - renderedWidth) * 0.5
        let originY = (viewBounds.height - renderedHeight) * 0.5

        let normX = (pointInView.x - originX) / renderedWidth
        let normY = 1.0 - ((pointInView.y - originY) / renderedHeight)

        let clampedX = max(0.0, min(1.0, normX))
        let clampedY = max(0.0, min(1.0, normY))
        return CGPoint(
            x: round(clampedX * (texW - 1)),
            y: round(clampedY * (texH - 1))
        )
    }

    // MARK: - Direct CAMetalLayer Rendering (Runs on .userInteractive renderQueue)

    private func renderNextFrameOnRenderQueue() {
        let startTime = CFAbsoluteTimeGetCurrent()

        os_unfair_lock_lock(&stateLock)
        let layer = metalLayer
        let viewport = drawableSize
        let width = framebufferWidth
        let height = framebufferHeight
        os_unfair_lock_unlock(&stateLock)

        guard let layer, viewport.width > 0, viewport.height > 0 else { return }

        // Wait for an idle triple-buffered slot (never blocks FreeRDP network thread)
        if inFlightSemaphore.wait(timeout: .now() + .milliseconds(32)) == .timedOut {
            return
        }

        let slot = ringIndex
        ringIndex = (ringIndex + 1) % Self.ringCount

        // Upload accumulated dirty rectangle for this ring slot
        var activeTexture: MTLTexture? = nil
        if width > 0, height > 0 {
            ensureRingTexture(slot: slot, width: width, height: height)

            os_unfair_lock_lock(&stateLock)
            let mirror = cpuMirror
            let stride = framebufferStride
            let curW = framebufferWidth
            let curH = framebufferHeight
            let fullUpload = needsFullUpload[slot]
            let dirty = fullUpload ? CGRect(x: 0, y: 0, width: curW, height: curH) : slotDirtyRects[slot]
            slotDirtyRects[slot] = nil
            needsFullUpload[slot] = false

            if let tex = ringTextures[slot], tex.width == curW, tex.height == curH,
               let base = mirror, let rect = dirty, !rect.isEmpty {
                let x = max(0, min(curW - 1, Int(rect.origin.x)))
                let y = max(0, min(curH - 1, Int(rect.origin.y)))
                let w = max(1, min(curW - x, Int(rect.size.width)))
                let h = max(1, min(curH - y, Int(rect.size.height)))
                let byteOffset = y * stride + x * 4
                let region = MTLRegionMake2D(x, y, w, h)
                tex.replace(
                    region: region,
                    mipmapLevel: 0,
                    withBytes: base.advanced(by: byteOffset),
                    bytesPerRow: stride
                )
            }
            os_unfair_lock_unlock(&stateLock)
            activeTexture = ringTextures[slot]
        }

        autoreleasepool {
            guard let drawable = layer.nextDrawable() else {
                inFlightSemaphore.signal()
                // All drawables momentarily held by WindowServer; retry shortly without stalling
                renderQueue.asyncAfter(deadline: .now() + .milliseconds(4)) { [weak self] in
                    self?.renderSignal.or(data: 1)
                }
                return
            }
            guard let commandBuffer = commandQueue.makeCommandBuffer() else {
                inFlightSemaphore.signal()
                return
            }

            let passDesc = MTLRenderPassDescriptor()
            passDesc.colorAttachments[0].texture = drawable.texture
            passDesc.colorAttachments[0].loadAction = .clear
            passDesc.colorAttachments[0].storeAction = .store
            passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1.0)

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
                inFlightSemaphore.signal()
                return
            }

            if let texture = activeTexture, width > 0, height > 0 {
                let texW = CGFloat(texture.width)
                let texH = CGFloat(texture.height)
                let drawW = CGFloat(drawable.texture.width)
                let drawH = CGFloat(drawable.texture.height)
                let (sx, sy) = computeAspectScale(
                    textureWidth: texW,
                    textureHeight: texH,
                    viewportWidth: drawW,
                    viewportHeight: drawH
                )
                let exactPixelMatch = abs(texW - drawW) < 1.5 && abs(texH - drawH) < 1.5
                var uniforms = RenderUniforms(
                    scale: SIMD2<Float>(sx, sy),
                    offset: SIMD2<Float>(0, 0),
                    useNearestFilter: exactPixelMatch ? 1 : 0
                )

                encoder.setRenderPipelineState(pipelineState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }

            encoder.endEncoding()
            commandBuffer.addCompletedHandler { [weak self] _ in
                self?.inFlightSemaphore.signal()
            }
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        recordMetrics(latencyMs: elapsedMs, width: width, height: height)
    }

    private func ensureRingTexture(slot: Int, width: Int, height: Int) {
        if let existing = ringTextures[slot], existing.width == width, existing.height == height {
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        // Apple Silicon Unified Memory: .shared avoids shadow copy & explicit GPU blit synchronization!
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        ringTextures[slot] = device.makeTexture(descriptor: desc)

        os_unfair_lock_lock(&stateLock)
        needsFullUpload[slot] = true
        os_unfair_lock_unlock(&stateLock)
    }

    private func recordMetrics(latencyMs: Double, width: Int, height: Int) {
        frameCountWindow += 1
        accumulatedLatencyMs += latencyMs
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastMetricsTimestamp
        if elapsed >= 0.5 {
            let fps = Double(frameCountWindow) / elapsed
            let avgLatency = accumulatedLatencyMs / Double(max(1, frameCountWindow))
            frameCountWindow = 0
            accumulatedLatencyMs = 0
            lastMetricsTimestamp = now
            let cb = onMetricsUpdate
            DispatchQueue.main.async {
                cb?(fps, avgLatency, width, height)
            }
        }
    }

    private func computeAspectScale(
        textureWidth: CGFloat,
        textureHeight: CGFloat,
        viewportWidth: CGFloat,
        viewportHeight: CGFloat
    ) -> (Float, Float) {
        guard viewportWidth > 0, viewportHeight > 0, textureWidth > 0, textureHeight > 0 else {
            return (1, 1)
        }
        let texAspect = textureWidth / textureHeight
        let viewAspect = viewportWidth / viewportHeight

        if abs(texAspect - viewAspect) < 0.002 {
            return (1.0, 1.0)
        } else if texAspect > viewAspect {
            return (1.0, Float(viewAspect / texAspect))
        } else {
            return (Float(texAspect / viewAspect), 1.0)
        }
    }

    private static let fallbackShaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VertexOut { float4 position [[position]]; float2 texCoord; };
    struct RenderUniforms { float2 scale; float2 offset; uint useNearestFilter; };
    vertex VertexOut rdpVertexShader(uint vertexID [[vertex_id]], constant RenderUniforms &u [[buffer(0)]]) {
        const float2 pos[4] = { {-1,-1}, {1,-1}, {-1,1}, {1,1} };
        const float2 tc[4]  = { {0,1}, {1,1}, {0,0}, {1,0} };
        VertexOut o; o.position = float4(pos[vertexID] * u.scale + u.offset, 0.0, 1.0); o.texCoord = tc[vertexID]; return o;
    }
    fragment float4 rdpFragmentShader(VertexOut in [[stage_in]], texture2d<float, access::sample> tex [[texture(0)]], constant RenderUniforms &u [[buffer(0)]]) {
        constexpr sampler lin(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        constexpr sampler nr(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
        float4 c = u.useNearestFilter != 0 ? tex.sample(nr, in.texCoord) : tex.sample(lin, in.texCoord);
        return float4(c.rgb, 1.0);
    }
    """
}
