import Cocoa

/// 自绘高分矢量品牌小图标与顶部菜单栏组合视图（Retina 像素级锐利，自动随浅/深色壁纸自适应配色）
enum QuotaBrandIcons {
    /// 三家低饱和品牌色：浅色菜单栏沉稳高可读，深色菜单栏清透柔和
    static func brandColor(for provider: MenuQuotaProvider) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            switch provider {
            case .gemini:
                return isDark
                    ? NSColor(srgbRed: 0.43, green: 0.65, blue: 1.00, alpha: 1.0)
                    : NSColor(srgbRed: 0.17, green: 0.42, blue: 0.90, alpha: 1.0)
            case .claude:
                return isDark
                    ? NSColor(srgbRed: 0.93, green: 0.56, blue: 0.39, alpha: 1.0)
                    : NSColor(srgbRed: 0.82, green: 0.38, blue: 0.21, alpha: 1.0)
            case .gpt:
                return isDark
                    ? NSColor(srgbRed: 0.26, green: 0.80, blue: 0.65, alpha: 1.0)
                    : NSColor(srgbRed: 0.07, green: 0.56, blue: 0.43, alpha: 1.0)
            }
        }
    }

    /// 返回单家品牌矢量图标（供弹窗卡片行与菜单栏共用）；自动拦截零、负数与非有限尺寸
    static func iconImage(for provider: MenuQuotaProvider, size: CGFloat = 13) -> NSImage {
        let safeSize = (size.isFinite && size > 0) ? size : 13
        let img = NSImage(size: NSSize(width: safeSize, height: safeSize), flipped: false) { rect in
            drawBrandGlyph(provider, in: rect)
            return true
        }
        img.isTemplate = false
        return img
    }

    /// 渲染顶部菜单栏整体组合图（无小爪子、无中间竖线、数字统一使用系统文字色：蓝双星 64%  橙星芒 100%  绿花结 12%）
    static func statusBarImage(items: [MenuQuotaBarItem]) -> NSImage? {
        guard !items.isEmpty else { return nil }
        let barHeight: CGFloat = 18
        let iconSize: CGFloat = 12.5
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
            let text = "\(item.percent)%"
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

                let textColor: NSColor = seg.item.stale
                    ? NSColor.labelColor.withAlphaComponent(0.68)
                    : .labelColor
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

    // MARK: - 矢量图标绘制（全部预留半线宽安全内边距，绝不裁切边界）

    private static func drawBrandGlyph(_ provider: MenuQuotaProvider, in rect: NSRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        let color = brandColor(for: provider)
        switch provider {
        case .gemini:
            drawGeminiTwinSparkles(in: rect, color: color)
        case .claude:
            drawClaudeBurst(in: rect, color: color)
        case .gpt:
            drawOpenAIKnot(in: rect, color: color)
        }
    }

    /// Gemini：一大一小双四芒星（边界安全：主星 0.40±0.37、副星 0.78±0.19 均严格落于 [0, 1] 内）
    private static func drawGeminiTwinSparkles(in rect: NSRect, color: NSColor) {
        let s = min(rect.width, rect.height)
        let ox = rect.minX + (rect.width - s) / 2
        let oy = rect.minY + (rect.height - s) / 2

        color.setFill()
        fourPointStar(center: NSPoint(x: ox + s * 0.40, y: oy + s * 0.42), outerRadius: s * 0.37).fill()
        color.withAlphaComponent(0.88).setFill()
        fourPointStar(center: NSPoint(x: ox + s * 0.78, y: oy + s * 0.78), outerRadius: s * 0.19).fill()
    }

    private static func fourPointStar(center c: NSPoint, outerRadius r: CGFloat) -> NSBezierPath {
        let p = NSBezierPath()
        let k = r * 0.20
        p.move(to: NSPoint(x: c.x, y: c.y + r))
        p.curve(to: NSPoint(x: c.x + r, y: c.y),
                controlPoint1: NSPoint(x: c.x + k * 0.25, y: c.y + k * 1.1),
                controlPoint2: NSPoint(x: c.x + k * 1.1, y: c.y + k * 0.25))
        p.curve(to: NSPoint(x: c.x, y: c.y - r),
                controlPoint1: NSPoint(x: c.x + k * 1.1, y: c.y - k * 0.25),
                controlPoint2: NSPoint(x: c.x + k * 0.25, y: c.y - k * 1.1))
        p.curve(to: NSPoint(x: c.x - r, y: c.y),
                controlPoint1: NSPoint(x: c.x - k * 0.25, y: c.y - k * 1.1),
                controlPoint2: NSPoint(x: c.x - k * 1.1, y: c.y - k * 0.25))
        p.curve(to: NSPoint(x: c.x, y: c.y + r),
                controlPoint1: NSPoint(x: c.x - k * 1.1, y: c.y + k * 0.25),
                controlPoint2: NSPoint(x: c.x - k * 0.25, y: c.y + k * 1.1))
        p.close()
        return p
    }

    /// Claude：Anthropic 经典有机放射星芒（严格扣除半线宽圆头留边，确保最外缘 ≤ 0.48s < 0.5s）
    private static func drawClaudeBurst(in rect: NSRect, color: NSColor) {
        let s = min(rect.width, rect.height)
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let lineW = max(1.0, min(s * 0.105, s * 0.16))
        let maxTipR = max(0, s * 0.5 - lineW * 0.5 - 0.2)
        let rays: [(angleDeg: CGFloat, lengthRatio: CGFloat)] = [
            (90, 0.42), (52, 0.35), (16, 0.41), (-20, 0.34), (-56, 0.41),
            (-92, 0.37), (-128, 0.42), (-164, 0.35), (160, 0.41), (125, 0.34)
        ]
        color.setStroke()
        let path = NSBezierPath()
        path.lineWidth = lineW
        path.lineCapStyle = .round
        let inner = min(s * 0.08, maxTipR)
        for ray in rays {
            let rad = ray.angleDeg * .pi / 180
            let dx = cos(rad), dy = sin(rad)
            let tipR = min(s * ray.lengthRatio, maxTipR)
            path.move(to: NSPoint(x: center.x + dx * inner, y: center.y + dy * inner))
            path.line(to: NSPoint(x: center.x + dx * tipR, y: center.y + dy * tipR))
        }
        path.stroke()

        color.setFill()
        let coreR = s * 0.13
        NSBezierPath(ovalIn: NSRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2)).fill()
    }

    /// GPT / OpenAI：经典六瓣交织花结（最外缘 = orbitR + ringR + lineW/2 ≤ 0.465s < 0.5s，零裁切）
    private static func drawOpenAIKnot(in rect: NSRect, color: NSColor) {
        let s = min(rect.width, rect.height)
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let lineW = max(1.0, min(s * 0.10, s * 0.15))
        let maxOuter = max(0, s * 0.5 - lineW * 0.5 - 0.2)
        let ringR = min(s * 0.205, maxOuter * 0.5)
        let orbitR = min(s * 0.205, maxOuter - ringR)

        color.setStroke()
        for i in 0..<6 {
            let baseAngle = (CGFloat(i) * 60.0 + 30.0) * .pi / 180.0
            let petalCenter = NSPoint(
                x: center.x + cos(baseAngle) * orbitR,
                y: center.y + sin(baseAngle) * orbitR
            )
            let arc = NSBezierPath()
            arc.lineWidth = lineW
            arc.lineCapStyle = .round
            let startDeg = CGFloat(i) * 60.0 - 40.0
            let endDeg = CGFloat(i) * 60.0 + 152.0
            arc.appendArc(withCenter: petalCenter, radius: ringR, startAngle: startDeg, endAngle: endDeg, clockwise: false)
            arc.stroke()
        }
    }
}
