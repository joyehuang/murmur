import Foundation

enum AppDirectories {
    private static let applicationSupport =
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support", isDirectory: true)

    // Model downloads, shared by every build.
    static let downloads = applicationSupport.appendingPathComponent(AppIdentity.dataFolderName, isDirectory: true)

    // Credentials file of local builds and custom sounds.
    static let support = applicationSupport.appendingPathComponent(AppIdentity.supportFolderName, isDirectory: true)

    // Separate in Debug so dev schema changes never reach release data.
    static let data: URL = {
        #if DEBUG
            return applicationSupport.appendingPathComponent(AppIdentity.dataFolderName + ".dev", isDirectory: true)
        #else
            return downloads
        #endif
    }()

    static let recordings = data.appendingPathComponent("Recordings", isDirectory: true)
}
