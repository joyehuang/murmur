import Foundation

/// Names that decide where this build keeps its data. They come from `Config/Murmur.xcconfig` through
/// Info.plist, so a private build can keep an existing bundle ID and data folder without code changes.
enum AppIdentity {
    static let dataFolderName = infoString("MurmurDataFolder") ?? "Murmur"
    static let supportFolderName = infoString("MurmurSupportFolder") ?? "Murmur"
    static let keychainService = dataFolderName
    static let refineXPCServiceName = (Bundle.main.bundleIdentifier ?? "Murmur") + ".RefineXPC"

    static let repositoryURL = URL(string: "https://github.com/joyehuang/murmur")!

    private static func infoString(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String, !value.isEmpty else { return nil }
        return value
    }
}
