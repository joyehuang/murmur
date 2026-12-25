import Foundation
import Testing
@testable import MurmurMac

struct MurmurExportConfigTests {
    private let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("murmur-export-tests-\(UUID().uuidString)", isDirectory: true)

    private func sampleMurmur(id: String = "m_20261225_143200_a1b2", text: String = "突然想到可以自动导出到 Obsidian") -> Murmur {
        Murmur(
            id: id,
            clientID: id,
            ts: Date(timeIntervalSince1970: 1_798_170_720), // 2026-12-25T03:52:00Z
            text: text,
            raw: nil,
            source: "voice",
            kind: .idea,
            app: "Cursor",
            durationMs: 2400,
            device: "macbook-pro",
            synced: false
        )
    }

    @Test func markdownDailyAndSingleExportWritesAndDeduplicates() throws {
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let utc = TimeZone(secondsFromGMT: 0)!
        let m1 = sampleMurmur(id: "m_1", text: "第一条本地随想")
        let m2 = sampleMurmur(id: "m_2", text: "第二条本地随想")

        let dailyURL = try MurmurExportConfig.appendMarkdown(murmur: m1, to: tempDir.path, fileMode: .daily, timeZone: utc)
        #expect(dailyURL.lastPathComponent == "2026-12-25.md")
        // Duplicate append with same id must be idempotent
        _ = try MurmurExportConfig.appendMarkdown(murmur: m1, to: tempDir.path, fileMode: .daily, timeZone: utc)
        _ = try MurmurExportConfig.appendMarkdown(murmur: m2, to: tempDir.path, fileMode: .daily, timeZone: utc)

        let content = try String(contentsOf: dailyURL, encoding: .utf8)
        #expect(content.hasPrefix("# 2026-12-25\n"))
        #expect(content.contains("第一条本地随想"))
        #expect(content.contains("第二条本地随想"))
        #expect(content.components(separatedBy: "murmur_id: m_1").count == 2)
        #expect(content.components(separatedBy: "murmur_id: m_2").count == 2)

        let singleURL = try MurmurExportConfig.appendMarkdown(murmur: m1, to: tempDir.path, fileMode: .single, timeZone: utc)
        #expect(singleURL.lastPathComponent == "murmurs.md")
        let singleContent = try String(contentsOf: singleURL, encoding: .utf8)
        #expect(singleContent.contains("# Murmurs"))
        #expect(singleContent.contains("## 2026-12-25 03:52 · #想法"))
    }

    @Test func webhookURLValidationAndHeadersMerging() {
        #expect(MurmurExportConfig.validateWebhookURL("https://agent.example.com/hook") != nil)
        #expect(MurmurExportConfig.validateWebhookURL("http://127.0.0.1:9000/in") != nil)
        #expect(MurmurExportConfig.validateWebhookURL("ftp://example.com/hook") == nil)
        #expect(MurmurExportConfig.validateWebhookURL("not-a-url") == nil)
        #expect(MurmurExportConfig.validateWebhookURL("   ") == nil)

        let parsed = MurmurExportConfig.parseCustomHeaders("X-Source: murmur\nX-Env: prod\ninvalid-line\n")
        #expect(parsed == ["X-Source": "murmur", "X-Env": "prod"])

        let merged = MurmurExportConfig.webhookHeaders(bearerToken: "tok_123", customHeaders: parsed)
        #expect(merged["Authorization"] == "Bearer tok_123")
        #expect(merged["X-Source"] == "murmur")
        #expect(merged["Content-Type"]?.contains("application/json") == true)

        // Explicit custom Authorization header takes precedence over bearerToken
        let customAuth = MurmurExportConfig.webhookHeaders(
            bearerToken: "tok_123",
            customHeaders: ["authorization": "Token custom"]
        )
        #expect(customAuth["authorization"] == "Token custom")
        #expect(customAuth["Authorization"] == nil)
    }

    @Test func webhookPayloadAndHealthCompatibility() {
        let murmur = sampleMurmur()
        let payload = MurmurExportConfig.webhookPayload(for: murmur, event: "murmur.created")
        #expect(payload["id"] as? String == murmur.id)
        #expect(payload["text"] as? String == murmur.text)
        #expect(payload["device"] as? String == "macbook-pro")
        #expect((payload["created_at"] as? String)?.isEmpty == false)
        #expect(payload["event"] as? String == "murmur.created")

        // LocalServerHealth recognizes both generic handoff_configured and legacy jojo_handoff_configured
        let legacyHealth = LocalServerHealth(["jojo_handoff_configured": true])
        #expect(legacyHealth.isHandoffConfigured == true)

        let modernHealth = LocalServerHealth(["handoff_configured": true])
        #expect(modernHealth.isHandoffConfigured == true)

        let noneHealth = LocalServerHealth(["ok": true])
        #expect(noneHealth.isHandoffConfigured == false)
    }
}
