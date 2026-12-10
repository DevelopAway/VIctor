import AppKit

/// The performance display in the picture, Glas theme (v10): a small glass card with only what matters while playing.
/// Drawn with CoreGraphics into one bitmap when the numbers change (once a second; the detailed card with its gliding
/// Takt strip 30 times a second); the picture shader only blends it in, so it costs next to nothing per frame. Colours and type follow ui/app/themes/v10-glas.html.
struct GlasHud {
    enum State { case ok, warn, off }
    var title = "VIctor", detail = ""   // "VIctor" · preset or mode
    var fps = "–", game = "–"           // output fps, game fps
    var latency = "–", punkt = "–", stalls = "–"
    var state = State.ok, punktWarn = false, stallsWarn = false
    var footer = ""                     // stand · GPU (detailed: the keys)
    // Detailed level (H twice): more numbers and the Takt strip, the card redrawn 30 times a second while it shows.
    var rows: [(label: String, value: String, warn: Bool)] = []
    var factor = "", lag = "", standName = ""
    var shown: [Double] = [], now = 0.0  // display times (s) of the last pictures, and now
    var target = 16.7, tick = 5.6        // ms per output picture, per display refresh
}

/// Premultiplied BGRA bitmap (top row first): the card (if any) and a toast pill below it (if any). Nil: nothing to show.
func drawGlasHud(_ card: GlasHud?, toast: String, scale s: CGFloat) -> (pixels: [UInt8], w: Int, h: Int)? {
    guard card != nil || !toast.isEmpty else { return nil }
    // Detailed card: everything but the gliding strip changes about once a second; that part is kept and only the strip
    // is drawn 30 times a second onto a copy (~0.3 ms instead of ~7 ms for the whole card).
    let key = card.flatMap { c in c.rows.isEmpty ? nil : [c.title, c.detail, c.fps, c.game, c.latency, c.punkt, c.stalls, c.footer, c.factor, c.lag,
                                                          c.standName, "\(c.rows.map { "\($0)" })", "\(c.state)\(c.punktWarn)\(c.stallsWarn)", toast, "\(s)"].joined(separator: "|") }
    if let key, let k = glasCache, k.key == key {
        var px = k.pixels
        glasStrip(&px, k.w, k.h, card!, s)
        return (px, k.w, k.h)
    }
    func rgba(_ r: Int, _ g: Int, _ b: Int, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: a) }
    let text1 = rgba(237, 239, 241), text2 = rgba(196, 200, 204), text3 = rgba(142, 146, 151)
    let accent = rgba(108, 176, 255), warn = rgba(255, 199, 58), error = rgba(255, 100, 95)
    func font(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let f = NSFont.systemFont(ofSize: size * s, weight: weight)  // SF Pro, digits of equal width so numbers do not wobble
        return NSFont(descriptor: f.fontDescriptor.addingAttributes([.featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                                                                         NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]]), size: size * s) ?? f
    }
    func str(_ t: String, _ f: NSFont, _ c: NSColor, kern: CGFloat = 0) -> NSAttributedString {
        NSAttributedString(string: t, attributes: [.font: f, .foregroundColor: c, .kern: kern * s])
    }

    let detailed = !(card?.rows.isEmpty ?? true)
    let margin = 14 * s, cardW = (detailed ? 312 : 232) * s
    let cardH = card == nil ? 0 : (detailed ? 252 : card!.footer.isEmpty ? 136 : 156) * s
    let toastText = toast.isEmpty ? nil : str(toast.replacingOccurrences(of: "\n", with: "  ·  "), font(13, .medium), text1)
    let toastH = toastText == nil ? 0 : 32 * s, gap = card != nil && toastText != nil ? 8 * s : 0
    let toastW = toastText.map { $0.size().width + 32 * s } ?? 0
    let w = Int(ceil(max(cardW, toastW) + 2 * margin)), h = Int(ceil(cardH + gap + toastH + 2 * margin))
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
    ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)  // top-left origin, like the page
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    defer { NSGraphicsContext.restoreGraphicsState() }

    /// Glass: a tint dense enough to read on any game picture without blur (blur would cost a pass per frame),
    /// a soft shadow to lift it off bright scenes, a hairline and a faint top highlight like the theme's panels.
    func glass(_ r: CGRect, radius: CGFloat) {
        let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 6 * s), blur: 18 * s, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.addPath(path); ctx.setFillColor(rgba(24, 26, 29, 0.82).cgColor); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState(); ctx.addPath(path); ctx.clip()
        let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [NSColor.white.withAlphaComponent(0.07).cgColor, NSColor.white.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: r.minY), end: CGPoint(x: 0, y: r.minY + 40 * s), options: [])
        ctx.restoreGState()
        ctx.addPath(CGPath(roundedRect: r.insetBy(dx: 0.5 * s, dy: 0.5 * s), cornerWidth: radius - 0.5 * s, cornerHeight: radius - 0.5 * s, transform: nil))
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor); ctx.setLineWidth(1 * s); ctx.strokePath()
    }

    if let c = card, detailed {
        let x0 = margin, y0 = margin, pad = 16 * s, innerW = cardW - 2 * pad
        glass(CGRect(x: x0, y: y0, width: cardW, height: cardH), radius: 18 * s)
        // Header: status dot, name · preset · lag, the stand quiet on the right.
        let dot = c.state == .ok ? accent : c.state == .warn ? warn : error
        ctx.setFillColor(dot.cgColor); ctx.fillEllipse(in: CGRect(x: x0 + pad, y: y0 + 18 * s, width: 7 * s, height: 7 * s))
        let head = NSMutableAttributedString(attributedString: str(c.title, font(13, .semibold), text1))
        for part in [c.detail, c.lag] where !part.isEmpty { head.append(str("  ·  " + part, font(13, .regular), text2)) }
        head.draw(at: CGPoint(x: x0 + pad + 14 * s, y: y0 + 13 * s))
        let st = str(c.standName, font(10, .medium), text3)
        st.draw(at: CGPoint(x: x0 + cardW - pad - st.size().width, y: y0 + 15 * s))
        // Hero: output fps large, "aus 30 fps" and the multiplier as an accent pill.
        let big = str(c.fps, font(40, .semibold), text1, kern: -1)
        big.draw(at: CGPoint(x: x0 + pad - 2 * s, y: y0 + 30 * s))
        let unit = str("fps", font(14, .medium), text2)
        unit.draw(at: CGPoint(x: x0 + pad + big.size().width + 4 * s, y: y0 + 54 * s))
        let from = str("from " + c.game, font(12, .regular), text3)
        from.draw(at: CGPoint(x: x0 + pad + big.size().width + unit.size().width + 12 * s, y: y0 + 55 * s))
        if !c.factor.isEmpty {
            let f = str(c.factor, font(13, .bold), accent), fw = f.size().width + 18 * s, r = CGRect(x: x0 + cardW - pad - fw, y: y0 + 44 * s, width: fw, height: 24 * s)
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: 12 * s, cornerHeight: 12 * s, transform: nil))
            ctx.setFillColor(accent.withAlphaComponent(0.16).cgColor); ctx.fillPath()
            f.draw(at: CGPoint(x: r.minX + 9 * s, y: r.midY - f.size().height / 2))
        }
        let gy = y0 + 84 * s, gh = 26 * s  // the strip itself: glasStrip
        str("Cadence · 6 s", font(10, .regular), text3).draw(at: CGPoint(x: x0 + pad, y: gy + gh + 3 * s))
        let cap = str(c.punkt + " on time", font(10, .medium), c.punktWarn ? warn : text3)
        cap.draw(at: CGPoint(x: x0 + cardW - pad - cap.size().width, y: gy + gh + 3 * s))
        // Hairline, then two rows of three numbers.
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.10).cgColor)
        ctx.fill(CGRect(x: x0 + pad, y: y0 + 136 * s, width: innerW, height: 1 * s))
        let colW = innerW / 3
        for (i, r) in c.rows.prefix(6).enumerated() {
            let x = x0 + pad + CGFloat(i % 3) * colW, y = y0 + (146 + CGFloat(i / 3) * 40) * s
            str(r.label, font(11, .regular), text3).draw(at: CGPoint(x: x, y: y))
            str(r.value, font(15, .semibold), r.warn ? warn : text1).draw(at: CGPoint(x: x, y: y + 15 * s))
        }
        str(c.footer, font(10, .regular), text3.withAlphaComponent(0.8)).draw(at: CGPoint(x: x0 + pad, y: y0 + 230 * s))
    } else if let c = card {
        let x0 = margin, y0 = margin, pad = 16 * s
        glass(CGRect(x: x0, y: y0, width: cardW, height: cardH), radius: 16 * s)
        // Row 1: status dot, name, preset.
        let dot = c.state == .ok ? accent : c.state == .warn ? warn : error
        ctx.setFillColor(dot.cgColor); ctx.fillEllipse(in: CGRect(x: x0 + pad, y: y0 + 18 * s, width: 7 * s, height: 7 * s))
        let head = NSMutableAttributedString(attributedString: str(c.title, font(13, .semibold), text1))
        if !c.detail.isEmpty { head.append(str("  ·  " + c.detail, font(13, .regular), text2)) }
        head.draw(at: CGPoint(x: x0 + pad + 14 * s, y: y0 + 13 * s))
        // Row 2: the output rate large, the game's rate beside it.
        let big = str(c.fps, font(32, .semibold), text1, kern: -0.6)
        big.draw(at: CGPoint(x: x0 + pad - 1 * s, y: y0 + 33 * s))
        str("fps", font(13, .medium), text2).draw(at: CGPoint(x: x0 + pad + big.size().width + 4 * s, y: y0 + 51 * s))
        let game = str("Game " + c.game, font(12, .regular), text3)
        game.draw(at: CGPoint(x: x0 + cardW - pad - game.size().width, y: y0 + 52 * s))
        // Hairline, then three numbers.
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.10).cgColor)
        ctx.fill(CGRect(x: x0 + pad, y: y0 + 80 * s, width: cardW - 2 * pad, height: 1 * s))
        let colW = (cardW - 2 * pad) / 3
        for (i, (label, value, hot)) in [("Latency", c.latency, false), ("On time", c.punkt, c.punktWarn), ("Hitches/min", c.stalls, c.stallsWarn)].enumerated() {
            let x = x0 + pad + CGFloat(i) * colW
            str(label, font(11, .regular), text3).draw(at: CGPoint(x: x, y: y0 + 89 * s))
            str(value, font(15, .semibold), hot ? warn : text1).draw(at: CGPoint(x: x, y: y0 + 104 * s))
        }
        if !c.footer.isEmpty {  // stand and GPU, quiet: for comparing builds, not for playing
            let f = str(c.footer, font(10, .regular), text3.withAlphaComponent(0.8))
            f.draw(at: CGPoint(x: x0 + pad, y: y0 + 132 * s))
        }
    }
    if let toastText {
        let r = CGRect(x: margin, y: margin + cardH + gap, width: toastW, height: toastH)
        glass(r, radius: toastH / 2)
        toastText.draw(at: CGPoint(x: r.minX + 16 * s, y: r.midY - toastText.size().height / 2))
    }
    if let key, let card {
        glasCache = (key, pixels, w, h)
        glasStrip(&pixels, w, h, card, s)
    }
    return (pixels, w, h)
}

private var glasCache: (key: String, pixels: [UInt8], w: Int, h: Int)?

/// The detailed card's Takt strip, last ~6 s: one capsule per 100 ms, gliding (sub-slot offset); calm dots on time,
/// yellow late, red when a whole picture was missing. Drawn onto the card's pixels (layout as in drawGlasHud).
private func glasStrip(_ pixels: inout [UInt8], _ w: Int, _ h: Int, _ c: GlasHud, _ s: CGFloat) {
    pixels.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)
        func rgba(_ r: Int, _ g: Int, _ b: Int) -> NSColor { NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1) }
        let text1 = rgba(237, 239, 241), warn = rgba(255, 199, 58), error = rgba(255, 100, 95)
        let x0 = 14 * s, y0 = 14 * s, pad = 16 * s, cardW = 312 * s, innerW = cardW - 2 * pad
        // Takt strip, last ~6 s: one capsule per 100 ms, gliding (sub-slot offset); calm dots on time, yellow late,
        // red when a whole picture was missing. Caption: punctuality.
        let gy = y0 + 84 * s, gh = 26 * s, slot = 0.1, pitch = 4 * s, bw = 2 * s
        let n = Int(innerW / pitch), lagS = 0.12, tNow = c.now - lagS
        let cur = Int(floor(tNow / slot)), frac = CGFloat(tNow / slot - floor(tNow / slot))
        var sev = [Int](repeating: -1, count: n + 1)
        let hangMs = 2 * c.target - 1.5, lateMs = c.target + c.tick / 2
        for (i, t) in c.shown.enumerated() where i > 0 {
            let k = n - (cur - Int(floor(t / slot))); guard k >= 0, k <= n else { continue }
            let gap = (t - c.shown[i - 1]) * 1000
            sev[k] = max(sev[k], gap >= hangMs ? 2 : gap > lateMs ? 1 : 0)
        }
        ctx.saveGState(); ctx.clip(to: CGRect(x: x0 + pad, y: gy - 2 * s, width: innerW, height: gh + 4 * s))
        let mid = gy + gh / 2
        for k in 0...n where sev[k] >= 0 {
            let v = sev[k], hh = [3, 12, 22][v] * s, x = x0 + pad + innerW - (CGFloat(n - k) + frac) * pitch - bw
            let color = v == 0 ? text1.withAlphaComponent(0.18 + 0.42 * CGFloat(k) / CGFloat(n)) : v == 1 ? warn : error
            ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: mid - hh / 2, width: bw, height: hh), cornerWidth: bw / 2, cornerHeight: bw / 2, transform: nil))
            ctx.setFillColor(color.cgColor); ctx.fillPath()
        }
        ctx.restoreGState()
    }
}
