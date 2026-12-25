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

    @Test func agentPromptIncludesRealContractsAndAbbreviatesPaths() {
        let context = MurmurAgentPromptContext(
            serverBaseURL: "http://127.0.0.1:8765/",
            localNotebookDBPath: "/Users/alice/Library/Application Support/Murmur/Murmurs/murmurs.sqlite",
            markdownEnabled: true,
            markdownDirectory: "/Users/alice/Documents/Obsidian/Inbox",
            markdownFileMode: .daily,
            webhookEnabled: true,
            handoffTransport: .localCLI,
            handoffConfigured: true,
            serverOnline: true
        )

        let prompt = MurmurAgentPromptBuilder.buildPrompt(context: context, homeDirectory: "/Users/alice")

        // Real local server endpoints
        #expect(prompt.contains("http://127.0.0.1:8765/health"))
        #expect(prompt.contains("http://127.0.0.1:8765/v1/murmurs"))
        #expect(prompt.contains("http://127.0.0.1:8765/v1/murmurs/export/config"))
        #expect(prompt.contains("http://127.0.0.1:8765/v1/lexicon/learn"))

        // Data paths use ~ rather than raw /Users/<username>
        #expect(prompt.contains("~/Library/Application Support/Murmur/Murmurs/murmurs.sqlite"))
        #expect(prompt.contains("~/Documents/Obsidian/Inbox"))
        #expect(prompt.contains("~/personal-input/murmurs.jsonl"))
        #expect(!prompt.contains("/Users/alice"))

        // Real Webhook HTTP POST payload fields
        #expect(prompt.contains("\"event\": \"murmur.created\""))
        #expect(prompt.contains("\"created_at\""))
        #expect(prompt.contains("\"device\""))

        // Real Local Command & SSH stdin JSON contract
        #expect(prompt.contains("\"schema\": \"murmur_handoff_v1\""))
        #expect(prompt.contains("\"raw_verbatim\""))
        #expect(prompt.contains("\"dry_run\""))
        #expect(prompt.contains("HANDOFF_LOCAL_COMMAND"))
        #expect(prompt.contains("m_test_cli"))
    }

    @Test func agentPromptSanitizesNonLoopbackServerURLAndHandlesDefaults() {
        let context = MurmurAgentPromptContext(
            serverBaseURL: "https://user:tok_sentinel_9988@private-box.tailnet.ts.net:9999",
            localNotebookDBPath: "",
            markdownEnabled: false,
            markdownDirectory: "",
            markdownFileMode: .single,
            webhookEnabled: false,
            handoffTransport: .ssh,
            handoffConfigured: false,
            serverOnline: false
        )

        let prompt = MurmurAgentPromptBuilder.buildPrompt(context: context, homeDirectory: "/Users/bob")

        #expect(prompt.contains("http://127.0.0.1:8765/health"))
        #expect(!prompt.contains("private-box"))
        #expect(!prompt.contains("tailnet"))
        #expect(!prompt.contains("tok_sentinel_9988"))
        #expect(prompt.contains("~/Library/Application Support/Murmur/Murmurs/murmurs.sqlite"))
        #expect(prompt.contains("Not enabled yet"))
        #expect(prompt.contains("Not configured yet"))

        #expect(MurmurAgentPromptBuilder.abbreviateHomePath("/Users/bob", homeDirectory: "/Users/bob") == "~")
        #expect(MurmurAgentPromptBuilder.abbreviateHomePath("/Users/bob/Notes", homeDirectory: "/Users/bob/") == "~/Notes")
        #expect(MurmurAgentPromptBuilder.abbreviateHomePath("/tmp/murmur", homeDirectory: "/Users/bob") == "/tmp/murmur")
        #expect(MurmurAgentPromptBuilder.abbreviateHomePath("   ", homeDirectory: "/Users/bob").isEmpty)
    }
}
