import Foundation

/// Where the pieces for coding agents are on this Mac, written so that they can be pasted into a shell.
enum AgentIntegrationPaths {
    /// Relative to the home folder.
    static let hookScript = ".config/murmur/hooks/post-transcribe"

    static var mcpInstallCommand: String { "\(source("server/murmur-mcp")) install" }

    static var hasHookScript: Bool {
        FileManager.default.isExecutableFile(atPath: NSHomeDirectory() + "/" + hookScript)
    }

    /// The app is built from source, so the build knows the folder. If it has moved since, the documented default is used.
    static func source(
        _ relativePath: String,
        folder: String? = Bundle.main.object(forInfoDictionaryKey: "MurmurSourceFolder") as? String,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        guard let folder, FileManager.default.fileExists(atPath: folder + "/" + relativePath) else {
            return "~/murmur/" + relativePath
        }
        return MurmurAgentPromptBuilder.abbreviateHomePath(folder + "/" + relativePath, homeDirectory: homeDirectory)
            .replacingOccurrences(of: " ", with: "\\ ")
    }
}
