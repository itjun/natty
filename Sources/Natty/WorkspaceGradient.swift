import SwiftUI

enum WorkspaceGradient: String, CaseIterable, Identifiable {
    case upperLeft = "A"
    case corners = "B"
    case diagonal = "E"
    case canopy = "F1"
    case arcs = "F2"
    case curtain = "F3"
    case topMist = "S1"
    case bottomGround = "S2"
    case sidebarDiffusion = "S3"
    case upperRight = "C1"
    case warmWhisper = "C3"
    case airyDiagonal = "C4"
    case twinHorizon = "V1"
    case cornerCanopy = "V3"
    case gentleDome = "V4"
    case solid

    private static let legacyKey = "appearance.gradientStyle"

    static func storageKey(isDark: Bool) -> String {
        legacyKey + (isDark ? ".dark" : ".light")
    }

    static func defaultStyle(isDark: Bool) -> WorkspaceGradient {
        isDark ? .gentleDome : .topMist
    }

    /// 旧版明确选过的渐变（包括纯色）同时作为两套外观的初值。保留旧键供旧版本回退。
    static func migrateIfNeeded(defaults: UserDefaults = .standard) {
        guard let raw = defaults.string(forKey: legacyKey), WorkspaceGradient(rawValue: raw) != nil else { return }
        for isDark in [false, true] {
            let key = storageKey(isDark: isDark)
            if defaults.object(forKey: key) == nil { defaults.set(raw, forKey: key) }
        }
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .upperLeft: String(localized: "Upper Left Glow")
        case .corners: String(localized: "Opposite Corners")
        case .diagonal: String(localized: "Diagonal Light")
        case .canopy: String(localized: "Top Canopy")
        case .arcs: String(localized: "Bottom Arcs")
        case .curtain: String(localized: "Right Curtain")
        case .topMist: String(localized: "Top Mist")
        case .bottomGround: String(localized: "Bottom Ground")
        case .sidebarDiffusion: String(localized: "Sidebar Diffusion")
        case .upperRight: String(localized: "Upper Right Wash")
        case .warmWhisper: String(localized: "Warm Whisper")
        case .airyDiagonal: String(localized: "Airy Diagonal Mist")
        case .twinHorizon: String(localized: "Twin Horizon Veil")
        case .cornerCanopy: String(localized: "Corner Canopy")
        case .gentleDome: String(localized: "Gentle Dome")
        case .solid: String(localized: "Solid Color")
        }
    }
}

/// 共享设置随窗口外观切换，切换本身不写偏好，也不重建工作区。
@MainActor
@propertyWrapper
struct WorkspaceGradientPreference: DynamicProperty {
    @ObservedObject private var appearance = AppearanceDriver.shared
    @AppStorage(WorkspaceGradient.storageKey(isDark: false)) private var light = WorkspaceGradient.defaultStyle(isDark: false)
    @AppStorage(WorkspaceGradient.storageKey(isDark: true)) private var dark = WorkspaceGradient.defaultStyle(isDark: true)

    var projectedValue: Binding<WorkspaceGradient> { appearance.isDark ? $dark : $light }
    var wrappedValue: WorkspaceGradient {
        get { appearance.isDark ? dark : light }
        nonmutating set { projectedValue.wrappedValue = newValue }
    }
}

extension EnvironmentValues {
    /// 只有铺设了整窗背景的容器才传入渐变，其他原生宿主保留实色。
    @Entry var workspaceGradientStyle: WorkspaceGradient = .solid
}

extension WindowChrome {
    /// 共享半透明衬色，纯色模式由各控件保留原底色。
    func gradientControlFill(for style: WorkspaceGradient, isFocused: Bool = false) -> Color? {
        guard style != .solid else { return nil }
        return isFocused ? accent.opacity(0.14) : text.opacity(isDark ? 0.06 : 0.045)
    }
}

/// 主窗口和主题缩略图都用整张画布的相对坐标，分屏和侧栏不参与定位。
struct WorkspaceGradientLayer: View {
    let colors: TerminalThemeColors
    let style: WorkspaceGradient

    var body: some View {
        switch style {
        case .solid:
            EmptyView()
        case .upperLeft, .corners, .diagonal:
            let tones = GradientPalette(colors).lights
            Canvas { context, size in
                context.scaleBy(x: size.width, y: size.height)
                let bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
                func glow(_ color: Color, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, mid: CGFloat) {
                    var layer = context
                    layer.scaleBy(x: width, y: height)
                    let stops = Gradient(stops: [
                        .init(color: color, location: 0),
                        .init(color: color.opacity(0.47), location: mid),
                        .init(color: color.opacity(0), location: 1)
                    ])
                    layer.fill(Path(CGRect(x: 0, y: 0, width: 1 / width, height: 1 / height)),
                               with: .radialGradient(stops, center: CGPoint(x: x / width, y: y / height),
                                                     startRadius: 0, endRadius: 1))
                }
                switch style {
                case .upperLeft:
                    glow(tones.main, x: 0.12, y: -0.29, width: 0.82, height: 0.75, mid: 0.38)
                    glow(tones.cool, x: -0.03, y: -0.06, width: 0.79, height: 1.07, mid: 0.39)
                case .corners:
                    glow(tones.accent, x: -0.03, y: 1.05, width: 0.70, height: 0.80, mid: 0.40)
                    glow(tones.cool, x: 1.02, y: -0.05, width: 0.63, height: 0.78, mid: 0.43)
                case .diagonal:
                    let band = Gradient(stops: [
                        .init(color: tones.main.opacity(0), location: 0.12),
                        .init(color: tones.main.opacity(0.16), location: 0.25),
                        .init(color: tones.cool.opacity(0.71), location: 0.44),
                        .init(color: tones.accent.opacity(0.62), location: 0.55),
                        .init(color: tones.accent.opacity(0.14), location: 0.71),
                        .init(color: tones.accent.opacity(0), location: 0.87)
                    ])
                    context.fill(Path(bounds), with: .linearGradient(band, startPoint: .zero, endPoint: CGPoint(x: 1, y: 1)))
                default: break
                }
            }
            .opacity(0.75)
        case .canopy, .arcs, .curtain:
            if let texture = GradientTexture.image(colors: colors, style: style) {
                Image(decorative: texture, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .opacity(0.42)
            }
        case .topMist, .bottomGround, .sidebarDiffusion, .upperRight, .warmWhisper,
             .airyDiagonal, .twinHorizon, .cornerCanopy, .gentleDome:
            if let texture = GradientTexture.image(colors: colors, style: style) {
                Image(decorative: texture, scale: 1)
                    .resizable()
                    .interpolation(.high)
            }
        }
    }
}

private struct GradientPalette {
    let base: RGBColor
    let text: RGBColor
    let primary: RGBColor
    let ansi: [RGBColor]
    let isDark: Bool
    let isChromatic: Bool

    init(_ colors: TerminalThemeColors) {
        base = RGBColor(ghosttyHex: colors.background)!
        text = RGBColor(ghosttyHex: colors.foreground)!
        isDark = colors.isDark
        let seed = colors.themeSeed
        isChromatic = seed.isChromatic
        let neutral = base.relativeLuminance > 0.179 ? 0.0 : 1.0
        primary = seed.isChromatic ? seed.color : RGBColor(red: neutral, green: neutral, blue: neutral)
        ansi = colors.ansi.map { RGBColor(ghosttyHex: $0)! }
    }

    /// 对比度不足时向底色回退，低对比度主题也限制相对损失。
    private func limited(_ color: RGBColor, fraction: Double) -> RGBColor {
        let minimum = min(4.5, base.contrastRatio(with: text) * fraction)
        var amount = 1.0
        while amount > 0.025 {
            let next = base.mixed(with: color, amount: amount)
            if next.contrastRatio(with: text) >= minimum { return next }
            amount *= 0.8
        }
        return base
    }

    var lights: (main: Color, cool: Color, accent: Color) {
        func edge(_ source: RGBColor, limit: Double) -> Color {
            let distance = max(abs(base.red - source.red), abs(base.green - source.green), abs(base.blue - source.blue))
            let amount = min(0.34, limit / max(1, 255 * distance))
            return limited(base.mixed(with: source, amount: amount), fraction: 0.92).color
        }
        func companion(_ index: Int) -> RGBColor {
            isChromatic && ansi[index].hsv.saturation > 0.15 ? ansi[index] : primary
        }
        return (edge(primary, limit: isDark ? 31 : 38),
                edge(primary.mixed(with: companion(6), amount: 0.77), limit: isDark ? 35 : 46),
                edge(primary.mixed(with: companion(5), amount: 0.79), limit: isDark ? 36 : 48))
    }

    /// 按实际色相挑相邻色，避免把灰色或赭色槽位直接当成青色。
    var aurora: [RGBColor] {
        let center = min(245, max(185, primary.hsv.hue * 360))
        func distance(_ a: Double, _ b: Double) -> Double { min(abs(a - b), 360 - abs(a - b)) }
        let candidates = ansi.map(\.hsv).filter {
            $0.saturation > 0.18 && $0.value >= 50.0 / 255 && distance($0.hue * 360, center) <= 87
        }
        var chosen: [Double] = []
        for aim in [center - 58, center + 30, center - 18] {
            func score(_ hue: Double) -> Double {
                chosen.reduce(distance(hue, aim)) { $0 + max(0, 24 - distance(hue, $1)) }
            }
            let best = candidates.map { $0.hue * 360 }.min { score($0) < score($1) }
            chosen.append(best ?? primary.hsv.hue * 360)
        }
        return [chosen[0], chosen[2], chosen[1]].map { hue in
            let source = RGBColor(hue: hue / 360, saturation: 1, value: 1)
            func channel(_ original: Double, _ value: Double) -> Double {
                let weight = isChromatic ? 0.07 + 0.93 * (isDark ? value : 1 - value) : 0.34
                return min(1, max(0, original + weight * (isDark ? 34 : -61) / 255))
            }
            let tint = RGBColor(red: channel(base.red, source.red), green: channel(base.green, source.green),
                                blue: channel(base.blue, source.blue))
            return limited(tint, fraction: 0.94)
        }
    }

    struct SoftTones {
        let main: RGBColor
        let cool: RGBColor
        let violet: RGBColor
        let leaf: RGBColor
        let warm: RGBColor
        let rose: RGBColor
    }

    /// 柔和护眼色板：从主题 ANSI 槽位提取相邻与点缀色，并限制最大通道偏移和文字对比度。
    func soft(chrome: WindowChrome) -> SoftTones {
        // 终端前景保留主题原色，设置页和侧栏还会在同一背景上绘制这些文字。
        let inks = [text] + [chrome.text, chrome.secondary, chrome.accent].map { color in
            let rgb = NSColor(color).usingColorSpace(.sRGB)!
            return RGBColor(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent)
        }
        let isLightText = text.relativeLuminance > base.relativeLuminance
        let limits = inks.map { ink in
            let contrast = base.contrastRatio(with: ink)
            // 临界灰底上，若界面与终端文字一黑一白，优先保证终端正文。
            let isOpposite = (ink.relativeLuminance > base.relativeLuminance) != isLightText
            if contrast < 4.5 || isOpposite { return min(4.5, contrast * 0.93) }
            return min(4.55, contrast)
        }
        func isReadable(_ color: RGBColor) -> Bool {
            zip(inks, limits).allSatisfy { ink, minimum in color.contrastRatio(with: ink) >= minimum }
        }
        // 同一纹理的色调统一明暗方向，避免临界主题上相互抵消成纯色。
        func neutralShift(_ amount: Double) -> RGBColor {
            RGBColor(red: min(1, max(0, base.red + amount)), green: min(1, max(0, base.green + amount)),
                     blue: min(1, max(0, base.blue + amount)))
        }
        let step = (isDark ? 8.0 : -8.0) / 255
        let headroom = isDark ? max(base.red, base.green, base.blue) : 1 - min(base.red, base.green, base.blue)
        let isReversed = headroom >= 5 / 255 && !isReadable(neutralShift(step)) && isReadable(neutralShift(-step / 2))
        let isBrighter = isDark != isReversed

        func pickSlot(_ indices: [Int], fallbackShift: Double) -> RGBColor {
            guard isChromatic else { return primary }
            for index in indices where index < ansi.count {
                let hsv = ansi[index].hsv
                if hsv.saturation > 0.20 && hsv.value > 0.22 { return ansi[index] }
            }
            let p = primary.hsv
            return RGBColor(hue: p.hue + fallbackShift, saturation: max(0.5, p.saturation), value: 0.9)
        }
        func softTone(_ source: RGBColor, shiftDark: Double, shiftLight: Double) -> RGBColor {
            let hsv = source.hsv
            let pure = RGBColor(hue: hsv.hue, saturation: min(0.92, max(0.55, hsv.saturation)), value: 1)
            let shift = (isDark ? shiftDark : shiftLight) * (isReversed ? 0.6 : 1)
            func channel(_ original: Double, _ value: Double, _ amount: Double) -> Double {
                let weight = isBrighter ? value : 1 - value
                let tint = isReversed ? 0.35 + 0.65 * weight : weight
                return min(1, max(0, original + amount * (isChromatic ? tint : 1)))
            }
            for level in stride(from: Int(shift), through: 1, by: -1) {
                let amount = Double(isBrighter ? level : -level) / 255
                let candidate = RGBColor(red: channel(base.red, pure.red, amount),
                                         green: channel(base.green, pure.green, amount),
                                         blue: channel(base.blue, pure.blue, amount))
                if isReadable(candidate) { return candidate }
            }
            return base
        }
        return SoftTones(
            main: softTone(pickSlot([12, 4], fallbackShift: 0), shiftDark: 28, shiftLight: 34),
            cool: softTone(pickSlot([14, 6], fallbackShift: -0.09), shiftDark: 28, shiftLight: 36),
            violet: softTone(pickSlot([13, 5], fallbackShift: 0.13), shiftDark: 29, shiftLight: 36),
            leaf: softTone(pickSlot([10, 2], fallbackShift: -0.18), shiftDark: 26, shiftLight: 33),
            warm: softTone(pickSlot([11, 3], fallbackShift: 0.42), shiftDark: 27, shiftLight: 34),
            rose: softTone(pickSlot([9, 1], fallbackShift: 0.34), shiftDark: 26, shiftLight: 33)
        )
    }
}

/// 静态渐变纹理只在换主题或风格时生成，拖动分栏和终端刷新共用缓存。
@MainActor
private enum GradientTexture {
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 64
        return cache
    }()

    static func image(colors: TerminalThemeColors, style: WorkspaceGradient) -> CGImage? {
        let key = ([style.rawValue, colors.background, colors.foreground] + colors.ansi).joined(separator: "/") as NSString
        if let image = cache.object(forKey: key) { return image }
        let palette = GradientPalette(colors)
        let image: CGImage?
        switch style {
        case .canopy, .arcs, .curtain:
            image = renderAurora(colors: colors, palette: palette, style: style)
        default:
            image = renderSoft(base: palette.base, tones: palette.soft(chrome: colors.workspaceChrome), style: style)
        }
        if let image { cache.setObject(image, forKey: key) }
        return image
    }

    private static func channels(_ color: RGBColor) -> SIMD3<Double> {
        SIMD3(color.red, color.green, color.blue) * 255
    }

    private static func pixel(_ color: SIMD3<Double>) -> SIMD4<UInt8> {
        SIMD4(UInt8(clamping: Int(color.x.rounded())), UInt8(clamping: Int(color.y.rounded())),
              UInt8(clamping: Int(color.z.rounded())), 255)
    }

    private static func makeImage(pixels: [SIMD4<UInt8>], width: Int, height: Int) -> CGImage? {
        let data = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func renderSoft(base background: RGBColor, tones: GradientPalette.SoftTones, style: WorkspaceGradient) -> CGImage? {
        let width = 280, height = 175
        let base = channels(background)
        let dMain = channels(tones.main) - base
        let dCool = channels(tones.cool) - base
        let dViolet = channels(tones.violet) - base
        let dLeaf = channels(tones.leaf) - base
        let dWarm = channels(tones.warm) - base
        let dRose = channels(tones.rose) - base
        var pixels = [SIMD4<UInt8>](repeating: pixel(base), count: width * height)

        for y in 0..<height {
            let v = (Double(y) + 0.5) / Double(height)
            let row = y * width
            for x in 0..<width {
                let u = (Double(x) + 0.5) / Double(width)
                let delta: SIMD3<Double>
                switch style {
                case .topMist:
                    let arch = 0.04 * sin(u * .pi)
                    let dy = max(0, v - arch)
                    let topWash = exp(-(dy * dy) / 0.085)
                    delta = blend(
                        topWash * (1 - ease(u / 0.72)) * 0.92, dCool,
                        topWash * (0.38 + 0.62 * glow((u - 0.52) / 0.38)) * 0.85, dMain,
                        topWash * ease((u - 0.42) / 0.58) * 0.78, dViolet
                    )
                case .bottomGround:
                    let inv = 1 - v
                    let arch = 0.035 * cos((u - 0.48) * .pi)
                    let dy = max(0, inv - arch)
                    let wash = exp(-(dy * dy) / 0.078)
                    delta = blend(
                        wash * (1 - ease(u / 0.78)) * 0.88, dViolet,
                        wash * (0.35 + 0.65 * glow((u - 0.55) / 0.42)) * 0.82, dMain,
                        wash * ease((u - 0.45) / 0.55) * 0.82, dCool
                    )
                case .sidebarDiffusion:
                    let side = exp(-(u * u) / 0.088)
                    let topW = 1 - ease(v), botW = ease(v)
                    delta = blend(
                        side * (0.3 + 0.7 * topW) * 0.90, dCool,
                        side * (0.55 + 0.45 * glow((v - 0.45) / 0.45)) * 0.72, dMain,
                        side * botW * 0.85, dViolet
                    )
                case .upperRight:
                    let g1 = exp(-(sq((u - 1.02) / 0.58) + sq((v + 0.14) / 0.62))) * 0.94
                    let g2 = exp(-(sq((u - 0.74) / 0.48) + sq((v + 0.22) / 0.48))) * 0.72
                    let g3 = exp(-(sq((u - 1.08) / 0.36) + sq((v - 0.38) / 0.52))) * 0.55
                    delta = blend(g1, dCool, g2, dMain, g3, dLeaf)
                case .warmWhisper:
                    let gWarm = exp(-(sq((u - 0.98) / 0.62) + sq((v + 0.08) / 0.62))) * 0.92
                    let gRose = exp(-(sq((u - 0.66) / 0.46) + sq((v + 0.16) / 0.46))) * 0.48
                    let gCool = exp(-(sq((u + 0.06) / 0.52) + sq((v - 1.06) / 0.55))) * 0.68
                    delta = blend(gWarm, dWarm, gRose, dRose, gCool, dCool)
                case .airyDiagonal:
                    let tl = exp(-(sq((u + 0.08) / 0.60) + sq((v + 0.08) / 0.64))) * 0.84
                    let br = exp(-(sq((u - 1.08) / 0.62) + sq((v - 1.08) / 0.64))) * 0.86
                    let trWhisper = exp(-(sq((u - 0.82) / 0.50) + sq((v + 0.18) / 0.44))) * 0.35
                    delta = blend(tl * 0.65, dLeaf, tl * 0.55 + trWhisper, dCool, br, dViolet)
                case .twinHorizon:
                    let topRim = 0.075 + 0.055 * glow((u - 0.68) / 0.32) + 0.025 * sin(u * 6.5)
                    let dt = v - topRim
                    let topVeil = (glow(dt / (dt < 0 ? 0.12 : 0.068)) * 0.78 + glow(v / 0.12) * 0.28)
                        * (1 - ease((v - 0.22) / 0.14))
                    let botRim = 0.065 + 0.048 * glow((u - 0.34) / 0.34) + 0.018 * cos(u * 5.8)
                    let inv = 1 - v
                    let db = inv - botRim
                    let botVeil = (glow(db / (db < 0 ? 0.11 : 0.062)) * 0.72 + glow(inv / 0.11) * 0.24)
                        * (1 - ease((inv - 0.20) / 0.13))
                    delta = blend(
                        topVeil * (1 - 0.65 * u), dLeaf,
                        topVeil * (0.35 + 0.65 * u), dCool,
                        botVeil * (1 - 0.55 * u), dViolet,
                        botVeil * (0.45 + 0.55 * u), dMain
                    )
                case .cornerCanopy:
                    let dx = (1.06 - u) * 0.92, dy = (v + 0.08) * 1.15
                    let r = hypot(dx, dy)
                    let arc1 = glow((r - 0.26) / 0.22) * 0.82
                    let arc2 = glow((r - 0.44) / 0.24) * 0.52
                    let inner = exp(-(r * r) / 0.08) * 0.58
                    let ang = atan2(dy, dx) / (.pi * 0.5)
                    delta = blend(
                        arc1 * (1 - 0.55 * ang) + inner * 0.6, dCool,
                        arc1 * 0.55 + inner * 0.5, dMain,
                        arc2 + arc1 * 0.45 * ang, dViolet
                    )
                case .gentleDome:
                    let dx = (u - 0.52) / 0.62, dy = (v + 0.22) / 0.54
                    let r2 = dx * dx + dy * dy
                    let dome = exp(-r2 / 0.52) * 0.92
                    let rim = glow((sqrt(r2) - 0.78) / 0.30) * 0.34
                    delta = blend(
                        dome * 0.85, dMain,
                        (dome * 0.35 + rim) * (1 - 0.5 * u), dCool,
                        (dome * 0.30 + rim) * (0.4 + 0.6 * u), dViolet
                    )
                default:
                    delta = .zero
                }
                pixels[row + x] = pixel(base + delta)
            }
        }
        return makeImage(pixels: pixels, width: width, height: height)
    }

    private static func renderAurora(colors: TerminalThemeColors, palette: GradientPalette, style: WorkspaceGradient) -> CGImage? {
        let tones = palette.aurora
        let seed = (colors.background + colors.ansi.joined()).utf8.reduce(UInt32(2166136261)) {
            ($0 ^ UInt32($1)) &* 16777619
        }
        let phase = Double(seed) / Double(UInt32.max) * 2 * Double.pi
        let width = 320, height = 192
        let isSide = style == .curtain
        let isLower = style == .arcs
        let along = isSide ? height : width
        let across = isSide ? width : height
        let boundary = isSide ? 0.225 : (isLower ? 0.255 : 0.285)
        let depth = Int(ceil(Double(across) * boundary))
        let base = channels(palette.base)
        let delta = tones.map { channels($0) - base }
        var pixels = [SIMD4<UInt8>](repeating: pixel(base), count: width * height)
        for i in 0..<along {
            let u = (Double(i) + 0.5) / Double(along)
            let profile = Self.profile(style, u: u, phase: phase)
            let stream = u + 0.023 * sin(10 * u + phase)
            let pleat = 0.934 + 0.034 * sin(152 * stream) + 0.019 * cos(239 * stream) + 0.013 * sin(401 * stream)
            let color = ease(u + 0.055 * sin(phase))
            let center = 4 * color * (1 - color)
            let mix = 1 - ease((color - 0.21) / 0.71)
            for j in 0..<depth {
                let v = (Double(j) + 0.5) / Double(across)
                let gap = v - profile.rim, far = v - profile.echo
                let fade = 1 - ease((v / boundary - 0.74) / 0.26)
                let arc = glow(gap / (gap < 0 ? profile.tail : 0.029))
                let line = glow(gap / (isLower ? 0.012 : 0.017))
                let air = glow((gap + 0.047) / 0.117)
                let curtain = profile.weight * fade * (0.52 * arc * pleat + 0.31 * line + 0.17 * air)
                let behind = glow(far / (far < 0 ? 0.045 : 0.015))
                let second = fade * profile.weight * (isLower ? 0.63 : 0.34) * behind
                let wash = fade * 0.16 * glow(v / 0.10)
                let a = curtain * (1 - mix) * (0.95 - 0.45 * center) + second * mix + wash * (1 - color)
                let b = curtain * ((isSide ? 0.04 : 0.09) + 0.4 * center) + second * 0.35 + wash * 0.5
                let c = curtain * mix * (0.94 - 0.42 * center) + second * (1 - mix) * 0.75 + wash * color
                let tint = delta[0] * a + delta[1] * b + delta[2] * c
                let index = isSide ? i * width + width - 1 - j : (isLower ? height - 1 - j : j) * width + i
                pixels[index] = pixel(base + tint / max(1, a + b + c))
            }
        }
        return makeImage(pixels: pixels, width: width, height: height)
    }

    /// u 沿窗口边缘取值。主弧、次弧、向边缘的衰减宽度和强度共同决定每一列的光帘。
    private static func profile(_ style: WorkspaceGradient, u: Double, phase: Double)
        -> (rim: Double, echo: Double, tail: Double, weight: Double) {
        let ripple = sin(11 * u + phase) * 0.009 + sin(19 * u + 0.55 * phase) * 0.004
        let drift = 0.028 * cos(phase)
        func peak(_ at: Double, _ width: Double) -> Double {
            glow((u - at) / width)
        }
        switch style {
        case .curtain:
            let rim = 0.029 + 0.114 * peak(0.25 + drift, 0.29) + 0.057 * peak(0.81, 0.23) + ripple
            return (rim, rim * (0.54 + 0.23 * sin(5 * u)), 0.036 + 0.065 * (1 - u),
                    0.39 + 0.49 * peak(0.26, 0.28) + 0.3 * peak(0.84, 0.14))
        case .arcs:
            let rim = 0.025 + 0.133 * peak(0.42 + drift, 0.39) + 0.006 * sin(7 * u)
            let echo = rim * (0.43 + 0.21 * ease((u - 0.14) / 0.59)) + 0.015 * peak(0.8, 0.13)
            return (rim, echo, 0.046 + 0.024 * peak(0.3, 0.24),
                    0.46 + 0.42 * peak(0.37, 0.3) + 0.11 * sin(6 * u))
        default:
            let apex = 0.73 + 0.061 * sin(phase)
            let rim = 0.043 + 0.049 * peak(0.10, 0.17) + 0.139 * peak(apex, 0.232) + ripple
            return (rim, rim - 0.019 - 0.055 * peak(apex - 0.113, 0.127), 0.077 + 0.07 * peak(apex, 0.22),
                    0.34 + 0.58 * peak(apex, 0.24) + 0.24 * peak(0.12, 0.11))
        }
    }

    @inline(__always)
    private static func blend(_ w1: Double, _ d1: SIMD3<Double>, _ w2: Double, _ d2: SIMD3<Double>,
                              _ w3: Double, _ d3: SIMD3<Double>) -> SIMD3<Double> {
        let a = max(0, w1), b = max(0, w2), c = max(0, w3)
        return (d1 * a + d2 * b + d3 * c) / max(1, a + b + c)
    }

    @inline(__always)
    private static func blend(_ w1: Double, _ d1: SIMD3<Double>, _ w2: Double, _ d2: SIMD3<Double>,
                              _ w3: Double, _ d3: SIMD3<Double>, _ w4: Double, _ d4: SIMD3<Double>) -> SIMD3<Double> {
        let a = max(0, w1), b = max(0, w2), c = max(0, w3), d = max(0, w4)
        return (d1 * a + d2 * b + d3 * c + d4 * d) / max(1, a + b + c + d)
    }

    @inline(__always)
    private static func sq(_ x: Double) -> Double { x * x }

    @inline(__always)
    private static func glow(_ x: Double) -> Double { exp(-x * x) }

    @inline(__always)
    private static func ease(_ x: Double) -> Double {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }
}
