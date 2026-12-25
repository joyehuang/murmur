import SwiftUI
import KubaiIcons

/// The app's icon set: Kubai Icons (https://icons.kubai.design, MIT), drawn natively with
/// their layered hover motion. Call sites keep using SF Symbol names; `AppIconMap` turns them
/// into Kubai names, and anything unmapped falls back to the SF Symbol so nothing goes blank.
///
/// Colour is always one of our own restrained tints (`AppIconTint`), never Kubai's default blue.
struct AppIcon: View {
    enum Style {
        /// Layered at 16pt and up, line below that (layered detail turns to mush when small).
        case auto
        case layered
        case line
    }

    private let symbol: String
    private let size: CGFloat
    private let tint: Color
    private let style: Style
    private let isActive: Bool?
    private let strokeWidth: Double
    private let label: String?

    /// - Parameters:
    ///   - symbol: an SF Symbol name (mapped through `AppIconMap`) or a Kubai name.
    ///   - size: the icon's square side in points.
    ///   - isActive: drive the motion from outside (e.g. the row is hovered); nil plays on
    ///     pointer hover over the icon itself.
    init(
        _ symbol: String,
        size: CGFloat = 16,
        tint: Color = AppIconTint.slate,
        style: Style = .auto,
        isActive: Bool? = nil,
        strokeWidth: Double = 2,
        label: String? = nil
    ) {
        self.symbol = symbol
        self.size = size
        self.tint = tint
        self.style = style
        self.isActive = isActive
        self.strokeWidth = strokeWidth
        self.label = label
    }

    @Environment(\.self) private var environment

    /// Layered icons are filled shapes with white marks, all derived from the tint. Given a
    /// near-white tint (an icon on an accent-filled button or a selected row), every layer and
    /// mark comes out white and the icon collapses into a solid white blob. Such tints get the
    /// line (stroke-only) drawing instead.
    private var resolved: AppIconMap.Resolved {
        guard AppIconTint.isLight(tint, in: environment) else {
            return AppIconMap.resolve(symbol, size: size, style: style)
        }
        switch AppIconMap.resolve(symbol, size: size, style: .line) {
        case .line(let name): return .line(name)
        // Only a layered drawing exists: the SF Symbol outline beats a washed-out white blob.
        case .layered, .symbol: return .symbol
        }
    }

    var body: some View {
        switch resolved {
        case .layered(let name):
            // `isOn: false` keeps tap-toggle icons (the bookmarks) from swallowing the clicks
            // of the button or picker cell they sit in.
            KubaiIcon(name, isActive: isActive, isOn: false, size: size, color: tint, label: label)
        case .line(let name):
            KubaiLineIcon(name, isActive: isActive, size: size, strokeWidth: strokeWidth, color: tint, label: label)
        case .symbol:
            Image(systemName: AppIconTint.isLight(tint, in: environment) ? AppIconMap.outlineSymbol(symbol) : symbol)
                .font(.system(size: size * 0.82, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .accessibilityLabel(label.map { Text($0) } ?? Text(""))
                .accessibilityHidden(label == nil)
        }
    }
}

/// The restrained palette icons are painted in. Purple is deliberately absent.
enum AppIconTint {
    /// Slate blue: the default for navigation and neutral actions.
    static let slate = AppTheme.Dashboard.blue
    static let slateSoft = AppTheme.Dashboard.blueSoft
    /// Amber: highlights, time, attention that isn't an error.
    static let amber = AppTheme.Dashboard.highlightDeep
    /// Ink green: success, sent, ready.
    static let ink = AppTheme.Dashboard.violet
    /// Grey: secondary, idle, disabled-looking chrome.
    static let neutral = AppTheme.Dashboard.slate
    static let danger = AppTheme.Status.error
    static let warning = AppTheme.Status.warningStrong
    /// For icons sitting on an accent-filled or dark surface.
    static let onAccent = AppTheme.OnDark.text

    /// Whether `color` is so light that a filled (layered) icon would wash out to white.
    static func isLight(_ color: Color, in environment: EnvironmentValues) -> Bool {
        let c = color.resolve(in: environment)
        let luminance = 0.2126 * Double(c.red) + 0.7152 * Double(c.green) + 0.0722 * Double(c.blue)
        return luminance > 0.8
    }
}

enum AppIconMap {
    enum Resolved {
        case layered(KubaiIconName)
        case line(KubaiLineName)
        case symbol
    }

    static func resolve(_ symbol: String, size: CGFloat, style: AppIcon.Style) -> Resolved {
        let name = kubaiName(for: symbol)
        let layered = name.flatMap(KubaiIconName.init(rawValue:))
        let line = name.flatMap(KubaiLineName.init(rawValue:))
        let preferLayered: Bool
        switch style {
        case .auto: preferLayered = size >= 16
        case .layered: preferLayered = true
        case .line: preferLayered = false
        }
        if preferLayered, let layered { return .layered(layered) }
        if let line { return .line(line) }
        if let layered { return .layered(layered) }
        return .symbol
    }

    /// The outline form of an SF Symbol for the light-tint fallback (`play.circle.fill` ->
    /// `play.circle`), so a white glyph on an accent fill stays an outline, not a solid disc.
    static func outlineSymbol(_ symbol: String) -> String {
        guard symbol.hasSuffix(".fill") || symbol.contains(".fill.") else { return symbol }
        let outline = symbol
            .replacingOccurrences(of: ".fill.", with: ".")
            .replacingOccurrences(of: ".fill", with: "")
        return NSImage(systemSymbolName: outline, accessibilityDescription: nil) != nil ? outline : symbol
    }

    /// Whether a symbol has a Kubai counterpart (used by the coverage check).
    static func isCovered(_ symbol: String) -> Bool {
        guard let name = kubaiName(for: symbol) else { return false }
        return KubaiIconName(rawValue: name) != nil || KubaiLineName(rawValue: name) != nil
    }

    static func kubaiName(for symbol: String) -> String? {
        if let mapped = table[symbol] { return mapped }
        // Already a Kubai name.
        if KubaiIconName(rawValue: symbol) != nil || KubaiLineName(rawValue: symbol) != nil { return symbol }
        return nil
    }

    /// SF Symbol -> Kubai name (closest meaning where there is no exact match).
    static let table: [String: String] = [
        // Navigation
        "gauge.medium": "layout-dashboard",
        "house.fill": "home",
        "square.grid.2x2": "grid",
        "square.grid.2x2.fill": "grid",
        "waveform.path": "audio-lines",
        "waveform": "audio-lines",
        "waveform.badge.magnifyingglass": "file-audio",
        "doc.text.fill": "history",
        "note.text": "file-text",
        "text.bubble.fill": "messages-square",
        "text.bubble": "messages-square",
        "bubble.left.and.bubble.right": "messages-square",
        "bubble.left.and.bubble.right.fill": "messages-square",
        "bubble.left.and.text.bubble.right.fill": "messages-square",
        "quote.bubble.fill": "quote",
        "captions.bubble": "subtitles",
        "captions.bubble.fill": "subtitles",
        "exclamationmark.bubble": "circle-alert",
        "phone.bubble.fill": "phone",
        "cpu": "cpu",
        "memorychip": "memory-stick",
        "server.rack": "server",
        "sparkles.square.fill.on.square": "wand",
        "sparkles": "sparkles",
        "wand.and.stars": "wand",
        "mic.fill": "mic",
        "mic": "mic",
        "mic.circle": "mic",
        "microphone.fill": "mic",
        "mic.slash": "mic-off",
        "text.book.closed.fill": "book-marked",
        "character.book.closed": "book-marked",
        "character.book.closed.fill": "book-marked",
        "book": "book",
        "book.pages.fill": "book-open",
        "books.vertical.fill": "library",
        "gearshape": "settings",
        "gearshape.fill": "settings",
        "slider.horizontal.3": "sliders",
        "checkmark.seal": "shield-check",
        "checkmark.seal.fill": "shield-check",

        // Status
        "checkmark": "check",
        "checkmark.circle": "circle-check",
        "checkmark.circle.fill": "circle-check",
        "xmark": "x",
        "xmark.circle": "circle-x",
        "xmark.circle.fill": "circle-x",
        "xmark.octagon": "circle-x",
        "xmark.octagon.fill": "circle-x",
        "exclamationmark": "circle-alert",
        "exclamationmark.circle": "circle-alert",
        "exclamationmark.circle.fill": "circle-alert",
        "exclamationmark.triangle": "triangle-alert",
        "exclamationmark.triangle.fill": "triangle-alert",
        "info": "info",
        "info.circle": "info",
        "info.circle.fill": "info",
        "questionmark.circle": "circle-help",
        "slash.circle": "ban",
        "circle.dashed": "circle-dashed",
        "hand.raised": "hand",
        "flame.fill": "flame",
        "flag.fill": "flag",
        "star.hexagon.fill": "star",
        "bolt.horizontal.circle.fill": "zap",
        "bolt": "zap",
        "lock.fill": "lock",
        "lock.shield": "lock-keyhole",
        "shield": "shield",
        "shield.fill": "shield",
        "key": "key",
        "key.fill": "key",
        "power": "power",
        "clock": "clock",
        "icloud.slash": "cloud-off",
        "cloud.fill": "cloud",

        // Actions
        "magnifyingglass": "search",
        "doc.on.doc": "copy",
        "doc.on.clipboard": "copy",
        "doc.on.clipboard.fill": "copy",
        "paperplane": "send",
        "paperplane.fill": "send",
        "arrow.clockwise": "rotate-cw",
        "arrow.clockwise.circle.fill": "rotate-cw",
        "arrow.counterclockwise": "rotate-ccw",
        "arrow.uturn.backward": "undo",
        "arrow.2.squarepath": "sync",
        "arrow.left.arrow.right": "arrow-left-right",
        "rectangle.2.swap": "arrow-left-right",
        "plus.forwardslash.minus": "diff",
        "trash": "trash",
        "xmark.bin": "trash",
        "archivebox.fill": "archive",
        "plus": "plus",
        "plus.circle": "circle-plus",
        "plus.circle.fill": "circle-plus",
        "minus.circle": "circle-minus",
        "square.and.pencil": "notebook-pen",
        "long.text.page.and.pencil.fill": "notebook-pen",
        "pencil.circle.fill": "pencil",
        "square.and.arrow.up": "share",
        "square.and.arrow.down": "download",
        "arrow.down.doc": "download",
        "arrow.down.circle.fill": "download",
        "arrow.up.circle.fill": "arrow-up",
        "arrow.up.right.circle.fill": "external-link",
        "arrowtriangle.up.fill": "trending-up",
        "arrowtriangle.down.fill": "trending-down",
        "tray.full.fill": "inbox",
        "play.fill": "play",
        "play.rectangle": "play",
        "play.rectangle.fill": "play",
        "pause.fill": "pause",
        "stop.fill": "stop",
        "link": "link",
        "envelope": "mail",
        "envelope.fill": "mail",
        "ellipsis.circle": "more-horizontal",
        "speaker.wave.3.fill": "volume",
        "speaker.slash.fill": "speaker-off",
        "chart.bar.xaxis": "chart-bar",
        "text.quote": "quote",
        "text.cursor": "text-cursor",
        "text.alignleft": "align-left",
        "list.bullet.rectangle": "list",
        "square.stack.3d.up": "layers",
        "keyboard": "keyboard",
        "keyboard.fill": "keyboard",
        "chevron.left.forwardslash.chevron.right": "code",
        "apple.terminal.fill": "terminal",
        "globe": "globe",
        "folder": "folder",
        "app.fill": "app-window",
        "macbook": "laptop",
        "laptopcomputer": "laptop",
        "iphone": "smartphone",
        "internaldrive": "hard-drive",
        "internaldrive.fill": "hard-drive",
        "person.crop.circle": "user-round",
        "transform.rotation.z": "rotate-cw",
        "return": "corner-down-left",

        // Small glyphs (line set)
        "chevron.right": "chevron-right",
        "chevron.left": "chevron-left",
        "chevron.down": "chevron-down",
        "chevron.up": "chevron-up",
        "chevron.up.chevron.down": "chevrons-up-down",
        "arrow.right": "arrow-right",
        "arrow.up.right": "arrow-up-right",
        "arrow.down": "arrow-down",
        "arrow.turn.down.right": "corner-down-right",

        // Mode / context pictures
        "sun.max.fill": "sun",
        "moon.stars.fill": "moon",
        "sunrise.fill": "sunrise",
        "sunset.fill": "sunset",
        "cup.and.saucer.fill": "coffee",
        "briefcase.fill": "briefcase",
        "graduationcap.fill": "graduation-cap",
        "lightbulb.max.fill": "lightbulb",
        "tree.fill": "tree",
        "map.fill": "map",
        "camera.fill": "camera",
        "photo.fill.on.rectangle.fill": "image",
        "receipt.fill": "receipt",
        "wallet.bifold.fill": "wallet",
        "magazine.fill": "newspaper",
        "paintbrush.pointed.fill": "paintbrush",
        "flask.fill": "flask",
        "bag.fill": "shopping-bag",
        "music.pages": "music",
        "dollarsign.bank.building.fill": "landmark",
        "building.columns.circle.fill": "landmark",
    ]
}
