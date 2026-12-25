import AppKit
import CoreText
import QuartzCore
import SwiftUI

/// Layout preset for the matrix/ASCII wave canvas.
enum MatrixWavePresentation: Equatable {
    /// Compact horizontal visualizer for MiniRecorder and NotchRecorder pills.
    case compactPill
    /// Wide dark obsidian voice-note stage for the Onboarding Try It card.
    case stageCard
}

/// High-framerate AppKit/CoreGraphics dot-matrix & ASCII soundwave with luminous particle-to-text condensation.
/// Driven by `CADisplayLink` so audio frames never invalidate the SwiftUI view hierarchy.
struct MatrixWaveView: NSViewRepresentable {
    let phase: MatrixWavePhase
    let texture: MatrixWaveTexture
    let presentation: MatrixWavePresentation
    let audioMeterProvider: () -> AudioMeter
    let statusText: String
    let prefersSubtleAmbientWave: Bool

    init(
        phase: MatrixWavePhase,
        texture: MatrixWaveTexture = .hybrid,
        presentation: MatrixWavePresentation = .compactPill,
        audioMeterProvider: @escaping () -> AudioMeter,
        statusText: String = "",
        prefersSubtleAmbientWave: Bool = false
    ) {
        self.phase = phase
        self.texture = texture
        self.presentation = presentation
        self.audioMeterProvider = audioMeterProvider
        self.statusText = statusText
        self.prefersSubtleAmbientWave = prefersSubtleAmbientWave
    }

    func makeNSView(context: Context) -> MatrixWaveCanvasNSView {
        let view = MatrixWaveCanvasNSView(frame: .zero)
        view.configure(
            phase: phase,
            texture: texture,
            presentation: presentation,
            audioMeterProvider: audioMeterProvider,
            statusText: statusText,
            prefersSubtleAmbientWave: prefersSubtleAmbientWave
        )
        return view
    }

    func updateNSView(_ view: MatrixWaveCanvasNSView, context: Context) {
        view.configure(
            phase: phase,
            texture: texture,
            presentation: presentation,
            audioMeterProvider: audioMeterProvider,
            statusText: statusText,
            prefersSubtleAmbientWave: prefersSubtleAmbientWave
        )
    }

    static func dismantleNSView(_ view: MatrixWaveCanvasNSView, coordinator: ()) {
        view.stop()
    }
}

// MARK: - Native Canvas NSView

@MainActor
final class MatrixWaveCanvasNSView: NSView {
    private var engine = MatrixWaveEngine()
    private var phase: MatrixWavePhase = .idle
    private var texture: MatrixWaveTexture = .hybrid
    private var presentation: MatrixWavePresentation = .compactPill
    private var audioMeterProvider: (() -> AudioMeter)?
    private var statusText: String = ""
    private var prefersSubtleAmbientWave: Bool = false

    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0

    // Cached CoreText ASCII glyph table for zero-allocation frame draws.
    private var cachedGlyphFontSize: CGFloat = 0
    private var asciiCTFont: CTFont?
    private var asciiGlyphs: [CGGlyph] = []
    private var asciiAdvances: [CGSize] = []
    private var asciiAscent: CGFloat = 0

    // Cached glyph ink targets for particle-to-text condensation.
    private struct TargetCacheKey: Equatable {
        let text: String
        let widthBucket: Int
        let heightBucket: Int
        let presentation: MatrixWavePresentation
    }
    private var targetCacheKey: TargetCacheKey?
    private var cachedTargets: [MatrixWavePoint] = []
    private var cachedLabelOrigin: CGPoint = .zero
    private var cachedLabelSize: CGSize = .zero
    private var cachedLabelFont: CTFont?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        engine.prewarm(phase: .idle, steps: 16)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        phase: MatrixWavePhase,
        texture: MatrixWaveTexture,
        presentation: MatrixWavePresentation,
        audioMeterProvider: @escaping () -> AudioMeter,
        statusText: String,
        prefersSubtleAmbientWave: Bool
    ) {
        let needsTargetRefresh =
            self.statusText != statusText || self.presentation != presentation
        let phaseChanged = self.phase != phase
        let textureChanged = self.texture != texture

        self.phase = phase
        self.texture = texture
        self.presentation = presentation
        self.audioMeterProvider = audioMeterProvider
        self.statusText = statusText
        self.prefersSubtleAmbientWave = prefersSubtleAmbientWave

        applyEngineGeometry()

        if needsTargetRefresh {
            targetCacheKey = nil
        }
        if phaseChanged || textureChanged || needsTargetRefresh {
            rebuildTargetsIfNeeded()
            needsDisplay = true
        }
        updateDisplayLink()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scale = window?.backingScaleFactor {
            layer?.contentsScale = scale
        }
        updateDisplayLink()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor {
            layer?.contentsScale = scale
        }
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        applyEngineGeometry()
        targetCacheKey = nil
        rebuildTargetsIfNeeded()
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func stop() {
        link?.invalidate()
        link = nil
        lastTimestamp = 0
    }

    /// Deterministic frame advance for offscreen snapshot verification and tests.
    func advanceForVerification(
        steps: Int,
        dt: Double = 1.0 / 60.0,
        meter: AudioMeter,
        reducedMotion: Bool = false
    ) {
        applyEngineGeometry()
        rebuildTargetsIfNeeded()
        let maxP = presentation == .stageCard ? 190 : 120
        for _ in 0..<steps {
            engine.step(
                dt: dt,
                phase: phase,
                audioMeter: meter,
                reducedMotion: reducedMotion,
                targetPoints: cachedTargets,
                maxParticles: maxP
            )
        }
        needsDisplay = true
    }

    // MARK: - DisplayLink

    fileprivate func tick(timestamp: CFTimeInterval) {
        guard window != nil else {
            stop()
            return
        }

        let dt: Double
        if lastTimestamp == 0 {
            dt = 1.0 / 60.0
        } else {
            dt = min(0.05, max(0.001, timestamp - lastTimestamp))
        }
        lastTimestamp = timestamp

        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let rawMeter: AudioMeter
        if phase == .recording {
            rawMeter = audioMeterProvider?() ?? AudioMeter(averagePower: 0, peakPower: 0)
        } else if prefersSubtleAmbientWave && phase == .idle {
            // Subtle breathing envelope in onboarding preview before the user speaks.
            rawMeter = AudioMeter(averagePower: 0.14, peakPower: 0.18)
        } else {
            rawMeter = AudioMeter(averagePower: 0, peakPower: 0)
        }

        rebuildTargetsIfNeeded()
        let maxParticles = presentation == .stageCard ? 200 : 128
        engine.step(
            dt: dt,
            phase: phase,
            audioMeter: rawMeter,
            reducedMotion: reduced,
            targetPoints: cachedTargets,
            maxParticles: maxParticles
        )

        needsDisplay = true
    }

    private func updateDisplayLink() {
        guard window != nil else {
            stop()
            return
        }

        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldRun = !(reduced && phase == .idle && !prefersSubtleAmbientWave)
        guard shouldRun else {
            stop()
            needsDisplay = true
            return
        }

        guard link == nil else { return }
        lastTimestamp = 0
        let newLink = displayLink(
            target: MatrixWaveDisplayLinkProxy(self),
            selector: #selector(MatrixWaveDisplayLinkProxy.tick(_:))
        )
        newLink.preferredFrameRateRange = LayerMotion.smoothFrameRate
        newLink.add(to: .main, forMode: .common)
        link = newLink
    }

    // MARK: - Geometry & Glyph Caches

    private func applyEngineGeometry() {
        switch presentation {
        case .compactPill:
            engine.waveBottomY = phase.isProcessing ? 0.94 : 0.92
            engine.waveMaxHeightRatio = phase.isProcessing ? 0.34 : 0.84
            engine.idleBaseEnergy = 0.14
        case .stageCard:
            engine.waveBottomY = 0.93
            engine.waveMaxHeightRatio = phase.isProcessing ? 0.36 : 0.58
            engine.idleBaseEnergy = prefersSubtleAmbientWave ? 0.30 : 0.16
        }
    }

    private func ensureAsciiGlyphCache(fontSize: CGFloat) {
        guard abs(cachedGlyphFontSize - fontSize) > 0.05 || asciiCTFont == nil else { return }
        cachedGlyphFontSize = fontSize
        let nsFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold)
        let ctFont = nsFont as CTFont
        asciiCTFont = ctFont
        asciiAscent = CTFontGetAscent(ctFont)

        let chars = MatrixWaveEngine.asciiRamp
        var utf16 = chars.map { ch -> UniChar in
            ch.utf16.first ?? 46
        }
        var glyphs = Array(repeating: CGGlyph(0), count: chars.count)
        CTFontGetGlyphsForCharacters(ctFont, &utf16, &glyphs, chars.count)
        var advances = Array(repeating: CGSize.zero, count: chars.count)
        CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyphs, &advances, chars.count)

        asciiGlyphs = glyphs
        asciiAdvances = advances
    }

    private var activeCondensingLabel: String {
        if !statusText.isEmpty {
            return statusText
        }
        switch phase {
        case .transcribing:
            return String(localized: "Transcribing")
        case .enhancing:
            return String(localized: "Enhancing")
        default:
            return ""
        }
    }

    private func rebuildTargetsIfNeeded() {
        let w = bounds.width
        let h = bounds.height
        guard w > 12, h > 12 else { return }

        let label = activeCondensingLabel
        let key = TargetCacheKey(
            text: label,
            widthBucket: Int(w.rounded()),
            heightBucket: Int(h.rounded()),
            presentation: presentation
        )
        guard key != targetCacheKey else { return }
        targetCacheKey = key

        guard !label.isEmpty else {
            cachedTargets = []
            cachedLabelFont = nil
            return
        }

        let fontSize: CGFloat
        let fontWeight: NSFont.Weight
        switch presentation {
        case .compactPill:
            fontSize = min(11.5, max(9.5, h * 0.36))
            fontWeight = .medium
        case .stageCard:
            fontSize = w < 420 ? 15.0 : 17.5
            fontWeight = .regular
        }

        let nsFont = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        let ctFont = nsFont as CTFont
        cachedLabelFont = ctFont

        let maxLabelWidth: CGFloat = presentation == .compactPill ? max(40, w - 8) : max(120, w - 248)
        let truncatedLabel = truncatedToFit(label, font: nsFont, maxWidth: maxLabelWidth)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: nsFont,
            .foregroundColor: NSColor.white,
        ]
        let attrStr = NSAttributedString(string: truncatedLabel, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let lineHeight = ceil(ascent + descent)
        cachedLabelSize = CGSize(width: ceil(lineWidth), height: max(12, lineHeight))

        switch presentation {
        case .compactPill:
            let originX = max(4, (w - lineWidth) * 0.5)
            let baselineY = max(ascent + 2, h * 0.44)
            cachedLabelOrigin = CGPoint(x: originX, y: baselineY)
        case .stageCard:
            let originX: CGFloat = w < 420 ? 16 : 22
            let baselineY: CGFloat = (w < 420 ? 18 : 22) + ascent
            cachedLabelOrigin = CGPoint(x: originX, y: baselineY)
        }

        // Sample actual glyph ink pixels offscreen so condensation particles land directly on real letter strokes.
        let pad: Int = 3
        let bmpW = max(12, Int(ceil(lineWidth)) + pad * 2)
        let bmpH = max(12, Int(ceil(ascent + descent)) + pad * 2)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let offscreen = CGContext(
            data: nil,
            width: bmpW,
            height: bmpH,
            bitsPerComponent: 8,
            bytesPerRow: bmpW,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let rawData = offscreen.data else {
            cachedTargets = fallbackRibbonTargets()
            return
        }

        offscreen.setFillColor(gray: 0, alpha: 1)
        offscreen.fill(CGRect(x: 0, y: 0, width: bmpW, height: bmpH))
        offscreen.setFillColor(gray: 1, alpha: 1)
        offscreen.textMatrix = .identity
        offscreen.textPosition = CGPoint(x: CGFloat(pad), y: CGFloat(pad) + descent)
        CTLineDraw(line, offscreen)

        let bytes = rawData.assumingMemoryBound(to: UInt8.self)
        var ink: [(Int, Int, Float)] = []
        ink.reserveCapacity(bmpW * bmpH / 4)
        for py in 0..<bmpH {
            let rowOffset = py * bmpW
            for px in 0..<bmpW {
                let v = bytes[rowOffset + px]
                if v > 78 {
                    ink.append((px, py, Float(v) / 255.0))
                }
            }
        }

        guard !ink.isEmpty else {
            cachedTargets = fallbackRibbonTargets()
            return
        }

        let targetCount = presentation == .stageCard
            ? min(160, max(56, ink.count / 3))
            : min(96, max(44, ink.count / 2))

        var sampled: [MatrixWavePoint] = []
        sampled.reserveCapacity(targetCount)
        let topOfGlyph = cachedLabelOrigin.y - ascent
        for k in 0..<targetCount {
            let idx = min(ink.count - 1, (k * ink.count) / targetCount)
            let (px, py, weight) = ink[idx]
            // Offscreen CGContext is bottom-up; convert py to top-down view coordinates.
            let viewX = cachedLabelOrigin.x + CGFloat(px - pad)
            let viewY = topOfGlyph + CGFloat((bmpH - 1 - py) - pad)
            let nx = MatrixWaveEngine.clamp(Float(viewX / w), 0.04, 0.96)
            let ny = MatrixWaveEngine.clamp(Float(viewY / h), 0.08, 0.88)
            sampled.append(MatrixWavePoint(x: nx, y: ny, weight: weight))
        }

        // Left-to-right sweep so condensation feels like ink materializing along reading order.
        sampled.sort { $0.x < $1.x }
        cachedTargets = sampled
    }

    private func fallbackRibbonTargets() -> [MatrixWavePoint] {
        (0..<40).map { i in
            let u = 0.24 + (Float(i) / 39.0) * 0.52
            let y: Float = presentation == .compactPill ? 0.34 : 0.26
            return MatrixWavePoint(x: u, y: y, weight: 0.9)
        }
    }

    private func truncatedToFit(_ text: String, font: NSFont, maxWidth: CGFloat) -> String {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        if (text as NSString).size(withAttributes: attrs).width <= maxWidth {
            return text
        }
        var chars = Array(text)
        while chars.count > 4 {
            chars.removeLast()
            let candidate = String(chars) + "…"
            if (candidate as NSString).size(withAttributes: attrs).width <= maxWidth {
                return candidate
            }
        }
        return text
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width
        let h = bounds.height
        guard w > 8, h > 8 else { return }

        ctx.saveGState()
        ctx.clear(bounds)

        let waveLeft: CGFloat
        let waveRight: CGFloat
        switch presentation {
        case .compactPill:
            waveLeft = 3
            waveRight = w - 3
        case .stageCard:
            waveLeft = w < 420 ? 12 : 18
            waveRight = w - (w < 420 ? 12 : 18)
        }
        let waveW = max(24, waveRight - waveLeft)
        let waveBottom = h * CGFloat(engine.waveBottomY)
        let waveMaxH = h * CGFloat(engine.waveMaxHeightRatio)

        // 1. Subtle ambient radial luminance beneath the wave peak.
        let crestX = waveLeft + CGFloat(engine.peakX) * waveW
        let crestH = CGFloat(engine.sampleWaveNormalized(at: engine.peakX)) * waveMaxH
        if crestH > 2.5 {
            drawAmbientGlow(
                in: ctx,
                center: CGPoint(x: crestX, y: waveBottom - crestH * 0.22),
                radius: waveW * 0.44,
                intensity: CGFloat(MatrixWaveEngine.clamp(engine.energy, 0.14, 1.0))
                    * (presentation == .stageCard ? 0.075 : 0.060)
            )
        }

        // 2. Dot-matrix / ASCII soundwave body.
        drawSoundwave(
            in: ctx,
            waveLeft: waveLeft,
            waveW: waveW,
            waveBottom: waveBottom,
            waveMaxH: waveMaxH
        )

        // 3. Crest micro-sparks during active speech.
        drawSparks(in: ctx, width: w, height: h)

        // 4. Condensing text with luminous halo (processing & stage settled states).
        if shouldDrawCanvasText {
            drawCondensingText(in: ctx)
        }

        // 5. Luminous arcing condensation particles + soft motion tails.
        drawParticles(in: ctx, width: w, height: h)

        ctx.restoreGState()
    }

    private var shouldDrawCanvasText: Bool {
        if presentation == .compactPill {
            return phase.isProcessing && !activeCondensingLabel.isEmpty
        }
        return !activeCondensingLabel.isEmpty
    }

    private func drawAmbientGlow(in ctx: CGContext, center: CGPoint, radius: CGFloat, intensity: CGFloat) {
        let clampedRadius = presentation == .compactPill
            ? min(radius, min(bounds.width * 0.38, bounds.height * 1.15))
            : min(radius, bounds.width * 0.42)
        let colors = [
            NSColor(white: 1.0, alpha: intensity).cgColor,
            NSColor(white: 1.0, alpha: intensity * 0.25).cgColor,
            NSColor(white: 1.0, alpha: 0.0).cgColor,
        ] as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0.0, 0.55, 1.0]
        ) else { return }

        ctx.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 1,
            endCenter: center,
            endRadius: max(10, clampedRadius),
            options: []
        )
    }

    private func drawSoundwave(
        in ctx: CGContext,
        waveLeft: CGFloat,
        waveW: CGFloat,
        waveBottom: CGFloat,
        waveMaxH: CGFloat
    ) {
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let isCompact = presentation == .compactPill
        let cellW: CGFloat
        let cellH: CGFloat
        let glyphSize: CGFloat

        switch (presentation, texture) {
        case (.compactPill, .ascii):
            cellW = 5.4
            cellH = 6.2
            glyphSize = 7.4
        case (.compactPill, .dotMatrix):
            cellW = 4.6
            cellH = 4.8
            glyphSize = 7.2
        case (.compactPill, .hybrid):
            cellW = 5.2
            cellH = 5.8
            glyphSize = 7.4
        case (.stageCard, .ascii):
            cellW = 6.0
            cellH = 8.4
            glyphSize = 8.6
        case (.stageCard, .dotMatrix):
            cellW = 6.2
            cellH = 6.2
            glyphSize = 8.2
        case (.stageCard, .hybrid):
            cellW = 5.8
            cellH = 7.0
            glyphSize = 8.2
        }

        if texture != .dotMatrix {
            ensureAsciiGlyphCache(fontSize: glyphSize)
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        }

        let cols = max(8, Int(floor(waveW / cellW)))
        let maxRows = Int(ceil(waveMaxH / cellH)) + 1
        let tick = reduced ? Float(0) : floor(Float(engine.time) * (texture == .dotMatrix ? 18 : 19))
        let rampLen = max(1, asciiGlyphs.count - 1)
        let processingDim: Float = phase.isProcessing ? 0.62 : 1.0

        for col in 0..<cols {
            let u = (Float(col) + 0.5) / Float(cols)
            let hNorm = engine.sampleWaveNormalized(at: u)
            let hPx = CGFloat(hNorm) * waveMaxH
            let x = waveLeft + (CGFloat(col) + 0.5) * cellW

            let distCenter = abs(u - engine.peakX)
            let centrality = exp(-0.5 * pow(distCenter / 0.25, 2))
            let baseFade = MatrixWaveEngine.smoothstep(u / 0.08) * MatrixWaveEngine.smoothstep((1 - u) / 0.08)

            // Baseline tail: subtle glowing dots or sparse punctuation extending to both edges.
            if hPx < 1.6 && baseFade > 0.06 {
                let tailY = waveBottom - cellH * 0.34
                let a0 = MatrixWaveEngine.clamp(
                    baseFade * (phase == .idle ? 0.24 : 0.34) * (0.45 + 0.55 * centrality) * processingDim,
                    0.05,
                    0.42
                )
                if texture == .ascii, let ctFont = asciiCTFont, !asciiGlyphs.isEmpty {
                    let chIdx = Int(MatrixWaveEngine.hash2(Float(col), tick * 0.3) * 8) % asciiGlyphs.count
                    drawAsciiGlyph(ctFont: ctFont, index: chIdx, center: CGPoint(x: x, y: tailY), alpha: CGFloat(a0), in: ctx)
                } else {
                    let r0: CGFloat = (isCompact ? 0.58 : 0.72) + CGFloat(centrality) * 0.38
                    ctx.setFillColor(gray: 1.0, alpha: CGFloat(a0))
                    ctx.fillEllipse(in: CGRect(x: x - r0, y: tailY - r0, width: r0 * 2, height: r0 * 2))
                }
                continue
            }

            let rowCount = min(maxRows, Int(ceil((hPx + cellH * 0.42) / cellH)))
            for row in 0..<rowCount {
                let ry = CGFloat(row) * cellH
                let y = waveBottom - ry - cellH * 0.34
                let above = ry - hPx
                if above > cellH * 0.52 { continue }

                let depth = MatrixWaveEngine.clamp(Float((hPx - ry) / max(10, hPx)), 0, 1)
                let crestFade: Float = above > 0 ? MatrixWaveEngine.clamp(Float(1 - above / (cellH * 0.62)), 0, 1) : 1
                let n1 = MatrixWaveEngine.hash2(Float(col) * 1.43 + Float(row) * 9.7, tick)
                let n2 = 0.5 + 0.5 * sin(Float(col) * 0.85 - Float(row) * 0.65 + Float(engine.time) * 5.0)
                let lum = MatrixWaveEngine.clamp(depth * 0.66 + centrality * 0.36 + (n1 - 0.5) * 0.20, 0, 1)

                let useAscii: Bool
                switch texture {
                case .ascii:
                    useAscii = true
                case .dotMatrix:
                    useAscii = false
                case .hybrid:
                    // Core vocal energy crystallizes into crisp ASCII glyphs; rim & soft bed stay glowing halftone dots.
                    useAscii = !phase.isProcessing && lum > 0.42 && hNorm > 0.16 && (row > 0 || centrality > 0.48)
                }

                if useAscii, let ctFont = asciiCTFont, !asciiGlyphs.isEmpty {
                    let charIdx = MatrixWaveEngine.clamp(Int(lum * Float(rampLen)), 0, rampLen)
                    var alpha = MatrixWaveEngine.clamp(
                        (0.18 + depth * 0.62 + centrality * 0.24) * crestFade * baseFade * processingDim,
                        0.06,
                        0.96
                    )
                    if row == 0 {
                        alpha = MatrixWaveEngine.clamp(alpha * 1.15, 0.12, 0.96)
                    }
                    // Delicate soft bloom only on peak core characters.
                    if lum > 0.78 && alpha > 0.76 {
                        let glowR: CGFloat = isCompact ? 2.4 : 3.4
                        ctx.setFillColor(gray: 1.0, alpha: CGFloat(alpha * 0.08))
                        ctx.fillEllipse(in: CGRect(x: x - glowR, y: y - glowR, width: glowR * 2, height: glowR * 2))
                    }
                    drawAsciiGlyph(ctFont: ctFont, index: charIdx, center: CGPoint(x: x, y: y), alpha: CGFloat(alpha), in: ctx)
                } else {
                    let cellEnergy = MatrixWaveEngine.clamp(depth * 0.64 + centrality * 0.36, 0, 1)
                    let sparkle = 0.54 + (1.14 - 0.54) * (n1 * 0.62 + n2 * 0.38)
                    let maxR: Float = isCompact ? 1.85 : 2.55
                    let rVal = MatrixWaveEngine.clamp(
                        (0.56 + cellEnergy * (isCompact ? 1.32 : 1.92)) * sparkle * crestFade,
                        0.42,
                        maxR
                    )
                    let alpha = MatrixWaveEngine.clamp(
                        (0.18 + cellEnergy * 0.80) * (0.68 + 0.38 * n1) * crestFade * baseFade * processingDim,
                        0.08,
                        0.97
                    )
                    let r = CGFloat(rVal)
                    if cellEnergy > 0.62 && r > (isCompact ? 1.25 : 1.85) && alpha > 0.66 {
                        let haloR = r * 1.78
                        ctx.setFillColor(gray: 1.0, alpha: CGFloat(alpha * 0.16))
                        ctx.fillEllipse(in: CGRect(x: x - haloR, y: y - haloR, width: haloR * 2, height: haloR * 2))
                    }
                    ctx.setFillColor(gray: 1.0, alpha: CGFloat(alpha))
                    ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
                }
            }
        }
    }

    private func drawAsciiGlyph(
        ctFont: CTFont,
        index: Int,
        center: CGPoint,
        alpha: CGFloat,
        in ctx: CGContext
    ) {
        var glyph = asciiGlyphs[index]
        let adv = asciiAdvances[index]
        var origin = CGPoint.zero
        ctx.saveGState()
        ctx.translateBy(x: center.x - adv.width * 0.5, y: center.y + asciiAscent * 0.34)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.setFillColor(gray: 1.0, alpha: alpha)
        CTFontDrawGlyphs(ctFont, &glyph, &origin, 1, ctx)
        ctx.restoreGState()
    }

    private func drawSparks(in ctx: CGContext, width: CGFloat, height: CGFloat) {
        guard !engine.sparks.isEmpty else { return }
        let baseRadius: CGFloat = presentation == .compactPill ? 0.95 : 1.25
        for sp in engine.sparks {
            let progress = sp.age / max(0.01, sp.life)
            let alpha = sin(progress * .pi) * 0.68
            if alpha <= 0.02 { continue }
            let x = CGFloat(sp.x) * width
            let y = CGFloat(sp.y) * height
            let r = baseRadius * CGFloat(sp.radiusScale)
            ctx.setFillColor(gray: 1.0, alpha: CGFloat(alpha))
            ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
    }

    private func drawCondensingText(in ctx: CGContext) {
        let label = activeCondensingLabel
        guard !label.isEmpty, let ctFont = cachedLabelFont else { return }

        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let nsFont = ctFont as NSFont
        let maxLabelWidth: CGFloat = presentation == .compactPill ? max(40, bounds.width - 8) : max(120, bounds.width - 248)
        let displayLabel = truncatedToFit(label, font: nsFont, maxWidth: maxLabelWidth)

        let textAlpha: CGFloat
        let glowBlur: CGFloat
        let glowAlpha: CGFloat

        switch phase {
        case .idle:
            let breathe = reduced ? 0.42 : (0.36 + 0.08 * sin(engine.time * 2.5))
            textAlpha = CGFloat(breathe)
            glowBlur = 0
            glowAlpha = 0
        case .recording:
            textAlpha = 0.90
            glowBlur = 0
            glowAlpha = 0
        case .transcribing:
            let ep = MatrixWaveEngine.smoothstep(engine.condenseProgress)
            let breathe = reduced ? 0.0 : (0.06 * sin(engine.time * 4.2))
            textAlpha = CGFloat(0.24 + 0.72 * ep + Float(breathe))
            glowBlur = reduced ? 0 : CGFloat((1 - ep) * 6.5 + 1.8)
            glowAlpha = CGFloat(0.55 * (1 - ep * 0.55))
        case .enhancing:
            let ep = MatrixWaveEngine.smoothstep(engine.condenseProgress)
            let breathe = reduced ? 0.0 : (0.07 * sin(engine.time * 4.8))
            textAlpha = CGFloat(0.36 + 0.60 * ep + Float(breathe))
            glowBlur = reduced ? 0 : CGFloat(2.4 + 2.2 * sin(engine.time * 3.8 + 0.8))
            glowAlpha = 0.42
        case .settled:
            let ep = MatrixWaveEngine.smoothstep(engine.condenseProgress)
            textAlpha = CGFloat(0.45 + 0.52 * ep)
            glowBlur = reduced ? 0 : CGFloat((1 - ep) * 6.0)
            glowAlpha = CGFloat(0.45 * (1 - ep))
        }

        let attrStr = NSMutableAttributedString(string: displayLabel)
        let chars = Array(displayLabel)
        let sweepPos = engine.polishSweep
        var utf16Offset = 0
        for (idx, ch) in chars.enumerated() {
            let charLen = ch.utf16.count
            let frac = chars.count > 1 ? Float(idx) / Float(chars.count - 1) : 0.5
            var alpha = min(1.0, max(0.12, textAlpha))
            if phase == .enhancing && !reduced {
                let dist = abs(frac - sweepPos)
                let highlight = max(0, 1 - dist / 0.28)
                let boost = MatrixWaveEngine.smoothstep(highlight)
                alpha = min(1.0, alpha * 0.76 + CGFloat(boost) * 0.28)
            }
            attrStr.addAttributes(
                [
                    .font: nsFont,
                    .foregroundColor: NSColor(white: 0.97, alpha: alpha),
                ],
                range: NSRange(location: utf16Offset, length: charLen)
            )
            utf16Offset += charLen
        }
        let line = CTLineCreateWithAttributedString(attrStr)

        ctx.saveGState()
        ctx.translateBy(x: cachedLabelOrigin.x, y: cachedLabelOrigin.y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        if glowBlur > 0.35 && glowAlpha > 0.02 {
            ctx.setShadow(
                offset: .zero,
                blur: glowBlur,
                color: NSColor(white: 1.0, alpha: glowAlpha).cgColor
            )
        }
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private func drawParticles(in ctx: CGContext, width: CGFloat, height: CGFloat) {
        guard !engine.particles.isEmpty else { return }
        let baseRadius: CGFloat = presentation == .compactPill ? 0.76 : 1.02

        for p in engine.particles {
            if p.liveAlpha <= 0.015 { continue }
            let x = CGFloat(p.x) * width
            let y = CGFloat(p.y) * height
            let r = baseRadius * CGFloat(p.liveRadiusScale)

            // Short luminous motion trail during high-speed Bézier arc flight.
            if p.isInFlight {
                let px = CGFloat(p.px) * width
                let py = CGFloat(p.py) * height
                let vx = x - px
                let vy = y - py
                let speed = hypot(vx, vy)
                if speed > 1.4 {
                    let tailRatio = min(4.2, speed * 0.52) / speed
                    ctx.setStrokeColor(gray: 1.0, alpha: CGFloat(p.liveAlpha * 0.30))
                    ctx.setLineWidth(r * 1.15)
                    ctx.setLineCap(.round)
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: x - vx * tailRatio, y: y - vy * tailRatio))
                    ctx.addLine(to: CGPoint(x: x, y: y))
                    ctx.strokePath()
                }
            }

            ctx.setFillColor(gray: 1.0, alpha: CGFloat(p.liveAlpha))
            ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
    }
}

/// Weak display-link target so dismissed recorder panels never leak or run timers off-screen.
@MainActor
private final class MatrixWaveDisplayLinkProxy: NSObject {
    private weak var view: MatrixWaveCanvasNSView?

    init(_ view: MatrixWaveCanvasNSView) {
        self.view = view
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let view else {
            link.invalidate()
            return
        }
        view.tick(timestamp: link.timestamp)
    }
}
