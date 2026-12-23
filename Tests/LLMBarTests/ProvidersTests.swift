import XCTest
@testable import LLMBar

final class ProvidersTests: XCTestCase {
    private func provider(_ url: String, name: String = "Test", model: String = "m") -> CloudProvider {
        CloudProvider(name: name, baseURL: url, mainModel: model, fastModel: "").cleaned
    }

    func testAddressIsCleanedAndChecked() {
        for u in ["https://x.dev/anthropic", "https://x.dev/anthropic/", " https://x.dev/anthropic/v1/messages ", "https://x.dev/anthropic/v1/"] {
            XCTAssertEqual(provider(u).baseURL, "https://x.dev/anthropic")
        }
        XCTAssertEqual(provider("https://x.dev").fastModel, "m")
        XCTAssertNil(provider("https://x.dev").problem(takenNames: []))
        XCTAssertNil(provider("http://127.0.0.1:9000").problem(takenNames: []))
        XCTAssertNotNil(provider("http://x.dev").problem(takenNames: []), "a key must not travel in the clear")
        XCTAssertNotNil(provider("http://127.0.0.1.evil.dev").problem(takenNames: []))
        XCTAssertNotNil(provider("https://").problem(takenNames: []))
        XCTAssertNotNil(provider("https://x.dev").problem(takenNames: ["test"]))
        for p in CloudProvider.presets { XCTAssertNil(p.cleaned.problem(takenNames: [])); XCTAssertEqual(p.cleaned.baseURL, p.baseURL) }
    }

    func testOnlyARealMessageCountsAsAnAnswer() {
        func read(_ code: Int, _ body: String) -> String { readCheck(http: code, body: Data(body.utf8)).status }
        XCTAssertEqual(read(200, #"{"type":"message","content":[{"type":"text","text":"OK"}]}"#), "ok")
        XCTAssertEqual(read(200, "<html>Sign in</html>"), "error")
        XCTAssertEqual(read(302, ""), "error")
        XCTAssertEqual(read(401, #"{"error":{"message":"bad key"}}"#), "auth")
        XCTAssertEqual(read(429, #"{"error":{"message":"insufficient balance"}}"#), "balance")
        XCTAssertEqual(read(429, "{}"), "ratelimit")
        XCTAssertEqual(read(0, ""), "down")
    }

    func testScriptHoldsNoKeyAndQuotesEverything() throws {
        let hostile = "m'; touch /tmp/llmbar-pwned; '"
        let script = claudeLaunchScript(baseURL: "https://x.dev/$(id)", mainModel: hostile, fastModel: "f", keychainID: "abc")
        XCTAssertTrue(script.contains("find-generic-password"))
        // Run it with a stand-in claude and security, and look at what Claude Code would receive.
        let dir = NSTemporaryDirectory() + "llmbar-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func tool(_ name: String, _ body: String) {
            FileManager.default.createFile(atPath: dir + "/" + name, contents: Data("#!/bin/sh\n\(body)\n".utf8), attributes: [.posixPermissions: 0o700])
        }
        tool("claude", #"printf '%s\n' "$ANTHROPIC_BASE_URL" "$ANTHROPIC_MODEL" "$ANTHROPIC_AUTH_TOKEN" "[$ANTHROPIC_API_KEY]" "$1""#)
        tool("security", "echo sekret")
        let path = dir + "/run.zsh"
        try script.replacingOccurrences(of: "/usr/bin/security", with: dir + "/security").write(toFile: path, atomically: true, encoding: .utf8)
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-f", path, "hello"]
        p.environment = ["PATH": dir + ":/usr/bin:/bin", "ANTHROPIC_API_KEY": "other-key"]
        p.standardOutput = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertEqual(text, "https://x.dev/$(id)\n\(hostile)\nsekret\n[]\nhello\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/llmbar-pwned"))
    }

    func testAddedProviderUsesItsOwnCheckTime() {
        let p = provider("https://x.dev", name: "Mine"), now = Date()
        let ok = LaneStatus(id: "Mine", status: "ok", http: 200, ms: 700, model: "m", detail: nil, shared_with: nil, kosha_provider: nil)
        var i = ReadyInput(lanes: [p.laneEntry], laneStatus: ["Mine": ok], probedAt: nil, checkedAt: ["Mine": now], now: now)
        XCTAssertEqual(buildReady(i).cloud.map(\.proof), [.answered(ms: 700)])
        i.checkedAt = [:]
        XCTAssertEqual(buildReady(i).cloud, [])
        XCTAssertTrue(AppSettings.shared.shows(group: CloudProvider.group))
    }

    func testFindsModelsInNestedFolders() throws {
        let root = NSTemporaryDirectory() + "llmbar-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: root) }
        func make(_ path: String, _ size: UInt64) throws {
            let full = root + "/" + path
            try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: full, contents: nil)
            let h = try XCTUnwrap(FileHandle(forWritingAtPath: full)); try h.truncate(atOffset: size); try h.close()   // sparse
        }
        try make("pub/repo/big.gguf", 200_000_000)
        try make("pub/repo/mmproj-big.gguf", 200_000_000)
        try make("pub/repo/vocab.gguf", 1_000)
        try make("pub/split/s-00001-of-00002.gguf", 200_000_000)     // half a download
        try make("pub/full/f-00001-of-00002.gguf", 200_000_000)
        try make("pub/full/f-00002-of-00002.gguf", 200_000_000)
        XCTAssertEqual(findGgufs(under: root).map(\.name).sorted(), ["big.gguf", "f.gguf (2 shards)"])
    }
}
