import Foundation
import OSLog

/// Sends post-paste user corrections to the local Murmur server so its owner-only
/// adaptive lexicon can learn misheard words. Fire-and-forget: never awaited, short timeout,
/// failures are ignored (the server may be down or an older build without the endpoint).
enum LocalLexiconObserver {
    private static let logger = Logger(subsystem: "app.murmur", category: "AutoLearn")
    private static var endpoint: URL {
        MurmurAPIClient().baseURL.appendingPathComponent("v1/lexicon/observe-edit")
    }
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        return URLSession(configuration: configuration)
    }()

    static func post(original: String, corrected: String, app: String? = nil) {
        let original = String(original.prefix(4000))
        let corrected = String(corrected.prefix(4000))
        guard !original.isEmpty, !corrected.isEmpty, original != corrected else { return }
        var body: [String: String] = ["original": original, "edited": corrected]
        if let app, !app.isEmpty { body["app"] = app }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        session.dataTask(with: request) { _, response, error in
            if let error {
                logger.debug("Local lexicon observe skipped: \(error.localizedDescription, privacy: .public)")
            } else if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                logger.debug("Local lexicon observe HTTP \(http.statusCode, privacy: .public)")
            }
        }.resume()
    }
}
