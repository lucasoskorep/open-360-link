import AppKit
import Metal
import MetalKit
import Open360LinkVideoEngine
import SwiftUI

/// Thread-safe double-buffered display texture holder fed by `StudioViewModel` and drawn by `MTKView`.
public final class PreviewFrameBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var ring: [MTLTexture] = []
    private var writeIndex: Int = 0
    private var currentTexture: MTLTexture?
    private var currentAspect: CGFloat = 16.0 / 9.0
    private var isSingleChannel: Bool = false

    public init() {}

    /// Copies the latest GPU output texture into an internal ring slot to avoid tearing.
    public func publish(texture: MTLTexture, commandQueue: MTLCommandQueue) {
        let device = commandQueue.device
        let targetFormat: MTLPixelFormat = texture.pixelFormat
        let w = texture.width
        let h = texture.height

        lock.lock()
        let needsRebuild = ring.count != 2
            || ring[0].width != w
            || ring[0].height != h
            || ring[0].pixelFormat != targetFormat
        if needsRebuild {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: targetFormat,
                width: w,
                height: h,
                mipmapped: false
            )
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .private
            if let t0 = device.makeTexture(descriptor: desc),
               let t1 = device.makeTexture(descriptor: desc) {
                ring = [t0, t1]
                writeIndex = 0
            } else {
                currentTexture = texture
                currentAspect = h > 0 ? CGFloat(w) / CGFloat(h) : (16.0 / 9.0)
                isSingleChannel = Self.isGrayscaleFormat(targetFormat)
                lock.unlock()
                return
            }
        }
        let target = ring[writeIndex]
        let nextIndex = (writeIndex + 1) % ring.count
        lock.unlock()

        guard let cmd = commandQueue.makeCommandBuffer(),
              let blit = cmd.makeBlitCommandEncoder() else {
            return
        }
        blit.copy(from: texture, to: target)
        blit.endEncoding()
        cmd.commit()

        lock.lock()
        currentTexture = target
        writeIndex = nextIndex
        currentAspect = h > 0 ? CGFloat(w) / CGFloat(h) : (16.0 / 9.0)
        isSingleChannel = Self.isGrayscaleFormat(targetFormat)
        lock.unlock()
    }

    /// Directly exposes a pre-blitted ring texture without creating an extra blit command buffer.
    public func publishDirect(texture: MTLTexture) {
        let w = texture.width
        let h = texture.height
        let fmt = texture.pixelFormat
        lock.lock()
        currentTexture = texture
        currentAspect = h > 0 ? CGFloat(w) / CGFloat(h) : (16.0 / 9.0)
        isSingleChannel = Self.isGrayscaleFormat(fmt)
        lock.unlock()
    }

    public func clear() {
        lock.lock()
        currentTexture = nil
        ring = []
        writeIndex = 0
        lock.unlock()
    }

    public func snapshot() -> (texture: MTLTexture?, aspect: CGFloat, grayscale: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (currentTexture, currentAspect, isSingleChannel)
    }

    private static func isGrayscaleFormat(_ format: MTLPixelFormat) -> Bool {
        switch format {
        case .r8Unorm, .r16Float, .r32Float:
            return true
        default:
            return false
        }
    }
}

/// Live Metal aspect-fit preview surface with optional draggable vertical split-line overlay.
public struct MetalPreviewView: View {
    public let frameBuffer: PreviewFrameBuffer
    public let comparisonMode: PreviewComparisonMode
    @Binding public var splitPosition: Float
    public let leftLabel: String?
    public let rightLabel: String?

    @State private var isDraggingSplit = false

    public init(
        frameBuffer: PreviewFrameBuffer,
        comparisonMode: PreviewComparisonMode,
        splitPosition: Binding<Float>,
        leftLabel: String? = nil,
        rightLabel: String? = nil
    ) {
        self.frameBuffer = frameBuffer
        self.comparisonMode = comparisonMode
        self._splitPosition = splitPosition
        self.leftLabel = leftLabel
        self.rightLabel = rightLabel
    }

    private var showsSplitOverlay: Bool {
        comparisonMode == .splitRawVsProcessed || comparisonMode == .dualModelAB
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack {
                MetalTextureMTKView(frameBuffer: frameBuffer)

                if showsSplitOverlay {
                    let aspect = frameBuffer.snapshot().aspect
                    let imageRect = aspectFitRect(container: geo.size, aspect: aspect)
                    let clampedSplit = CGFloat(max(0.05, min(0.95, splitPosition)))
                    let dividerX = imageRect.minX + imageRect.width * clampedSplit

                    // Vertical divider line + grabber handle
                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(Color.white.opacity(0.9))
                            .frame(width: 2, height: max(0, imageRect.height))
                            .shadow(color: .black.opacity(0.6), radius: 2, x: 0, y: 0)
                            .position(x: dividerX, y: imageRect.midY)

                        ZStack {
                            Circle()
                                .fill(Color.black.opacity(0.75))
                                .frame(width: 28, height: 28)
                                .overlay(
                                    Circle()
                                        .stroke(Color.white.opacity(isDraggingSplit ? 1.0 : 0.75), lineWidth: 1.5)
                                )
                            Image(systemName: "arrow.left.and.right")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.white)
                        }
                        .position(x: dividerX, y: imageRect.midY)

                        if let leftLabel {
                            splitBadge(leftLabel)
                                .position(x: imageRect.minX + 68, y: imageRect.maxY - 22)
                        }
                        if let rightLabel {
                            splitBadge(rightLabel)
                                .position(x: imageRect.maxX - 68, y: imageRect.maxY - 22)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                isDraggingSplit = true
                                guard imageRect.width > 1 else { return }
                                let norm = (value.location.x - imageRect.minX) / imageRect.width
                                splitPosition = Float(max(0.05, min(0.95, norm)))
                            }
                            .onEnded { _ in
                                isDraggingSplit = false
                            }
                    )
                }
            }
        }
    }

    private func splitBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.black.opacity(0.65), in: Capsule())
    }

    private func aspectFitRect(container: CGSize, aspect: CGFloat) -> CGRect {
        guard container.width > 0, container.height > 0, aspect > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let containerAspect = container.width / container.height
        if containerAspect > aspect {
            let h = container.height
            let w = h * aspect
            return CGRect(x: (container.width - w) * 0.5, y: 0, width: w, height: h)
        } else {
            let w = container.width
            let h = w / aspect
            return CGRect(x: 0, y: (container.height - h) * 0.5, width: w, height: h)
        }
    }
}

private struct MetalTextureMTKView: NSViewRepresentable {
    let frameBuffer: PreviewFrameBuffer

    func makeCoordinator() -> Coordinator {
        Coordinator(frameBuffer: frameBuffer)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        let device = MTLCreateSystemDefaultDevice()
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.055, green: 0.059, blue: 0.071, alpha: 1.0)
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.preferredFramesPerSecond = 60
        if let device {
            context.coordinator.setup(device: device, pixelFormat: view.colorPixelFormat)
        }
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        // Drawing reads directly from `frameBuffer` on MTKView's display-link cadence.
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private let frameBuffer: PreviewFrameBuffer
        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?

        private struct PreviewUniforms {
            var scaleX: Float
            var scaleY: Float
            var isGrayscale: UInt32
            var pad: UInt32
        }

        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct VertexOut {
            float4 position [[position]];
            float2 uv;
        };

        struct PreviewUniforms {
            float scaleX;
            float scaleY;
            uint isGrayscale;
            uint pad;
        };

        vertex VertexOut previewVertex(uint vid [[vertex_id]], constant PreviewUniforms &u [[buffer(0)]]) {
            const float2 pos[4] = {
                float2(-1.0, -1.0),
                float2( 1.0, -1.0),
                float2(-1.0,  1.0),
                float2( 1.0,  1.0)
            };
            const float2 uv[4] = {
                float2(0.0, 1.0),
                float2(1.0, 1.0),
                float2(0.0, 0.0),
                float2(1.0, 0.0)
            };
            VertexOut out;
            out.position = float4(pos[vid].x * u.scaleX, pos[vid].y * u.scaleY, 0.0, 1.0);
            out.uv = uv[vid];
            return out;
        }

        fragment float4 previewFragment(
            VertexOut in [[stage_in]],
            texture2d<float, access::sample> tex [[texture(0)]],
            constant PreviewUniforms &u [[buffer(0)]]
        ) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float4 c = tex.sample(s, in.uv);
            if (u.isGrayscale != 0) {
                float v = clamp(c.r, 0.0, 1.0);
                return float4(v, v, v, 1.0);
            }
            return float4(clamp(c.rgb, 0.0, 1.0), 1.0);
        }
        """

        init(frameBuffer: PreviewFrameBuffer) {
            self.frameBuffer = frameBuffer
        }

        func setup(device: MTLDevice, pixelFormat: MTLPixelFormat) {
            commandQueue = device.makeCommandQueue()
            guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
                  let vFn = library.makeFunction(name: "previewVertex"),
                  let fFn = library.makeFunction(name: "previewFragment") else {
                return
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vFn
            desc.fragmentFunction = fFn
            desc.colorAttachments[0].pixelFormat = pixelFormat
            pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let drawable = view.currentDrawable,
                  let passDesc = view.currentRenderPassDescriptor,
                  let queue = commandQueue,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: passDesc) else {
                return
            }

            let snap = frameBuffer.snapshot()
            if let tex = snap.texture, let pso = pipelineState {
                let vw = max(1.0, Float(view.drawableSize.width))
                let vh = max(1.0, Float(view.drawableSize.height))
                let viewAspect = vw / vh
                let texAspect = max(0.01, Float(snap.aspect))
                var sx: Float = 1.0
                var sy: Float = 1.0
                if viewAspect > texAspect {
                    sx = texAspect / viewAspect
                } else {
                    sy = viewAspect / texAspect
                }
                var uniforms = PreviewUniforms(
                    scaleX: sx,
                    scaleY: sy,
                    isGrayscale: snap.grayscale ? 1 : 0,
                    pad: 0
                )
                enc.setRenderPipelineState(pso)
                enc.setVertexBytes(&uniforms, length: MemoryLayout<PreviewUniforms>.stride, index: 0)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<PreviewUniforms>.stride, index: 0)
                enc.setFragmentTexture(tex, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }

            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}
