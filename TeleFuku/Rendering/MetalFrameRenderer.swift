import Foundation
import Metal
import QuartzCore
import os
import simd

/// Ultra-low-latency direct CAMetalLayer renderer designed for Apple Silicon Unified Memory.
///
/// Key optimizations:
/// 1. Direct `CAMetalLayer` presentation from a `.userInteractive` serial Metal render queue.
/// 2. Apple Silicon UMA **zero-copy linear `MTLTexture` backed by a `.storageModeShared` `MTLBuffer`**:
///    eliminates the secondary `cpuMirror` `malloc` allocation AND eliminates 100% of `MTLTexture.replace()`
///    CPU->GPU tile-swizzle copies (O(1) texture bind on `renderQueue`, zero lock hold during GPU encode).
/// 3. Zero-overhead idle: zero timers or display links run when the remote screen is unchanged.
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
    private let linearRowAlignment: Int

    private let renderQueue = DispatchQueue(label: "com.telefuku.metal.render", qos: .userInteractive)
    private let renderSignal: DispatchSourceUserDataOr
    private let inFlightSemaphore = DispatchSemaphore(value: MetalFrameRenderer.ringCount)

    private var stateLock = os_unfair_lock()
    // Zero-copy UMA backing buffer + linear texture alias (single copy from FreeRDP, 0 copies on GPU upload!)
    private var sharedBuffer: MTLBuffer?
    private var sharedTexture: MTLTexture?
    private var sharedBufferBytesPerRow: Int = 0
    private var framebufferWidth: Int = 0
    private var framebufferHeight: Int = 0
    private var framebufferStride: Int = 0
    private var hasPendingFrame: Bool = false

    // Fallback path for non-UMA discrete GPUs (single-texture upload)
    private var fallbackMirror: UnsafeMutableRawPointer?
    private var fallbackMirrorCapacity: Int = 0
    private var fallbackDirtyRect: CGRect?
    private var fallbackTexture: MTLTexture?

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
        self.linearRowAlignment = max(16, mtlDevice.minimumLinearTextureAlignment(for: .bgra8Unorm))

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
        if let ptr = fallbackMirror {
            free(ptr)
            fallbackMirror = nil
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
        if !unchanged { self.drawableSize = size }
        let layer = self.metalLayer
        os_unfair_lock_unlock(&stateLock)

        guard !unchanged else { return }
        if let layer, layer.drawableSize != size {
            layer.drawableSize = size
        }
        requestRedraw()
    }

    /// Computes the exact integer-aligned pixel rectangle covering `dirty ∩ [0, width) × [0, height)`.
    /// Returns `nil` when `dirty` is disjoint from the framebuffer, non-finite, or has non-positive area.
    public static func clampDirtyRect(_ dirty: CGRect?, width: Int, height: Int) -> CGRect? {
        guard width > 0, height > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let dirty else { return bounds }
        guard !dirty.isNull, !dirty.isInfinite,
              dirty.origin.x.isFinite, dirty.origin.y.isFinite,
              dirty.size.width.isFinite, dirty.size.height.isFinite,
              dirty.size.width > 0, dirty.size.height > 0 else {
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

    /// Aligned bytes-per-row satisfying Metal's linear texture alignment requirement.
    public static func alignedLinearBytesPerRow(width: Int, alignment: Int) -> Int {
        let minRow = width * 4
        let align = max(4, alignment)
        let rem = minRow % align
        return rem == 0 ? minRow : (minRow + align - rem)
    }

    /// Copies only the dirty rectangle rows directly into Unified Memory (`MTLBuffer`-backed linear `MTLTexture`).
    /// On Apple Silicon UMA, `renderNextFrameOnRenderQueue` binds `sharedTexture` in O(1) with ZERO `tex.replace()`!
    public func updateFramebuffer(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        dirtyRect: CGRect?,
        commit: Bool = true
    ) {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return }
        let (totalSrcBytes, srcOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !srcOverflow, totalSrcBytes > 0 else { return }

        os_unfair_lock_lock(&stateLock)

        let sizeChanged = (width != framebufferWidth || height != framebufferHeight || bytesPerRow != framebufferStride)

        if device.hasUnifiedMemory {
            if sizeChanged || sharedBuffer == nil || sharedTexture == nil {
                let dstStride = Self.alignedLinearBytesPerRow(width: width, alignment: linearRowAlignment)
                let (bufBytes, dstOverflow) = dstStride.multipliedReportingOverflow(by: height)
                guard !dstOverflow,
                      let buf = device.makeBuffer(length: bufBytes, options: .storageModeShared) else {
                    os_unfair_lock_unlock(&stateLock)
                    return
                }
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: width,
                    height: height,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .shared
                guard let tex = buf.makeTexture(descriptor: desc, offset: 0, bytesPerRow: dstStride) else {
                    os_unfair_lock_unlock(&stateLock)
                    return
                }

                // Replacing `sharedBuffer`/`sharedTexture` is ARC-safe: any in-flight command buffer retains the previous texture.
                sharedBuffer = buf
                sharedTexture = tex
                sharedBufferBytesPerRow = dstStride
                framebufferWidth = width
                framebufferHeight = height
                framebufferStride = bytesPerRow
                Self.copyRect(
                    src: baseAddress, srcStride: bytesPerRow,
                    dst: buf.contents(), dstStride: dstStride,
                    x: 0, y: 0, w: width, h: height, fullWidth: width
                )
                hasPendingFrame = true
            } else if let buf = sharedBuffer {
                guard let rect = Self.clampDirtyRect(dirtyRect, width: width, height: height) else {
                    os_unfair_lock_unlock(&stateLock)
                    if commit { renderSignal.or(data: 1) }
                    return
                }
                Self.copyRect(
                    src: baseAddress, srcStride: bytesPerRow,
                    dst: buf.contents(), dstStride: sharedBufferBytesPerRow,
                    x: Int(rect.origin.x), y: Int(rect.origin.y),
                    w: Int(rect.size.width), h: Int(rect.size.height),
                    fullWidth: width
                )
                hasPendingFrame = true
            }
        } else {
            // Discrete GPU fallback
            if sizeChanged || fallbackMirror == nil || fallbackMirrorCapacity < totalSrcBytes {
                if let existing = fallbackMirror { free(existing) }
                guard let ptr = malloc(totalSrcBytes) else {
                    fallbackMirror = nil
                    fallbackMirrorCapacity = 0
                    framebufferWidth = 0
                    framebufferHeight = 0
                    framebufferStride = 0
                    os_unfair_lock_unlock(&stateLock)
                    return
                }
                fallbackMirror = ptr
                fallbackMirrorCapacity = totalSrcBytes
                framebufferWidth = width
                framebufferHeight = height
                framebufferStride = bytesPerRow
                memcpy(ptr, baseAddress, totalSrcBytes)
                fallbackDirtyRect = CGRect(x: 0, y: 0, width: width, height: height)
                hasPendingFrame = true
            } else if let dst = fallbackMirror {
                guard let rect = Self.clampDirtyRect(dirtyRect, width: width, height: height) else {
                    os_unfair_lock_unlock(&stateLock)
                    if commit { renderSignal.or(data: 1) }
                    return
                }
                Self.copyRect(
                    src: baseAddress, srcStride: bytesPerRow,
                    dst: dst, dstStride: bytesPerRow,
                    x: Int(rect.origin.x), y: Int(rect.origin.y),
                    w: Int(rect.size.width), h: Int(rect.size.height),
                    fullWidth: width
                )
                fallbackDirtyRect = fallbackDirtyRect.map { $0.union(rect) } ?? rect
                hasPendingFrame = true
            }
        }

        os_unfair_lock_unlock(&stateLock)

        if commit {
            renderSignal.or(data: 1)
        }
    }

    @inline(__always)
    private static func copyRect(
        src: UnsafeRawPointer,
        srcStride: Int,
        dst: UnsafeMutableRawPointer,
        dstStride: Int,
        x: Int,
        y: Int,
        w: Int,
        h: Int,
        fullWidth: Int
    ) {
        if x == 0 && w == fullWidth && srcStride == dstStride {
            let offset = y * srcStride
            memcpy(dst.advanced(by: offset), src.advanced(by: offset), h * srcStride)
        } else {
            let rowBytes = w * 4
            let xByteOffset = x * 4
            for row in 0..<h {
                let srcOffset = (y + row) * srcStride + xByteOffset
                let dstOffset = (y + row) * dstStride + xByteOffset
                memcpy(dst.advanced(by: dstOffset), src.advanced(by: srcOffset), rowBytes)
            }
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
        sharedBuffer = nil
        sharedTexture = nil
        fallbackDirtyRect = nil
        hasPendingFrame = false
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

    /// Returns the currently active zero-copy GPU texture in O(1) without performing any copy.
    /// Used by `renderNextFrameOnRenderQueue` and verified by unit/property tests.
    internal func snapshotActiveTextureForRender() -> MTLTexture? {
        os_unfair_lock_lock(&stateLock)
        defer { os_unfair_lock_unlock(&stateLock) }
        return sharedTexture
    }

    /// Reads a single BGRA pixel from the active GPU-visible backing store (for property-test pixel verification).
    internal func debugReadPixel(x: Int, y: Int) -> UInt32? {
        os_unfair_lock_lock(&stateLock)
        defer { os_unfair_lock_unlock(&stateLock) }
        guard x >= 0, y >= 0, x < framebufferWidth, y < framebufferHeight else { return nil }
        if let buf = sharedBuffer {
            let offset = y * sharedBufferBytesPerRow + x * 4
            return buf.contents().loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }
        if let ptr = fallbackMirror {
            let offset = y * framebufferStride + x * 4
            return ptr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }
        return nil
    }

    /// Converts a point in NSView coordinates (bottom-left origin) to remote RDP pixel coordinates (top-left origin).
    public func convertViewPointToRemote(_ pointInView: CGPoint, viewBounds: CGRect) -> CGPoint? {
        os_unfair_lock_lock(&stateLock)
        let texW = CGFloat(framebufferWidth)
        let texH = CGFloat(framebufferHeight)
        os_unfair_lock_unlock(&stateLock)

        guard texW > 0, texH > 0,
              viewBounds.width > 0, viewBounds.height > 0,
              viewBounds.origin.x.isFinite, viewBounds.origin.y.isFinite,
              pointInView.x.isFinite, pointInView.y.isFinite else {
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
        let originX = viewBounds.origin.x + (viewBounds.width - renderedWidth) * 0.5
        let originY = viewBounds.origin.y + (viewBounds.height - renderedHeight) * 0.5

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
        let umaTexture = sharedTexture
        let isUMA = device.hasUnifiedMemory
        os_unfair_lock_unlock(&stateLock)

        guard let layer, viewport.width > 0, viewport.height > 0 else { return }

        if inFlightSemaphore.wait(timeout: .now() + .milliseconds(32)) == .timedOut {
            return
        }

        // O(1) zero-copy texture bind on Apple Silicon UMA; fallback upload only on discrete GPUs.
        let activeTexture: MTLTexture?
        if isUMA {
            activeTexture = (width > 0 && height > 0) ? umaTexture : nil
        } else {
            activeTexture = uploadDiscreteFallbackTexture(expectedWidth: width, expectedHeight: height)
        }

        autoreleasepool {
            guard let drawable = layer.nextDrawable() else {
                inFlightSemaphore.signal()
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

            if let texture = activeTexture, texture.width > 0, texture.height > 0 {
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

    private func uploadDiscreteFallbackTexture(expectedWidth: Int, expectedHeight: Int) -> MTLTexture? {
        guard expectedWidth > 0, expectedHeight > 0 else { return nil }
        if fallbackTexture == nil || fallbackTexture?.width != expectedWidth || fallbackTexture?.height != expectedHeight {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: expectedWidth, height: expectedHeight, mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .managed
            fallbackTexture = device.makeTexture(descriptor: desc)
            os_unfair_lock_lock(&stateLock)
            fallbackDirtyRect = CGRect(x: 0, y: 0, width: framebufferWidth, height: framebufferHeight)
            os_unfair_lock_unlock(&stateLock)
        }
        os_unfair_lock_lock(&stateLock)
        defer { os_unfair_lock_unlock(&stateLock) }
        guard let tex = fallbackTexture, tex.width == framebufferWidth, tex.height == framebufferHeight,
              let base = fallbackMirror else {
            // Do NOT clear fallbackDirtyRect if dimensions raced!
            return fallbackTexture
        }
        if let rect = Self.clampDirtyRect(fallbackDirtyRect, width: framebufferWidth, height: framebufferHeight) {
            let x = Int(rect.origin.x), y = Int(rect.origin.y)
            let w = Int(rect.size.width), h = Int(rect.size.height)
            tex.replace(
                region: MTLRegionMake2D(x, y, w, h),
                mipmapLevel: 0,
                withBytes: base.advanced(by: y * framebufferStride + x * 4),
                bytesPerRow: framebufferStride
            )
            fallbackDirtyRect = nil
        }
        return tex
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
