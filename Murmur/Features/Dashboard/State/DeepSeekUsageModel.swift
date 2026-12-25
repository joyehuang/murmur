import Foundation
import OSLog

/// `GET /v1/usage/summary` from the local Murmur server: DeepSeek balance, spend and polish counts.
/// Decoded with `.convertFromSnakeCase`; every field is optional so a partial or newer backend still decodes.
/// Contract: research/dashboard-usage-contract.md.
struct DeepSeekUsageSummary: Decodable, Equatable, Sendable {
    struct Amount: Decodable, Equatable, Sendable {
        var total: Double?
    }

    struct Balance: Decodable, Equatable, Sendable {
        var available: Bool?
        var currency: String?
        var cny: Amount?
        var usd: Amount?
        var fetchedAt: String?
        var stale: Bool?
        var error: String?
        var lowThreshold: Double?
    }

    struct SpendWindow: Decodable, Equatable, Sendable {
        var calls: Int?
        var costCny: Double?
        var costUsd: Double?
    }

    struct SpendDay: Decodable, Equatable, Sendable, Identifiable {
        var date: String
        var calls: Int?
        var costCny: Double?
        var costUsd: Double?

        var id: String { date }
    }

    struct Spend: Decodable, Equatable, Sendable {
        var since: String?
        var isEstimate: Bool?
        var today: SpendWindow?
        var last7Days: SpendWindow?
        var last30Days: SpendWindow?
        var total: SpendWindow?
        var byDay: [SpendDay]?
    }

    struct PolishWindow: Decodable, Equatable, Sendable {
        var totalTranscriptions: Int?
        var polishedCount: Int?
        var unpolishedCount: Int?
        var failedCount: Int?
        var modeDistribution: [String: Int]?
    }

    struct Polish: Decodable, Equatable, Sendable {
        var polishPercent: Double?
        var totalTranscriptions: Int?
        var polishedCount: Int?
        var unpolishedCount: Int?
        var failedCount: Int?
        var modeDistribution: [String: Int]?
        var today: PolishWindow?
        var last7Days: PolishWindow?
    }

    var model: String?
    var generatedAt: String?
    var balance: Balance?
    var spend: Spend?
    var polish: Polish?

    static func decode(_ data: Data) throws -> DeepSeekUsageSummary {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(DeepSeekUsageSummary.self, from: data)
    }

    /// CNY unless the account only holds USD.
    var usesUSD: Bool {
        if let currency = balance?.currency?.uppercased() { return currency == "USD" }
        return balance?.cny?.total == nil && balance?.usd?.total != nil
    }

    var balanceAmount: Double? { usesUSD ? balance?.usd?.total : balance?.cny?.total }

    func cost(_ window: SpendWindow?) -> Double? {
        guard let window else { return nil }
        return usesUSD ? window.costUsd : window.costCny
    }

    func cost(of day: SpendDay) -> Double { (usesUSD ? day.costUsd : day.costCny) ?? 0 }

    /// The recent window the backend reports: 30 days when it has them, else 7.
    var recentWindow: (days: Int, spend: SpendWindow)? {
        if let window = spend?.last30Days { return (30, window) }
        if let window = spend?.last7Days { return (7, window) }
        return nil
    }

    var isLowBalance: Bool {
        guard let amount = balanceAmount else { return false }
        return amount < (balance?.lowThreshold ?? (usesUSD ? 1 : 5))
    }

    var isBalanceUnavailable: Bool {
        balance == nil || balance?.available == false || (balance?.error?.isEmpty == false)
    }

    func money(_ value: Double?) -> String {
        guard let value else { return "—" }
        let code = usesUSD ? "USD" : "CNY"
        // Polishing costs fractions of a cent; show enough digits for them to register.
        let digits: Int
        switch abs(value) {
        case 0: digits = 2
        case ..<0.01: digits = 4
        case ..<1: digits = 3
        default: digits = 2
        }
        return value.formatted(.currency(code: code).precision(.fractionLength(digits)))
    }
}

/// Polls the local backend while the dashboard shows it. Never surfaces an error: until the endpoint
/// exists, or while the service is down, the card just says so quietly.
@MainActor
final class DeepSeekUsageModel: ObservableObject {
    enum State: Equatable {
        case loading
        case live(DeepSeekUsageSummary)
        /// The service answers but doesn't serve usage yet (404).
        case notAvailableYet
        case offline
    }

    @Published private(set) var state: State = .loading
    @Published private(set) var updatedAt: Date?
    /// The last good summary, kept on screen when a later refresh fails.
    @Published private(set) var lastSummary: DeepSeekUsageSummary?

    private static let refreshInterval: UInt64 = 60_000_000_000
    private let logger = Logger(subsystem: "app.murmur", category: "DeepSeekUsage")
    private var pollTask: Task<Void, Never>?

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 6
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// Whether this Mac transcribes through a local server, which is where the usage comes from.
    static var isRelevant: Bool {
        !ServerPolish.loopbackModelNames().isEmpty
    }

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: Self.refreshInterval)
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh() async {
        let url = Self.baseURL().appendingPathComponent("v1/usage/summary")
        do {
            let (data, response) = try await session.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                if lastSummary == nil { state = .notAvailableYet }
                return
            }
            let summary = try DeepSeekUsageSummary.decode(data)
            lastSummary = summary
            updatedAt = Date()
            state = .live(summary)
        } catch is CancellationError {
            return
        } catch let error as DecodingError {
            logger.notice("Usage summary didn't decode: \(String(describing: error), privacy: .public)")
            if lastSummary == nil { state = .notAvailableYet }
        } catch {
            state = .offline
        }
    }

    /// Prefers the configured local server URL, falling back to any loopback custom model endpoint.
    private static func baseURL() -> URL {
        if let raw = UserDefaults.standard.string(forKey: MurmurAPIClient.baseURLKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty,
            let url = URL(string: raw)
        {
            return url
        }
        if let data = UserDefaults.standard.data(forKey: "customCloudModels"),
            let models = try? JSONDecoder().decode([CustomCloudModel].self, from: data),
            let endpoint = models.first(where: { ServerPolish.isLoopback($0.apiEndpoint) })?.apiEndpoint,
            var components = URLComponents(string: endpoint)
        {
            components.path = ""
            components.query = nil
            components.fragment = nil
            if let url = components.url { return url }
        }
        return MurmurAPIClient().baseURL
    }
}
