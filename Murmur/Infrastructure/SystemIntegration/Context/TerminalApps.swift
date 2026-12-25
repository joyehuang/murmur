import Foundation

enum TerminalApps {
    /// Their accessibility text is the whole screen: a selection there is output to talk about, not a draft to replace.
    static let bundleIDs = [
        "com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
        "com.github.wez.wezterm", "net.kovidgoyal.kitty", "org.alacritty", "co.zeit.hyper", "org.tabby",
    ]

    static func contains(_ bundleID: String?) -> Bool {
        bundleID.map(bundleIDs.contains) ?? false
    }
}
