import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation

/// Renders and caches sleek dark branded `IOSurface`-backed `CVPixelBuffer` standby frames
/// for each output resolution exposed by the virtual camera extension.
final class StandbyFrameRenderer {
    private var cache: [ResolutionKey: CVPixelBuffer] = [:]
    private let lock = NSLock()

    private struct ResolutionKey: Hashable {
        let width: Int
        let height: Int
    }

    func pixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let key = ResolutionKey(width: width, height: height)
        lock.lock()
        defer { lock.unlock() }
        if let existing = cache[key] {
            return existing
        }
        guard let rendered = renderFrame(width: width, height: height) else {
            return nil
        }
        cache[key] = rendered
        return rendered
    }

    func makeSampleBuffer(
        width: Int,
        height: Int,
        formatDescription: CMVideoFormatDescription,
        presentationTime: CMTime,
        frameDuration: CMTime
    ) -> CMSampleBuffer? {
        guard let buffer = pixelBuffer(width: width, height: height) else {
            return nil
        }
        var timing = CMSampleTimingInfo(
            duration: frameDuration,
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr else {
            return nil
        }
        return sampleBuffer
    }

    private func renderFrame(width: Int, height: Int) -> CVPixelBuffer? {
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            return nil
        }

        CVBufferSetAttachment(
            buffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            buffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            buffer,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            .shouldPropagate
        )

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
            return nil
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let w = CGFloat(width)
        let h = CGFloat(height)
        let scale = h / 1080.0
        let cx = w * 0.5
        let cy = h * 0.5

        // Background vertical dark gradient
        let bgColors = [
            CGColor(red: 0.055, green: 0.067, blue: 0.090, alpha: 1.0),
            CGColor(red: 0.035, green: 0.043, blue: 0.059, alpha: 1.0),
        ] as CFArray
        if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
            context.drawLinearGradient(
                bgGradient,
                start: CGPoint(x: 0, y: h),
                end: CGPoint(x: 0, y: 0),
                options: []
            )
        } else {
            context.setFillColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1.0)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }

        // Subtle emerald glow behind emblem
        let glowColors = [
            CGColor(red: 0.0, green: 0.85, blue: 0.44, alpha: 0.14),
            CGColor(red: 0.0, green: 0.85, blue: 0.44, alpha: 0.0),
        ] as CFArray
        if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
            context.drawRadialGradient(
                glow,
                startCenter: CGPoint(x: cx, y: cy + 56 * scale),
                startRadius: 10 * scale,
                endCenter: CGPoint(x: cx, y: cy + 56 * scale),
                endRadius: 340 * scale,
                options: []
            )
        }

        // Minimalist rounded badge frame
        let cardW = 760 * scale
        let cardH = 380 * scale
        let cardRect = CGRect(x: cx - cardW * 0.5, y: cy - cardH * 0.5, width: cardW, height: cardH)
        let cardPath = CGPath(
            roundedRect: cardRect,
            cornerWidth: 34 * scale,
            cornerHeight: 34 * scale,
            transform: nil
        )
        context.saveGState()
        context.addPath(cardPath)
        context.setFillColor(red: 0.082, green: 0.098, blue: 0.129, alpha: 0.82)
        context.fillPath()
        context.addPath(cardPath)
        context.setStrokeColor(red: 0.18, green: 0.22, blue: 0.28, alpha: 0.9)
        context.setLineWidth(2.0 * scale)
        context.strokePath()
        context.restoreGState()

        // Brand camera glyph (matches Open 360 Link geometric identity)
        let glyphCenter = CGPoint(x: cx, y: cy + 62 * scale)
        let headRect = CGRect(
            x: glyphCenter.x - 56 * scale,
            y: glyphCenter.y - 26 * scale,
            width: 112 * scale,
            height: 82 * scale
        )
        let headPath = CGPath(
            roundedRect: headRect,
            cornerWidth: 26 * scale,
            cornerHeight: 26 * scale,
            transform: nil
        )
        context.saveGState()
        context.addPath(headPath)
        context.setFillColor(red: 0.12, green: 0.145, blue: 0.196, alpha: 1.0)
        context.fillPath()
        context.addPath(headPath)
        context.setStrokeColor(red: 0.0, green: 0.85, blue: 0.44, alpha: 0.88)
        context.setLineWidth(4.5 * scale)
        context.strokePath()

        // Lens ring & center pupil
        let lensRadius = 23 * scale
        let lensCenter = CGPoint(x: glyphCenter.x, y: glyphCenter.y + 15 * scale)
        context.setFillColor(red: 0.04, green: 0.055, blue: 0.075, alpha: 1.0)
        context.fillEllipse(in: CGRect(
            x: lensCenter.x - lensRadius,
            y: lensCenter.y - lensRadius,
            width: lensRadius * 2,
            height: lensRadius * 2
        ))
        context.setStrokeColor(red: 0.0, green: 0.90, blue: 0.46, alpha: 0.95)
        context.setLineWidth(3.5 * scale)
        context.strokeEllipse(in: CGRect(
            x: lensCenter.x - lensRadius,
            y: lensCenter.y - lensRadius,
            width: lensRadius * 2,
            height: lensRadius * 2
        ))

        let coreRadius = 9 * scale
        context.setFillColor(red: 0.0, green: 0.90, blue: 0.46, alpha: 0.92)
        context.fillEllipse(in: CGRect(
            x: lensCenter.x - coreRadius,
            y: lensCenter.y - coreRadius,
            width: coreRadius * 2,
            height: coreRadius * 2
        ))

        // Neck & base bar
        let neckRect = CGRect(
            x: glyphCenter.x - 16 * scale,
            y: glyphCenter.y - 48 * scale,
            width: 32 * scale,
            height: 22 * scale
        )
        context.setFillColor(red: 0.14, green: 0.17, blue: 0.22, alpha: 1.0)
        context.fill(neckRect)

        let baseRect = CGRect(
            x: glyphCenter.x - 48 * scale,
            y: glyphCenter.y - 68 * scale,
            width: 96 * scale,
            height: 22 * scale
        )
        let basePath = CGPath(
            roundedRect: baseRect,
            cornerWidth: 11 * scale,
            cornerHeight: 11 * scale,
            transform: nil
        )
        context.addPath(basePath)
        context.setFillColor(red: 0.15, green: 0.18, blue: 0.24, alpha: 1.0)
        context.fillPath()
        context.addPath(basePath)
        context.setStrokeColor(red: 0.0, green: 0.85, blue: 0.44, alpha: 0.7)
        context.setLineWidth(2.8 * scale)
        context.strokePath()
        context.restoreGState()

        // Primary title text
        drawCenteredText(
            "Open 360 Link Studio — Standby",
            in: context,
            centerX: cx,
            baselineY: cy - 68 * scale,
            fontSize: 34 * scale,
            weight: 0.35,
            color: CGColor(red: 0.93, green: 0.95, blue: 0.98, alpha: 1.0)
        )

        // Subtle subtitle
        drawCenteredText(
            "Waiting for studio video feed",
            in: context,
            centerX: cx,
            baselineY: cy - 110 * scale,
            fontSize: 20 * scale,
            weight: 0.0,
            color: CGColor(red: 0.56, green: 0.62, blue: 0.70, alpha: 0.92)
        )

        // Subtle corner indicator
        let dotR = 6 * scale
        let dotCenter = CGPoint(x: cardRect.maxX - 36 * scale, y: cardRect.maxY - 34 * scale)
        context.setFillColor(red: 0.0, green: 0.85, blue: 0.44, alpha: 0.72)
        context.fillEllipse(in: CGRect(
            x: dotCenter.x - dotR,
            y: dotCenter.y - dotR,
            width: dotR * 2,
            height: dotR * 2
        ))

        return buffer
    }

    private func drawCenteredText(
        _ string: String,
        in context: CGContext,
        centerX: CGFloat,
        baselineY: CGFloat,
        fontSize: CGFloat,
        weight: CGFloat,
        color: CGColor
    ) {
        let traits: [CFString: Any] = [kCTFontWeightTrait: weight]
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontFamilyNameAttribute: ".AppleSystemUIFont",
            kCTFontTraitsAttribute: traits,
        ] as CFDictionary)
        let font = CTFontCreateWithFontDescriptor(descriptor, fontSize, nil)

        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let attrString = NSAttributedString(string: string, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attrString)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))

        context.saveGState()
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: centerX - width * 0.5, y: baselineY)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
