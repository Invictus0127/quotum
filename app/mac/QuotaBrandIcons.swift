import Cocoa

/// 官方品牌彩色高分矢量图标与顶部菜单栏组合视图（Retina 像素级锐利，彩色与系统/官方黑白图标自然区分）
enum QuotaBrandIcons {
    private static let geminiBrandColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.36, green: 0.62, blue: 1.00, alpha: 1.0)
            : NSColor(srgbRed: 0.192, green: 0.525, blue: 1.00, alpha: 1.0) // Google Blue #3186FF
    }

    private static let claudeBrandColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.90, green: 0.51, blue: 0.36, alpha: 1.0)   // #E6825C
            : NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1.0) // Anthropic #D97757
    }

    private static let gptBrandColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.14, green: 0.78, blue: 0.58, alpha: 1.0)   // #24C794
            : NSColor(srgbRed: 0.063, green: 0.639, blue: 0.498, alpha: 1.0) // ChatGPT #10A37F
    }

    private static let iconCacheLock = NSLock()
    private static var iconCache: [String: NSImage] = [:]

    /// 三家官方品牌色（用于弹窗进度条以及 Claude / OpenAI 图标，深浅色模式自动保持高可读性）
    static func brandColor(for provider: MenuQuotaProvider) -> NSColor {
        switch provider {
        case .gemini: return geminiBrandColor
        case .claude: return claudeBrandColor
        case .gpt: return gptBrandColor
        }
    }

    /// 返回单家官方彩色品牌矢量图标（供弹窗卡片行与菜单栏共用）；缓存动态绘制包装避免重复分配，自动拦截零、负数与非有限尺寸
    static func iconImage(for provider: MenuQuotaProvider, size: CGFloat = 13) -> NSImage {
        let safeSize = (size.isFinite && size > 0) ? size : 13
        let key = "\(provider)-\(safeSize.bitPattern)"
        iconCacheLock.lock()
        if let cached = iconCache[key] {
            iconCacheLock.unlock()
            return cached
        }
        iconCacheLock.unlock()

        let img = NSImage(size: NSSize(width: safeSize, height: safeSize), flipped: false) { rect in
            drawBrandGlyph(provider, in: rect)
            return true
        }
        img.isTemplate = false

        iconCacheLock.lock()
        iconCache[key] = img
        iconCacheLock.unlock()
        return img
    }

    /// 渲染顶部菜单栏整体组合图（官方彩色图标 + 系统默认文字色百分比，等距平铺无竖线）
    static func statusBarImage(items: [MenuQuotaBarItem]) -> NSImage? {
        guard !items.isEmpty else { return nil }
        let barHeight: CGFloat = 18
        let iconSize: CGFloat = 13.0
        let iconTextGap: CGFloat = 3.5
        let itemGap: CGFloat = 9.5
        let edgePad: CGFloat = 2.0
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        struct Segment {
            let item: MenuQuotaBarItem
            let text: String
            let textSize: NSSize
        }

        let segments: [Segment] = items.map { item in
            let text = item.percent.map { "\($0)%" } ?? "--"
            let measured = (text as NSString).size(withAttributes: [.font: font])
            return Segment(
                item: item,
                text: text,
                textSize: NSSize(width: ceil(measured.width), height: ceil(measured.height))
            )
        }

        var totalWidth = edgePad * 2
        for (idx, seg) in segments.enumerated() {
            if idx > 0 { totalWidth += itemGap }
            totalWidth += iconSize + iconTextGap + seg.textSize.width
        }
        let finalWidth = max(1, ceil(totalWidth))

        let image = NSImage(size: NSSize(width: finalWidth, height: barHeight), flipped: false) { _ in
            var x = edgePad
            for (idx, seg) in segments.enumerated() {
                if idx > 0 { x += itemGap }

                let iconRect = NSRect(x: x, y: (barHeight - iconSize) / 2, width: iconSize, height: iconSize)
                drawBrandGlyph(seg.item.provider, in: iconRect)
                x += iconSize + iconTextGap

                let textColor: NSColor
                if seg.item.percent == nil {
                    textColor = NSColor.labelColor.withAlphaComponent(0.55)
                } else if seg.item.stale {
                    textColor = NSColor.labelColor.withAlphaComponent(0.68)
                } else {
                    textColor = .labelColor
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: textColor
                ]
                let textY = floor((barHeight - seg.textSize.height) / 2) + 0.5
                (seg.text as NSString).draw(at: NSPoint(x: x, y: textY), withAttributes: attrs)
                x += seg.textSize.width
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    // MARK: - 官方品牌矢量绘制（SVG 24×24 精确坐标 + 留边防裁切）

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let geminiBaseBlue = CGColor(
        colorSpace: sRGB,
        components: [0x31 / 255.0, 0x86 / 255.0, 0xFF / 255.0, 1.0]
    )

    private static func makeFadeGradient(r: CGFloat, g: CGFloat, b: CGFloat, endLocation: CGFloat = 1.0) -> CGGradient? {
        guard let c0 = CGColor(colorSpace: sRGB, components: [r / 255.0, g / 255.0, b / 255.0, 1.0]),
              let c1 = CGColor(colorSpace: sRGB, components: [r / 255.0, g / 255.0, b / 255.0, 0.0]) else {
            return nil
        }
        return CGGradient(colorsSpace: sRGB, colors: [c0, c1] as CFArray, locations: [0.0, endLocation])
    }

    private static let geminiGreenGradient = makeFadeGradient(r: 0x08, g: 0xB9, b: 0x62)
    private static let geminiRedGradient = makeFadeGradient(r: 0xF9, g: 0x45, b: 0x43)
    private static let geminiYellowGradient = makeFadeGradient(r: 0xFA, g: 0xBC, b: 0x12, endLocation: 0.46)

    private static func drawBrandGlyph(_ provider: MenuQuotaProvider, in rect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, rect.width > 0, rect.height > 0 else { return }
        switch provider {
        case .gemini:
            drawOfficialGemini(in: rect, ctx: ctx)
        case .claude:
            drawOfficialClaude(in: rect, ctx: ctx, color: brandColor(for: .claude))
        case .gpt:
            drawOfficialOpenAI(in: rect, ctx: ctx, color: brandColor(for: .gpt))
        }
    }

    /// Google Gemini 官方四色四芒星（实际星形边界 1..23，按 22.4 映射实现与圆形图标一致的视觉体量且零裁切）
    private static func drawOfficialGemini(in rect: NSRect, ctx: CGContext) {
        let s = min(rect.width, rect.height)
        let ox = rect.minX + (rect.width - s) / 2
        let oy = rect.minY + (rect.height - s) / 2
        let scale = s / 22.4
        let pad: CGFloat = 0.8

        ctx.saveGState()
        ctx.translateBy(x: ox - pad * scale, y: oy + s + pad * scale)
        ctx.scaleBy(x: scale, y: -scale)
        ctx.addPath(geminiPath)
        ctx.clip()

        if let baseBlue = geminiBaseBlue {
            ctx.setFillColor(baseBlue)
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        let opts: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        if let g = geminiGreenGradient {
            ctx.drawLinearGradient(g, start: CGPoint(x: 7.0, y: 15.5), end: CGPoint(x: 11.0, y: 12.0), options: opts)
        }
        if let g = geminiRedGradient {
            ctx.drawLinearGradient(g, start: CGPoint(x: 8.0, y: 5.5), end: CGPoint(x: 11.5, y: 11.0), options: opts)
        }
        if let g = geminiYellowGradient {
            ctx.drawLinearGradient(g, start: CGPoint(x: 3.5, y: 13.5), end: CGPoint(x: 17.5, y: 12.0), options: opts)
        }
        ctx.restoreGState()
    }

    /// Anthropic Claude 官方 12 瓣非对称星芒（0..24 坐标外扩 0.2 安全留边防抗锯齿裁切）
    private static func drawOfficialClaude(in rect: NSRect, ctx: CGContext, color: NSColor) {
        let s = min(rect.width, rect.height)
        let ox = rect.minX + (rect.width - s) / 2
        let oy = rect.minY + (rect.height - s) / 2
        let scale = s / 24.4
        let pad: CGFloat = -0.2

        ctx.saveGState()
        ctx.translateBy(x: ox - pad * scale, y: oy + s + pad * scale)
        ctx.scaleBy(x: scale, y: -scale)
        ctx.setFillColor(color.cgColor)
        ctx.addPath(claudePath)
        ctx.fillPath(using: .winding)
        ctx.restoreGState()
    }

    /// OpenAI / ChatGPT 官方六瓣交织花结（Simple Icons 加粗等比矢量，小字号下依然清晰锐利）
    private static func drawOfficialOpenAI(in rect: NSRect, ctx: CGContext, color: NSColor) {
        let s = min(rect.width, rect.height)
        let ox = rect.minX + (rect.width - s) / 2
        let oy = rect.minY + (rect.height - s) / 2
        let scale = s / 24.4
        let pad: CGFloat = -0.2

        ctx.saveGState()
        ctx.translateBy(x: ox - pad * scale, y: oy + s + pad * scale)
        ctx.scaleBy(x: scale, y: -scale)
        ctx.setFillColor(color.cgColor)
        ctx.addPath(openAIPath)
        ctx.fillPath(using: .winding)
        ctx.restoreGState()
    }

    // MARK: - 精确官方矢量路径（viewBox 0 0 24 24）

    private static let geminiPath: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 20.616, y: 10.835))
        p.addCurve(to: CGPoint(x: 16.166, y: 7.834), control1: CGPoint(x: 18.9548, y: 10.1278), control2: CGPoint(x: 17.4442, y: 9.1091))
        p.addCurve(to: CGPoint(x: 12.488, y: 1.382), control1: CGPoint(x: 14.3859, y: 6.0503), control2: CGPoint(x: 13.1159, y: 3.8225))
        p.addCurve(to: CGPoint(x: 12.0005, y: 1.0029), control1: CGPoint(x: 12.4313, y: 1.159), control2: CGPoint(x: 12.2306, y: 1.0029))
        p.addCurve(to: CGPoint(x: 11.513, y: 1.382), control1: CGPoint(x: 11.7704, y: 1.0029), control2: CGPoint(x: 11.5697, y: 1.159))
        p.addCurve(to: CGPoint(x: 7.834, y: 7.834), control1: CGPoint(x: 10.8838, y: 3.8222), control2: CGPoint(x: 9.6136, y: 6.0498))
        p.addCurve(to: CGPoint(x: 3.384, y: 10.835), control1: CGPoint(x: 6.5556, y: 9.109), control2: CGPoint(x: 5.0451, y: 10.1276))
        p.addCurve(to: CGPoint(x: 1.382, y: 11.513), control1: CGPoint(x: 2.734, y: 11.115), control2: CGPoint(x: 2.066, y: 11.34))
        p.addCurve(to: CGPoint(x: 0.9998, y: 12.0005), control1: CGPoint(x: 1.1576, y: 11.5681), control2: CGPoint(x: 0.9998, y: 11.7694))
        p.addCurve(to: CGPoint(x: 1.382, y: 12.488), control1: CGPoint(x: 0.9998, y: 12.2316), control2: CGPoint(x: 1.1576, y: 12.4329))
        p.addCurve(to: CGPoint(x: 3.384, y: 13.165), control1: CGPoint(x: 2.066, y: 12.66), control2: CGPoint(x: 2.732, y: 12.885))
        p.addCurve(to: CGPoint(x: 7.834, y: 16.166), control1: CGPoint(x: 5.0452, y: 13.8722), control2: CGPoint(x: 6.5558, y: 14.8909))
        p.addCurve(to: CGPoint(x: 11.513, y: 22.619), control1: CGPoint(x: 9.6146, y: 17.9499), control2: CGPoint(x: 10.8849, y: 20.1781))
        p.addCurve(to: CGPoint(x: 12.0005, y: 23.0012), control1: CGPoint(x: 11.5681, y: 22.8434), control2: CGPoint(x: 11.7694, y: 23.0012))
        p.addCurve(to: CGPoint(x: 12.488, y: 22.619), control1: CGPoint(x: 12.2316, y: 23.0012), control2: CGPoint(x: 12.4329, y: 22.8434))
        p.addCurve(to: CGPoint(x: 13.165, y: 20.616), control1: CGPoint(x: 12.66, y: 21.934), control2: CGPoint(x: 12.885, y: 21.268))
        p.addCurve(to: CGPoint(x: 16.166, y: 16.166), control1: CGPoint(x: 13.8722, y: 18.9547), control2: CGPoint(x: 14.8908, y: 17.4442))
        p.addCurve(to: CGPoint(x: 22.619, y: 12.488), control1: CGPoint(x: 17.95, y: 14.3858), control2: CGPoint(x: 20.1782, y: 13.1158))
        p.addCurve(to: CGPoint(x: 22.9981, y: 12.0005), control1: CGPoint(x: 22.842, y: 12.4313), control2: CGPoint(x: 22.9981, y: 12.2306))
        p.addCurve(to: CGPoint(x: 22.619, y: 11.513), control1: CGPoint(x: 22.9981, y: 11.7704), control2: CGPoint(x: 22.842, y: 11.5697))
        p.addCurve(to: CGPoint(x: 20.616, y: 10.835), control1: CGPoint(x: 21.9343, y: 11.3407), control2: CGPoint(x: 21.2645, y: 11.114))
        p.closeSubpath()
        return p.copy() ?? p
    }()

    private static let claudePath: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 4.709, y: 15.955))
        p.addLine(to: CGPoint(x: 9.429, y: 13.308))
        p.addLine(to: CGPoint(x: 9.509, y: 13.078))
        p.addLine(to: CGPoint(x: 9.429, y: 12.95))
        p.addLine(to: CGPoint(x: 9.2, y: 12.95))
        p.addLine(to: CGPoint(x: 8.41, y: 12.902))
        p.addLine(to: CGPoint(x: 5.712, y: 12.829))
        p.addLine(to: CGPoint(x: 3.373, y: 12.732))
        p.addLine(to: CGPoint(x: 1.107, y: 12.61))
        p.addLine(to: CGPoint(x: 0.536, y: 12.489))
        p.addLine(to: CGPoint(x: 0, y: 11.784))
        p.addLine(to: CGPoint(x: 0.055, y: 11.432))
        p.addLine(to: CGPoint(x: 0.535, y: 11.111))
        p.addLine(to: CGPoint(x: 1.221, y: 11.171))
        p.addLine(to: CGPoint(x: 2.741, y: 11.274))
        p.addLine(to: CGPoint(x: 5.019, y: 11.432))
        p.addLine(to: CGPoint(x: 6.671, y: 11.529))
        p.addLine(to: CGPoint(x: 9.12, y: 11.784))
        p.addLine(to: CGPoint(x: 9.509, y: 11.784))
        p.addLine(to: CGPoint(x: 9.564, y: 11.627))
        p.addLine(to: CGPoint(x: 9.43, y: 11.529))
        p.addLine(to: CGPoint(x: 9.327, y: 11.432))
        p.addLine(to: CGPoint(x: 6.969, y: 9.836))
        p.addLine(to: CGPoint(x: 4.417, y: 8.148))
        p.addLine(to: CGPoint(x: 3.081, y: 7.176))
        p.addLine(to: CGPoint(x: 2.357, y: 6.685))
        p.addLine(to: CGPoint(x: 1.993, y: 6.223))
        p.addLine(to: CGPoint(x: 1.835, y: 5.215))
        p.addLine(to: CGPoint(x: 2.491, y: 4.493))
        p.addLine(to: CGPoint(x: 3.372, y: 4.553))
        p.addLine(to: CGPoint(x: 3.597, y: 4.614))
        p.addLine(to: CGPoint(x: 4.49, y: 5.3))
        p.addLine(to: CGPoint(x: 6.398, y: 6.776))
        p.addLine(to: CGPoint(x: 8.889, y: 8.609))
        p.addLine(to: CGPoint(x: 9.254, y: 8.913))
        p.addLine(to: CGPoint(x: 9.399, y: 8.81))
        p.addLine(to: CGPoint(x: 9.418, y: 8.737))
        p.addLine(to: CGPoint(x: 9.254, y: 8.463))
        p.addLine(to: CGPoint(x: 7.899, y: 6.017))
        p.addLine(to: CGPoint(x: 6.453, y: 3.527))
        p.addLine(to: CGPoint(x: 5.809, y: 2.495))
        p.addLine(to: CGPoint(x: 5.639, y: 1.876))
        p.addCurve(to: CGPoint(x: 5.535, y: 1.147), control1: CGPoint(x: 5.5742, y: 1.6383), control2: CGPoint(x: 5.5393, y: 1.3934))
        p.addLine(to: CGPoint(x: 6.283, y: 0.134))
        p.addLine(to: CGPoint(x: 6.696, y: 0))
        p.addLine(to: CGPoint(x: 7.692, y: 0.134))
        p.addLine(to: CGPoint(x: 8.112, y: 0.498))
        p.addLine(to: CGPoint(x: 8.732, y: 1.912))
        p.addLine(to: CGPoint(x: 9.734, y: 4.141))
        p.addLine(to: CGPoint(x: 11.289, y: 7.171))
        p.addLine(to: CGPoint(x: 11.745, y: 8.069))
        p.addLine(to: CGPoint(x: 11.988, y: 8.901))
        p.addLine(to: CGPoint(x: 12.079, y: 9.156))
        p.addLine(to: CGPoint(x: 12.237, y: 9.156))
        p.addLine(to: CGPoint(x: 12.237, y: 9.01))
        p.addLine(to: CGPoint(x: 12.365, y: 7.304))
        p.addLine(to: CGPoint(x: 12.602, y: 5.209))
        p.addLine(to: CGPoint(x: 12.832, y: 2.514))
        p.addLine(to: CGPoint(x: 12.912, y: 1.754))
        p.addLine(to: CGPoint(x: 13.288, y: 0.844))
        p.addLine(to: CGPoint(x: 14.035, y: 0.352))
        p.addLine(to: CGPoint(x: 14.619, y: 0.632))
        p.addLine(to: CGPoint(x: 15.099, y: 1.317))
        p.addLine(to: CGPoint(x: 15.032, y: 1.761))
        p.addLine(to: CGPoint(x: 14.746, y: 3.612))
        p.addLine(to: CGPoint(x: 14.187, y: 6.515))
        p.addLine(to: CGPoint(x: 13.823, y: 8.457))
        p.addLine(to: CGPoint(x: 14.035, y: 8.457))
        p.addLine(to: CGPoint(x: 14.278, y: 8.215))
        p.addLine(to: CGPoint(x: 15.263, y: 6.909))
        p.addLine(to: CGPoint(x: 16.915, y: 4.845))
        p.addLine(to: CGPoint(x: 17.645, y: 4.025))
        p.addLine(to: CGPoint(x: 18.495, y: 3.121))
        p.addLine(to: CGPoint(x: 19.042, y: 2.69))
        p.addLine(to: CGPoint(x: 20.075, y: 2.69))
        p.addLine(to: CGPoint(x: 20.835, y: 3.819))
        p.addLine(to: CGPoint(x: 20.495, y: 4.985))
        p.addLine(to: CGPoint(x: 19.431, y: 6.332))
        p.addLine(to: CGPoint(x: 18.55, y: 7.474))
        p.addLine(to: CGPoint(x: 17.286, y: 9.174))
        p.addLine(to: CGPoint(x: 16.496, y: 10.534))
        p.addLine(to: CGPoint(x: 16.569, y: 10.644))
        p.addLine(to: CGPoint(x: 16.757, y: 10.624))
        p.addLine(to: CGPoint(x: 19.613, y: 10.018))
        p.addLine(to: CGPoint(x: 21.156, y: 9.738))
        p.addLine(to: CGPoint(x: 22.997, y: 9.423))
        p.addLine(to: CGPoint(x: 23.83, y: 9.811))
        p.addLine(to: CGPoint(x: 23.921, y: 10.206))
        p.addLine(to: CGPoint(x: 23.593, y: 11.013))
        p.addLine(to: CGPoint(x: 21.624, y: 11.499))
        p.addLine(to: CGPoint(x: 19.315, y: 11.961))
        p.addLine(to: CGPoint(x: 15.876, y: 12.774))
        p.addLine(to: CGPoint(x: 15.834, y: 12.804))
        p.addLine(to: CGPoint(x: 15.883, y: 12.865))
        p.addLine(to: CGPoint(x: 17.432, y: 13.011))
        p.addLine(to: CGPoint(x: 18.094, y: 13.047))
        p.addLine(to: CGPoint(x: 19.716, y: 13.047))
        p.addLine(to: CGPoint(x: 22.736, y: 13.272))
        p.addLine(to: CGPoint(x: 23.526, y: 13.794))
        p.addLine(to: CGPoint(x: 24, y: 14.432))
        p.addLine(to: CGPoint(x: 23.921, y: 14.917))
        p.addLine(to: CGPoint(x: 22.706, y: 15.537))
        p.addLine(to: CGPoint(x: 21.066, y: 15.148))
        p.addLine(to: CGPoint(x: 17.237, y: 14.238))
        p.addLine(to: CGPoint(x: 15.925, y: 13.909))
        p.addLine(to: CGPoint(x: 15.743, y: 13.909))
        p.addLine(to: CGPoint(x: 15.743, y: 14.019))
        p.addLine(to: CGPoint(x: 16.836, y: 15.087))
        p.addLine(to: CGPoint(x: 18.842, y: 16.897))
        p.addLine(to: CGPoint(x: 21.351, y: 19.227))
        p.addLine(to: CGPoint(x: 21.478, y: 19.805))
        p.addLine(to: CGPoint(x: 21.156, y: 20.26))
        p.addLine(to: CGPoint(x: 20.816, y: 20.211))
        p.addLine(to: CGPoint(x: 18.611, y: 18.554))
        p.addLine(to: CGPoint(x: 17.76, y: 17.807))
        p.addLine(to: CGPoint(x: 15.834, y: 16.187))
        p.addLine(to: CGPoint(x: 15.706, y: 16.187))
        p.addLine(to: CGPoint(x: 15.706, y: 16.357))
        p.addLine(to: CGPoint(x: 16.15, y: 17.006))
        p.addLine(to: CGPoint(x: 18.495, y: 20.527))
        p.addLine(to: CGPoint(x: 18.617, y: 21.607))
        p.addLine(to: CGPoint(x: 18.447, y: 21.96))
        p.addLine(to: CGPoint(x: 17.839, y: 22.173))
        p.addLine(to: CGPoint(x: 17.171, y: 22.051))
        p.addLine(to: CGPoint(x: 15.797, y: 20.126))
        p.addLine(to: CGPoint(x: 14.382, y: 17.959))
        p.addLine(to: CGPoint(x: 13.239, y: 16.016))
        p.addLine(to: CGPoint(x: 13.099, y: 16.096))
        p.addLine(to: CGPoint(x: 12.425, y: 23.35))
        p.addLine(to: CGPoint(x: 12.109, y: 23.72))
        p.addLine(to: CGPoint(x: 11.38, y: 24))
        p.addLine(to: CGPoint(x: 10.773, y: 23.539))
        p.addLine(to: CGPoint(x: 10.451, y: 22.792))
        p.addLine(to: CGPoint(x: 10.773, y: 21.316))
        p.addLine(to: CGPoint(x: 11.162, y: 19.392))
        p.addLine(to: CGPoint(x: 11.477, y: 17.862))
        p.addLine(to: CGPoint(x: 11.763, y: 15.962))
        p.addLine(to: CGPoint(x: 11.933, y: 15.33))
        p.addLine(to: CGPoint(x: 11.921, y: 15.288))
        p.addLine(to: CGPoint(x: 11.781, y: 15.306))
        p.addLine(to: CGPoint(x: 10.347, y: 17.273))
        p.addLine(to: CGPoint(x: 8.167, y: 20.218))
        p.addLine(to: CGPoint(x: 6.441, y: 22.063))
        p.addLine(to: CGPoint(x: 6.027, y: 22.227))
        p.addLine(to: CGPoint(x: 5.31, y: 21.857))
        p.addLine(to: CGPoint(x: 5.377, y: 21.195))
        p.addLine(to: CGPoint(x: 5.778, y: 20.606))
        p.addLine(to: CGPoint(x: 8.166, y: 17.57))
        p.addLine(to: CGPoint(x: 9.606, y: 15.688))
        p.addLine(to: CGPoint(x: 10.536, y: 14.602))
        p.addLine(to: CGPoint(x: 10.53, y: 14.444))
        p.addLine(to: CGPoint(x: 10.475, y: 14.444))
        p.addLine(to: CGPoint(x: 4.132, y: 18.56))
        p.addLine(to: CGPoint(x: 3.002, y: 18.706))
        p.addLine(to: CGPoint(x: 2.515, y: 18.25))
        p.addLine(to: CGPoint(x: 2.576, y: 17.504))
        p.addLine(to: CGPoint(x: 2.807, y: 17.261))
        p.addLine(to: CGPoint(x: 4.715, y: 15.949))
        p.addLine(to: CGPoint(x: 4.709, y: 15.955))
        p.closeSubpath()
        return p.copy() ?? p
    }()

    private static let openAIPath: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 22.2819, y: 9.8211))
        p.addCurve(to: CGPoint(x: 21.7662, y: 4.9103), control1: CGPoint(x: 22.8248, y: 8.1862), control2: CGPoint(x: 22.6369, y: 6.3967))
        p.addCurve(to: CGPoint(x: 15.2564, y: 2.0103), control1: CGPoint(x: 20.4571, y: 2.6316), control2: CGPoint(x: 17.826, y: 1.4595))
        p.addCurve(to: CGPoint(x: 9.492, y: 0.1311), control1: CGPoint(x: 13.8083, y: 0.3995), control2: CGPoint(x: 11.6112, y: -0.3168))
        p.addCurve(to: CGPoint(x: 4.9807, y: 4.1818), control1: CGPoint(x: 7.3728, y: 0.5789), control2: CGPoint(x: 5.6533, y: 2.1229))
        p.addCurve(to: CGPoint(x: 0.983, y: 7.0818), control1: CGPoint(x: 3.2928, y: 4.5279), control2: CGPoint(x: 1.836, y: 5.5847))
        p.addCurve(to: CGPoint(x: 1.7257, y: 14.1784), control1: CGPoint(x: -0.3404, y: 9.3568), control2: CGPoint(x: -0.0401, y: 12.2267))
        p.addCurve(to: CGPoint(x: 2.2367, y: 19.0891), control1: CGPoint(x: 1.1808, y: 15.8125), control2: CGPoint(x: 1.367, y: 17.6022))
        p.addCurve(to: CGPoint(x: 8.7513, y: 21.9892), control1: CGPoint(x: 3.5475, y: 21.3686), control2: CGPoint(x: 6.1803, y: 22.5406))
        p.addCurve(to: CGPoint(x: 13.2599, y: 24), control1: CGPoint(x: 9.8948, y: 23.277), control2: CGPoint(x: 11.5377, y: 24.0097))
        p.addCurve(to: CGPoint(x: 19.0317, y: 19.7942), control1: CGPoint(x: 15.8937, y: 24.0024), control2: CGPoint(x: 18.2271, y: 22.3021))
        p.addCurve(to: CGPoint(x: 23.0294, y: 16.8941), control1: CGPoint(x: 20.7194, y: 19.4475), control2: CGPoint(x: 22.176, y: 18.3908))
        p.addCurve(to: CGPoint(x: 22.2819, y: 9.8212), control1: CGPoint(x: 24.3368, y: 14.6231), control2: CGPoint(x: 24.0351, y: 11.7688))
        p.closeSubpath()
        p.move(to: CGPoint(x: 13.2599, y: 22.4292))
        p.addCurve(to: CGPoint(x: 10.3835, y: 21.3884), control1: CGPoint(x: 12.2086, y: 22.4309), control2: CGPoint(x: 11.1903, y: 22.0624))
        p.addLine(to: CGPoint(x: 10.5254, y: 21.308))
        p.addLine(to: CGPoint(x: 15.3037, y: 18.5498))
        p.addCurve(to: CGPoint(x: 15.6964, y: 17.8685), control1: CGPoint(x: 15.5456, y: 18.4079), control2: CGPoint(x: 15.6949, y: 18.149))
        p.addLine(to: CGPoint(x: 15.6964, y: 11.1316))
        p.addLine(to: CGPoint(x: 17.7164, y: 12.3002))
        p.addCurve(to: CGPoint(x: 17.7544, y: 12.3522), control1: CGPoint(x: 17.7367, y: 12.3105), control2: CGPoint(x: 17.7508, y: 12.3298))
        p.addLine(to: CGPoint(x: 17.7544, y: 17.9348))
        p.addCurve(to: CGPoint(x: 13.2599, y: 22.4292), control1: CGPoint(x: 17.7491, y: 20.4148), control2: CGPoint(x: 15.7399, y: 22.424))
        p.closeSubpath()
        p.move(to: CGPoint(x: 3.5992, y: 18.3038))
        p.addCurve(to: CGPoint(x: 3.0646, y: 15.2901), control1: CGPoint(x: 3.072, y: 17.3934), control2: CGPoint(x: 2.8827, y: 16.3263))
        p.addLine(to: CGPoint(x: 3.2066, y: 15.3753))
        p.addLine(to: CGPoint(x: 7.9896, y: 18.1335))
        p.addCurve(to: CGPoint(x: 8.7702, y: 18.1335), control1: CGPoint(x: 8.2306, y: 18.2749), control2: CGPoint(x: 8.5292, y: 18.2749))
        p.addLine(to: CGPoint(x: 14.613, y: 14.765))
        p.addLine(to: CGPoint(x: 14.613, y: 17.0974))
        p.addCurve(to: CGPoint(x: 14.5798, y: 17.1589), control1: CGPoint(x: 14.6119, y: 17.1219), control2: CGPoint(x: 14.5997, y: 17.1445))
        p.addLine(to: CGPoint(x: 9.74, y: 19.9502))
        p.addCurve(to: CGPoint(x: 3.5992, y: 18.3038), control1: CGPoint(x: 7.5893, y: 21.1891), control2: CGPoint(x: 4.8416, y: 20.4525))
        p.closeSubpath()
        p.move(to: CGPoint(x: 2.3408, y: 7.8956))
        p.addCurve(to: CGPoint(x: 4.7063, y: 5.9228), control1: CGPoint(x: 2.8717, y: 6.9794), control2: CGPoint(x: 3.7096, y: 6.2805))
        p.addLine(to: CGPoint(x: 4.7063, y: 11.6))
        p.addCurve(to: CGPoint(x: 5.0942, y: 12.2765), control1: CGPoint(x: 4.7026, y: 11.8793), control2: CGPoint(x: 4.8513, y: 12.1386))
        p.addLine(to: CGPoint(x: 10.9086, y: 15.6308))
        p.addLine(to: CGPoint(x: 8.8885, y: 16.7993))
        p.addCurve(to: CGPoint(x: 8.8175, y: 16.7993), control1: CGPoint(x: 8.8663, y: 16.8111), control2: CGPoint(x: 8.8397, y: 16.8111))
        p.addLine(to: CGPoint(x: 3.9872, y: 14.0128))
        p.addCurve(to: CGPoint(x: 2.3408, y: 7.872), control1: CGPoint(x: 1.8408, y: 12.7686), control2: CGPoint(x: 1.1047, y: 10.023))
        p.closeSubpath()
        p.move(to: CGPoint(x: 18.9371, y: 11.7514))
        p.addLine(to: CGPoint(x: 13.1038, y: 8.364))
        p.addLine(to: CGPoint(x: 15.1192, y: 7.2))
        p.addCurve(to: CGPoint(x: 15.1902, y: 7.2), control1: CGPoint(x: 15.1414, y: 7.1882), control2: CGPoint(x: 15.168, y: 7.1882))
        p.addLine(to: CGPoint(x: 20.0205, y: 9.9913))
        p.addCurve(to: CGPoint(x: 22.2531, y: 14.258), control1: CGPoint(x: 21.5281, y: 10.8612), control2: CGPoint(x: 22.3979, y: 12.5234))
        p.addCurve(to: CGPoint(x: 19.344, y: 18.0955), control1: CGPoint(x: 22.1083, y: 15.9926), control2: CGPoint(x: 20.975, y: 17.4876))
        p.addLine(to: CGPoint(x: 19.344, y: 12.4183))
        p.addCurve(to: CGPoint(x: 18.937, y: 11.7513), control1: CGPoint(x: 19.3355, y: 12.1397), control2: CGPoint(x: 19.1808, y: 11.8863))
        p.closeSubpath()
        p.move(to: CGPoint(x: 20.9478, y: 8.7283))
        p.addLine(to: CGPoint(x: 20.8058, y: 8.6431))
        p.addLine(to: CGPoint(x: 16.0323, y: 5.8613))
        p.addCurve(to: CGPoint(x: 15.2469, y: 5.8613), control1: CGPoint(x: 15.7898, y: 5.719), control2: CGPoint(x: 15.4894, y: 5.719))
        p.addLine(to: CGPoint(x: 9.409, y: 9.2297))
        p.addLine(to: CGPoint(x: 9.409, y: 6.8974))
        p.addCurve(to: CGPoint(x: 9.4374, y: 6.8359), control1: CGPoint(x: 9.4065, y: 6.8732), control2: CGPoint(x: 9.4174, y: 6.8496))
        p.addLine(to: CGPoint(x: 14.2677, y: 4.0493))
        p.addCurve(to: CGPoint(x: 19.0877, y: 4.2578), control1: CGPoint(x: 15.779, y: 3.1787), control2: CGPoint(x: 17.6573, y: 3.2599))
        p.addCurve(to: CGPoint(x: 20.9479, y: 8.7093), control1: CGPoint(x: 20.5182, y: 5.2556), control2: CGPoint(x: 21.2431, y: 6.9903))
        p.closeSubpath()
        p.move(to: CGPoint(x: 8.3065, y: 12.863))
        p.addLine(to: CGPoint(x: 6.2865, y: 11.6992))
        p.addCurve(to: CGPoint(x: 6.2485, y: 11.6425), control1: CGPoint(x: 6.266, y: 11.6869), control2: CGPoint(x: 6.2521, y: 11.6661))
        p.addLine(to: CGPoint(x: 6.2485, y: 6.0742))
        p.addCurve(to: CGPoint(x: 8.8397, y: 2.0054), control1: CGPoint(x: 6.2508, y: 4.3304), control2: CGPoint(x: 7.2605, y: 2.7449))
        p.addCurve(to: CGPoint(x: 13.6242, y: 2.6205), control1: CGPoint(x: 10.419, y: 1.2659), control2: CGPoint(x: 12.2833, y: 1.5056))
        p.addLine(to: CGPoint(x: 13.4822, y: 2.701))
        p.addLine(to: CGPoint(x: 8.704, y: 5.459))
        p.addCurve(to: CGPoint(x: 8.3113, y: 6.1403), control1: CGPoint(x: 8.4621, y: 5.6009), control2: CGPoint(x: 8.3128, y: 5.8598))
        p.closeSubpath()
        p.move(to: CGPoint(x: 9.4041, y: 10.4976))
        p.addLine(to: CGPoint(x: 12.0061, y: 8.9978))
        p.addLine(to: CGPoint(x: 14.613, y: 10.4976))
        p.addLine(to: CGPoint(x: 14.613, y: 13.497))
        p.addLine(to: CGPoint(x: 12.0156, y: 14.9967))
        p.addLine(to: CGPoint(x: 9.4089, y: 13.497))
        p.closeSubpath()
        return p.copy() ?? p
    }()
}
