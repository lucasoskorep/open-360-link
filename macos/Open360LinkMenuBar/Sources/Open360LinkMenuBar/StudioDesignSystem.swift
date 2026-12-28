import AppKit
import ImageIO
import Open360LinkVideoEngine
import SwiftUI

// MARK: - Obsidian Pro Studio Palette

enum StudioTheme {
    static let canvasBG = Color(red: 0.039, green: 0.047, blue: 0.063)       // #0A0C10
    static let chromeBG = Color(red: 0.063, green: 0.075, blue: 0.102)       // #10131A
    static let cardBG = Color(red: 0.086, green: 0.106, blue: 0.141)         // #161B24
    static let elevatedBG = Color(red: 0.114, green: 0.137, blue: 0.184)     // #1D232F
    static let fieldBG = Color(red: 0.055, green: 0.067, blue: 0.090)        // #0E1117
    static let cardBorder = Color.white.opacity(0.08)
    static let strongBorder = Color.white.opacity(0.15)
    static let hairline = Color.white.opacity(0.08)

    static let brandEmerald = Color(red: 0.0, green: 0.851, blue: 0.439)     // #00D970
    static let brandCyan = Color(red: 0.133, green: 0.827, blue: 0.933)      // #22D3EE
    static let brandMagenta = Color(red: 0.957, green: 0.247, blue: 0.557)   // #F43F8E
    static let brandAmber = Color(red: 0.961, green: 0.620, blue: 0.043)     // #F59E0B
    static let brandRed = Color(red: 0.937, green: 0.267, blue: 0.267)       // #EF4444

    static let textPrimary = Color.white.opacity(0.94)
    static let textSecondary = Color.white.opacity(0.58)
    static let textMuted = Color.white.opacity(0.38)
}

// MARK: - Crisp Hairline Divider

struct StudioHairline: View {
    var vertical: Bool = false

    var body: some View {
        Rectangle()
            .fill(StudioTheme.hairline)
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

// MARK: - Status Badge

struct StudioStatusBadge: View {
    let text: String
    let color: Color
    var pulsing: Bool = false

    @State private var isPulsing = false

    var body: some View {
        HStack(spacing: 5) {
            ZStack {
                if pulsing {
                    Circle()
                        .fill(color.opacity(0.45))
                        .frame(width: 9, height: 9)
                        .scaleEffect(isPulsing ? 1.45 : 0.85)
                        .opacity(isPulsing ? 0.0 : 0.75)
                }
                Circle()
                    .fill(color)
                    .frame(width: 5.5, height: 5.5)
            }
            .frame(width: 9, height: 9)

            Text(text)
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .tracking(0.4)
                .foregroundColor(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(color.opacity(0.13), in: Capsule())
        .overlay(
            Capsule()
                .stroke(color.opacity(0.42), lineWidth: 1)
        )
        .onAppear {
            guard pulsing else { return }
            withAnimation(.easeInOut(duration: 1.25).repeatForever(autoreverses: false)) {
                isPulsing = true
            }
        }
    }
}

// MARK: - Pro Elevated Card

struct StudioProCard<Content: View>: View {
    struct Badge {
        let text: String
        let color: Color
        let pulsing: Bool

        init(_ text: String, color: Color, pulsing: Bool = false) {
            self.text = text
            self.color = color
            self.pulsing = pulsing
        }
    }

    let title: String
    let icon: String?
    let badge: Badge?
    let trailingLabel: String?
    let trailingAction: (() -> Void)?
    let content: Content

    init(
        title: String,
        icon: String? = nil,
        badge: Badge? = nil,
        trailingAction: (String, () -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.icon = icon
        self.badge = badge
        self.trailingLabel = trailingAction?.0
        self.trailingAction = trailingAction?.1
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(StudioTheme.textSecondary)
                }
                Text(title.uppercased())
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.85)
                    .foregroundColor(StudioTheme.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let badge {
                    StudioStatusBadge(text: badge.text, color: badge.color, pulsing: badge.pulsing)
                }

                if let trailingLabel, let trailingAction {
                    Button(trailingLabel, action: trailingAction)
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(StudioTheme.brandEmerald)
                }
            }

            content
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(StudioTheme.cardBG)
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.032), Color.clear],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(StudioTheme.cardBorder, lineWidth: 1)
        )
    }
}

// MARK: - Pro Slider Row

struct StudioProSliderRow: View {
    let title: String
    private let valueBinding: Binding<Double>
    private let range: ClosedRange<Double>
    private let step: Double?
    private let formattedValue: String
    private let accent: Color
    private let onCommit: (() -> Void)?

    init(
        title: String,
        value: Binding<Float>,
        range: ClosedRange<Float>,
        format: String,
        scale: Float = 1.0,
        accent: Color = StudioTheme.brandEmerald
    ) {
        self.title = title
        self.valueBinding = Binding<Double>(
            get: { Double(value.wrappedValue) },
            set: { value.wrappedValue = Float($0) }
        )
        self.range = Double(range.lowerBound)...Double(range.upperBound)
        self.step = nil
        self.formattedValue = String(format: format, value.wrappedValue * scale)
        self.accent = accent
        self.onCommit = nil
    }

    init(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double? = nil,
        valueText: String,
        accent: Color = StudioTheme.brandEmerald,
        onCommit: (() -> Void)? = nil
    ) {
        self.title = title
        self.valueBinding = value
        self.range = range
        self.step = step
        self.formattedValue = valueText
        self.accent = accent
        self.onCommit = onCommit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(StudioTheme.textPrimary.opacity(0.9))
                Spacer()
                Text(formattedValue)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(StudioTheme.fieldBG, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(StudioTheme.cardBorder, lineWidth: 1)
                    )
            }

            if let step {
                Slider(value: valueBinding, in: range, step: step) { editing in
                    if !editing {
                        onCommit?()
                    }
                }
                .controlSize(.small)
                .tint(accent)
            } else {
                Slider(value: valueBinding, in: range) { editing in
                    if !editing {
                        onCommit?()
                    }
                }
                .controlSize(.small)
                .tint(accent)
            }
        }
    }
}

// MARK: - Backdrop Thumbnail Async Cache & Visual Card

@MainActor
final class StudioBackdropThumbnailCache {
    static let shared = StudioBackdropThumbnailCache()

    private let cache = NSCache<NSURL, NSImage>()
    private var inFlight: Set<URL> = []

    private init() {
        cache.countLimit = 64
    }

    func cachedImage(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    func loadThumbnail(for url: URL, maxPixelSize: Int = 260) async -> NSImage? {
        if let existing = cache.object(forKey: url as NSURL) {
            return existing
        }
        guard !inFlight.contains(url) else {
            try? await Task.sleep(nanoseconds: 80_000_000)
            return cache.object(forKey: url as NSURL)
        }
        inFlight.insert(url)
        defer { inFlight.remove(url) }

        let cgImage: CGImage? = await Task.detached(priority: .utility) {
            let options: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
            ]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else {
                return nil
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary)
        }.value

        guard let cgImage else { return nil }
        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        cache.setObject(nsImage, forKey: url as NSURL)
        return nsImage
    }
}

struct StudioBackdropThumbCard: View {
    let url: URL
    let label: String
    let isSelected: Bool
    let isVideo: Bool
    var accent: Color = StudioTheme.brandEmerald
    let action: () -> Void

    @State private var thumbnail: NSImage?

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottomLeading) {
                if isVideo {
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.14, blue: 0.24),
                            Color(red: 0.07, green: 0.22, blue: 0.28),
                            Color(red: 0.13, green: 0.09, blue: 0.22),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .overlay(
                        ZStack {
                            Circle()
                                .fill(Color.black.opacity(0.42))
                                .frame(width: 26, height: 26)
                                .overlay(
                                    Circle()
                                        .stroke(StudioTheme.brandCyan.opacity(0.6), lineWidth: 1)
                                )
                            Image(systemName: "play.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.white)
                                .offset(x: 1)
                        }
                        .offset(y: -6)
                    )
                } else if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [StudioTheme.elevatedBG, StudioTheme.fieldBG],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .overlay(
                        Image(systemName: "photo")
                            .font(.system(size: 14))
                            .foregroundColor(StudioTheme.textMuted)
                            .offset(y: -6)
                    )
                }

                // Bottom legibility scrim
                LinearGradient(
                    colors: [Color.clear, Color.black.opacity(0.84)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                // Top badges
                VStack {
                    HStack(spacing: 4) {
                        if isVideo {
                            Text("LOOP")
                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                .tracking(0.5)
                                .foregroundColor(StudioTheme.brandCyan)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.black.opacity(0.65), in: Capsule())
                        }
                        Spacer()
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(accent)
                                .background(Circle().fill(Color.black.opacity(0.75)))
                        }
                    }
                    .padding(5)
                    Spacer()
                }

                Text(label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 5)
            }
            .frame(height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isSelected ? accent : StudioTheme.cardBorder, lineWidth: isSelected ? 1.75 : 1)
            )
            .shadow(color: isSelected ? accent.opacity(0.32) : .clear, radius: 6, x: 0, y: 0)
        }
        .buttonStyle(.plain)
        .help(url.lastPathComponent)
        .task(id: url) {
            guard !isVideo else { return }
            if let cached = StudioBackdropThumbnailCache.shared.cachedImage(for: url) {
                thumbnail = cached
            } else {
                thumbnail = await StudioBackdropThumbnailCache.shared.loadThumbnail(for: url)
            }
        }
    }
}

// MARK: - Creative FX Palette Swatch Bar

struct StudioPaletteSwatchBar: View {
    let palette: CreativeFXPalette
    var height: CGFloat = 10

    static func colors(for palette: CreativeFXPalette) -> [Color] {
        switch palette {
        case .cyberpunkSpectrum:
            return [
                Color(red: 0.13, green: 0.83, blue: 0.93),
                Color(red: 0.42, green: 0.38, blue: 0.96),
                Color(red: 0.96, green: 0.25, blue: 0.56),
                Color(red: 0.98, green: 0.68, blue: 0.14),
            ]
        case .electricCyanPink:
            return [
                Color(red: 0.02, green: 0.78, blue: 0.92),
                Color(red: 0.22, green: 0.86, blue: 0.98),
                Color(red: 0.96, green: 0.25, blue: 0.56),
                Color(red: 1.0, green: 0.45, blue: 0.72),
            ]
        case .goldFire:
            return [
                Color(red: 0.99, green: 0.84, blue: 0.24),
                Color(red: 0.98, green: 0.52, blue: 0.10),
                Color(red: 0.92, green: 0.22, blue: 0.16),
                Color(red: 0.58, green: 0.08, blue: 0.12),
            ]
        case .thermalPredator:
            return [
                Color(red: 0.11, green: 0.26, blue: 0.88),
                Color(red: 0.58, green: 0.16, blue: 0.86),
                Color(red: 0.95, green: 0.22, blue: 0.20),
                Color(red: 0.99, green: 0.88, blue: 0.24),
            ]
        case .matrixEmerald:
            return [
                Color(red: 0.04, green: 0.34, blue: 0.22),
                Color(red: 0.0, green: 0.85, blue: 0.44),
                Color(red: 0.22, green: 0.96, blue: 0.62),
                Color(red: 0.72, green: 1.0, blue: 0.82),
            ]
        case .vaporwave:
            return [
                Color(red: 0.54, green: 0.32, blue: 0.96),
                Color(red: 0.95, green: 0.35, blue: 0.76),
                Color(red: 0.18, green: 0.85, blue: 0.78),
                Color(red: 0.48, green: 0.94, blue: 0.98),
            ]
        }
    }

    var body: some View {
        LinearGradient(
            colors: Self.colors(for: palette),
            startPoint: .leading,
            endPoint: .trailing
        )
        .frame(height: height)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.22), lineWidth: 0.75)
        )
    }
}

// MARK: - Preset Tile Card

struct StudioPresetTile: View {
    let title: String
    let subtitle: String
    let accent: Color
    let isActive: Bool
    let isDisabled: Bool
    let helpText: String
    let action: () -> Void

    init(
        title: String,
        subtitle: String,
        accent: Color = StudioTheme.brandEmerald,
        isActive: Bool,
        isDisabled: Bool = false,
        helpText: String,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.accent = accent
        self.isActive = isActive
        self.isDisabled = isDisabled
        self.helpText = helpText
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(isActive ? accent : accent.opacity(0.55))
                        .frame(width: 6, height: 6)
                        .shadow(color: isActive ? accent.opacity(0.7) : .clear, radius: 4)
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(isActive ? .white : StudioTheme.textPrimary.opacity(0.9))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }

                Text(subtitle)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(isActive ? accent.opacity(0.95) : StudioTheme.textMuted)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? accent.opacity(0.14) : StudioTheme.elevatedBG.opacity(0.7))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isActive ? accent.opacity(0.75) : StudioTheme.cardBorder, lineWidth: isActive ? 1.25 : 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.42 : 1.0)
        .help(helpText)
    }
}

// MARK: - Tactile PTZ Hardware D-Pad

/// Press-and-hold directional button that starts relative gimbal motion on mouse-down and stops on release.
struct HoldPTZButton: View {
    let symbol: String
    let onStart: () -> Void
    let onStop: () -> Void
    @State private var isPressed = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(isPressed ? StudioTheme.brandEmerald : StudioTheme.textPrimary)
            .frame(width: 30, height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isPressed ? StudioTheme.brandEmerald.opacity(0.24) : StudioTheme.elevatedBG)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(isPressed ? StudioTheme.brandEmerald.opacity(0.8) : StudioTheme.cardBorder, lineWidth: 1)
            )
            .scaleEffect(isPressed ? 0.94 : 1.0)
            .animation(.easeOut(duration: 0.08), value: isPressed)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isPressed {
                            isPressed = true
                            onStart()
                        }
                    }
                    .onEnded { _ in
                        isPressed = false
                        onStop()
                    }
            )
    }
}

struct StudioTactilePTZPad: View {
    let onMoveStart: (Int, Int) -> Void
    let onMoveStop: () -> Void
    let onHome: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            HoldPTZButton(
                symbol: "chevron.up",
                onStart: { onMoveStart(0, -1) },
                onStop: onMoveStop
            )
            HStack(spacing: 4) {
                HoldPTZButton(
                    symbol: "chevron.left",
                    onStart: { onMoveStart(-1, 0) },
                    onStop: onMoveStop
                )
                Button(action: onHome) {
                    Image(systemName: "scope")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(StudioTheme.brandEmerald)
                        .frame(width: 30, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(StudioTheme.brandEmerald.opacity(0.14))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(StudioTheme.brandEmerald.opacity(0.45), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Center Gimbal & 1x Zoom")
                HoldPTZButton(
                    symbol: "chevron.right",
                    onStart: { onMoveStart(1, 0) },
                    onStop: onMoveStop
                )
            }
            HoldPTZButton(
                symbol: "chevron.down",
                onStart: { onMoveStart(0, 1) },
                onStop: onMoveStop
            )
        }
        .padding(7)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(StudioTheme.fieldBG)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(StudioTheme.cardBorder, lineWidth: 1)
        )
    }
}
