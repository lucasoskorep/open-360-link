import AppKit
import CoreGraphics
import CoreText
import Foundation
import Metal
import WebKit

/// Renders either high-DPI CoreText 3D Broadcast Typography OR a transparent offscreen `WKWebView`
/// (e.g. StreamElements / Twitch / Kick browser alert source) into a Metal `.bgra8Unorm` texture
/// that `MetalVideoPipeline` composites *behind* the subject's silhouette (`over(fg, over(overlay, bg))`).
public final class BehindSubjectOverlayRenderer: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedTexture: MTLTexture?
    private var cachedSignature: String = ""

    // Web overlay state (driven on MainActor)
    private var webView: WKWebView?
    private var webHostWindow: NSWindow?
    private var activeWebURL: String = ""
    private var webTimer: Timer?
    private var isCapturingSnapshot = false
    private var webDevice: MTLDevice?

    public init() {}

    deinit {
        stopWebOverlay()
    }

    /// Returns the latest transparent `.bgra8Unorm` overlay texture for the current config (or `nil` if disabled).
    public func currentTexture(
        device: MTLDevice,
        width: Int,
        height: Int,
        config: VideoPipelineConfig
    ) -> MTLTexture? {
        switch config.behindOverlayMode {
        case .off:
            stopWebOverlay()
            lock.lock()
            cachedTexture = nil
            cachedSignature = ""
            lock.unlock()
            return nil

        case .broadcastTitle:
            stopWebOverlay()
            let title = config.behindOverlayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle = config.behindOverlaySubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty || !subtitle.isEmpty else { return nil }
            let sig = "title|\(width)x\(height)|\(title)|\(subtitle)|\(config.creativeFXPalette.rawValue)|\(Int(config.behindOverlayVerticalPos * 100))|\(Int(config.behindOverlayScale * 100))"
            lock.lock()
            if cachedSignature == sig, let tex = cachedTexture {
                lock.unlock()
                return tex
            }
            lock.unlock()

            if let tex = renderBroadcastTitleTexture(
                device: device,
                width: width,
                height: height,
                title: title,
                subtitle: subtitle,
                palette: config.creativeFXPalette,
                verticalPos: config.behindOverlayVerticalPos,
                scale: config.behindOverlayScale
            ) {
                lock.lock()
                cachedTexture = tex
                cachedSignature = sig
                lock.unlock()
                return tex
            }
            return nil

        case .webURL:
            let trimmed = config.behindOverlayURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, URL(string: trimmed) != nil else {
                stopWebOverlay()
                return nil
            }
            ensureWebOverlayRunning(urlString: trimmed, device: device, width: width, height: height)
            lock.lock()
            let tex = cachedTexture
            lock.unlock()
            return tex
        }
    }

    public func stopWebOverlay() {
        lock.lock()
        let needsStop = (webView != nil || webTimer != nil)
        activeWebURL = ""
        lock.unlock()
        guard needsStop else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.webTimer?.invalidate()
            self.webTimer = nil
            self.webView?.stopLoading()
            self.webView = nil
            self.webHostWindow?.orderOut(nil)
            self.webHostWindow = nil
            self.isCapturingSnapshot = false
        }
    }

    // MARK: - CoreText High-DPI Broadcast Title Renderer

    private func renderBroadcastTitleTexture(
        device: MTLDevice,
        width: Int,
        height: Int,
        title: String,
        subtitle: String,
        palette: CreativeFXPalette,
        verticalPos: Float,
        scale: Float
    ) -> MTLTexture? {
        let w = max(64, width)
        let h = max(64, height)
        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)

        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let renderedOK: Bool = pixels.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: cs,
                      bitmapInfo: bitmapInfo
                  ) else { return false }

            // Flip Y so y=0 is top (matches Metal texture coordinates)
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            let (accentA, accentB) = Self.paletteCGColors(palette)
            let clampedScale = CGFloat(max(0.45, min(1.8, scale)))
            let baseTitleSize = CGFloat(h) * 0.165 * clampedScale
            let baseSubSize = CGFloat(h) * 0.042 * clampedScale
            let centerY = CGFloat(max(0.12, min(0.88, verticalPos))) * CGFloat(h)

            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx

            // Draw glowing accent bar behind title
            let titleFont = NSFont.systemFont(ofSize: baseTitleSize, weight: .black)
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            let titleShadow = NSShadow()
            titleShadow.shadowColor = NSColor(cgColor: accentA)?.withAlphaComponent(0.75)
            titleShadow.shadowBlurRadius = baseTitleSize * 0.18
            titleShadow.shadowOffset = NSSize(width: 0, height: 0)

            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: titleFont,
                .foregroundColor: NSColor.white,
                .strokeColor: NSColor(cgColor: accentB) ?? NSColor.cyan,
                .strokeWidth: -2.2,
                .paragraphStyle: para,
                .shadow: titleShadow,
                .kern: baseTitleSize * 0.04,
            ]
            let titleStr = NSAttributedString(string: title, attributes: titleAttrs)
            let titleRect = CGRect(
                x: CGFloat(w) * 0.04,
                y: centerY - baseTitleSize * 0.62,
                width: CGFloat(w) * 0.92,
                height: baseTitleSize * 1.35
            )
            titleStr.draw(in: titleRect)

            if !subtitle.isEmpty {
                let subFont = NSFont.systemFont(ofSize: baseSubSize, weight: .bold)
                let subShadow = NSShadow()
                subShadow.shadowColor = NSColor.black.withAlphaComponent(0.75)
                subShadow.shadowBlurRadius = 10
                let subAttrs: [NSAttributedString.Key: Any] = [
                    .font: subFont,
                    .foregroundColor: NSColor(cgColor: accentA) ?? NSColor.cyan,
                    .paragraphStyle: para,
                    .shadow: subShadow,
                    .kern: baseSubSize * 0.18,
                ]
                let subStr = NSAttributedString(string: subtitle, attributes: subAttrs)
                let subRect = CGRect(
                    x: CGFloat(w) * 0.08,
                    y: centerY + baseTitleSize * 0.56,
                    width: CGFloat(w) * 0.84,
                    height: baseSubSize * 1.6
                )
                subStr.draw(in: subRect)
            }

            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard renderedOK else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        pixels.withUnsafeBytes { raw in
            tex.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: bytesPerRow
            )
        }
        return tex
    }

    private static func paletteCGColors(_ palette: CreativeFXPalette) -> (CGColor, CGColor) {
        switch palette {
        case .cyberpunkSpectrum:
            return (CGColor(red: 0.0, green: 0.95, blue: 1.0, alpha: 1), CGColor(red: 1.0, green: 0.15, blue: 0.68, alpha: 1))
        case .electricCyanPink:
            return (CGColor(red: 0.02, green: 0.96, blue: 1.0, alpha: 1), CGColor(red: 1.0, green: 0.12, blue: 0.72, alpha: 1))
        case .goldFire:
            return (CGColor(red: 1.0, green: 0.78, blue: 0.12, alpha: 1), CGColor(red: 1.0, green: 0.30, blue: 0.05, alpha: 1))
        case .thermalPredator:
            return (CGColor(red: 1.0, green: 0.64, blue: 0.04, alpha: 1), CGColor(red: 0.88, green: 0.12, blue: 0.38, alpha: 1))
        case .matrixEmerald:
            return (CGColor(red: 0.0, green: 0.95, blue: 0.48, alpha: 1), CGColor(red: 0.70, green: 1.0, blue: 0.82, alpha: 1))
        case .vaporwave:
            return (CGColor(red: 0.05, green: 0.88, blue: 0.82, alpha: 1), CGColor(red: 0.68, green: 0.25, blue: 1.0, alpha: 1))
        }
    }

    // MARK: - Transparent Offscreen WKWebView Overlay (StreamElements / Twitch / Kick URLs)

    private func ensureWebOverlayRunning(urlString: String, device: MTLDevice, width: Int, height: Int) {
        lock.lock()
        let alreadySame = (activeWebURL == urlString && webView != nil)
        if !alreadySame {
            activeWebURL = urlString
            webDevice = device
        }
        lock.unlock()
        guard !alreadySame else { return }

        let targetW = min(1920, max(640, width))
        let targetH = min(1080, max(360, height))

        DispatchQueue.main.async { [weak self] in
            guard let self, let url = URL(string: urlString) else { return }

            if self.webView == nil {
                let cfg = WKWebViewConfiguration()
                cfg.mediaTypesRequiringUserActionForPlayback = []
                let view = WKWebView(frame: NSRect(x: 0, y: 0, width: targetW, height: targetH), configuration: cfg)
                view.setValue(false, forKey: "drawsBackground")

                // Offscreen borderless window so WebKit compositor actively renders CSS animations & alerts
                let win = NSWindow(
                    contentRect: NSRect(x: -10000, y: -10000, width: targetW, height: targetH),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                win.isOpaque = false
                win.backgroundColor = .clear
                win.hasShadow = false
                win.ignoresMouseEvents = true
                win.contentView = view
                win.orderBack(nil)

                self.webHostWindow = win
                self.webView = view
            }

            self.webView?.load(URLRequest(url: url))
            self.webTimer?.invalidate()
            self.webTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
                self?.captureWebSnapshot()
            }
        }
    }

    private func captureWebSnapshot() {
        guard !isCapturingSnapshot, let view = webView else { return }
        isCapturingSnapshot = true
        let cfg = WKSnapshotConfiguration()
        cfg.rect = view.bounds
        cfg.afterScreenUpdates = false
        view.takeSnapshot(with: cfg) { [weak self] image, _ in
            guard let self else { return }
            self.isCapturingSnapshot = false
            guard let image,
                  let cgImg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }

            self.lock.lock()
            let dev = self.webDevice
            self.lock.unlock()
            guard let device = dev else { return }

            let w = cgImg.width
            let h = cgImg.height
            guard w > 0 && h > 0 else { return }
            let bytesPerRow = w * 4
            var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
            let cs = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let ok: Bool = pixels.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: w,
                          height: h,
                          bitsPerComponent: 8,
                          bytesPerRow: bytesPerRow,
                          space: cs,
                          bitmapInfo: bitmapInfo
                      ) else { return false }
                ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return }

            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return }
            pixels.withUnsafeBytes { raw in
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: bytesPerRow)
            }
            self.lock.lock()
            self.cachedTexture = tex
            self.lock.unlock()
        }
    }
}
