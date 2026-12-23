import XCTest
@testable import LLMBar

final class ReadyTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000
    private func model(_ name: String, _ size: Int64, cloud: Bool = false) -> ModelEntry {
        ModelEntry(name: name, sizeBytes: size, path: "/m/" + name, isCloud: cloud)
    }
    private func status(_ s: String, ms: Int = 900, shared: String? = nil) -> LaneStatus {
        LaneStatus(id: "x", status: s, http: 200, ms: ms, model: "m", detail: nil, shared_with: shared, kosha_provider: nil)
    }

    func testFitUsesTheSameLimitAsStart() {
        XCTAssertEqual(modelFit(bytes: 10 * gb, available: 14 * gb), .fits)
        XCTAssertEqual(modelFit(bytes: 10 * gb, available: 12 * gb), .tight)
        XCTAssertEqual(modelFit(bytes: 10 * gb, available: 11 * gb), .short(memoryNeeded(10 * gb) - 11 * gb))
        XCTAssertEqual(modelFit(bytes: 10 * gb, available: 0), .tight, "unknown memory is not a promise")
    }

    func testReplacingTheRunningServerFreesItsMemory() {
        let a = model("a.gguf", 16 * gb), b = model("b.gguf", 16 * gb)
        var i = ReadyInput(lcpModels: [a, b], lcpState: .running, lcpActivePath: a.path, available: 5 * gb)
        XCTAssertEqual(buildReady(i).local.map(\.fit), [.loaded, .fits])
        i.lcpState = .stopped
        let short = memoryNeeded(16 * gb) - 5 * gb
        XCTAssertEqual(buildReady(i).local.map(\.fit), [.short(short), .short(short)])
    }

    /// The real case: "fable" is green only because Haiku answered on the same key.
    func testSharedKeyIsNotAnAnswer() {
        let now = Date()
        XCTAssertEqual(laneProof(status("ok"), probedAt: now), .answered(ms: 900))
        XCTAssertEqual(laneProof(status("ok", shared: "openrouter"), probedAt: now), .keyWorks("openrouter"))
        XCTAssertEqual(laneProof(status("ok", ms: 0), probedAt: now), .keyWorks(nil))
        XCTAssertEqual(laneProof(status("balance"), probedAt: now), .failed("out of credit"))
        XCTAssertEqual(laneProof(status("ok"), probedAt: now.addingTimeInterval(-37 * 3600)), .unchecked)
        XCTAssertEqual(laneProof(nil, probedAt: now), .unchecked)
    }

    func testListLeavesOutEmbeddingsAndSortsByEvidence() {
        let slow = model("slow", gb), fast = model("fast", gb), embed = model("bge-m3", gb), online = model("big:cloud", 0, cloud: true)
        let lanes = ["dead", "shared", "late", "quick"].map { LaneEntry(name: $0, description: "", group: "CLOUD") }
        let list = buildReady(ReadyInput(
            ollamaModels: [embed, online, slow, fast],
            ollamaCapabilities: ["bge-m3": ["embedding"], "slow": ["completion", "tools"], "fast": ["completion", "tools"]],
            available: 20 * gb,
            speeds: [speedKey(.ollama, fast): SpeedResult(tokensPerSecond: 40, at: Date()), speedKey(.ollama, slow): SpeedResult(tokensPerSecond: 7, at: Date())],
            lanes: lanes,
            laneStatus: ["dead": status("auth"), "shared": status("ok", shared: "quick"), "late": status("ok", ms: 9000), "quick": status("ok", ms: 800)],
            probedAt: Date()))
        XCTAssertEqual(list.local.map(\.model.name), ["fast", "slow"])
        XCTAssertEqual(list.cloud.map(\.lane.name), ["quick", "late", "shared"])
        XCTAssertNil(list.cloud.last?.testedModel, "the shared lane must not show the model that was tested for another one")
        XCTAssertEqual(list.notNow.map(\.name), ["big:cloud", "dead"])
    }

    func testSpeedParsing() {
        XCTAssertEqual(parseLlamaSpeed(["timings": ["predicted_n": 96, "predicted_per_second": 29.4]]), 29.4)
        XCTAssertNil(parseLlamaSpeed(["timings": ["predicted_n": 2, "predicted_per_second": 900.0]]), "two tokens are not a measurement")
        XCTAssertEqual(parseOllamaSpeed(["eval_count": 96, "eval_duration": 3_000_000_000])!, 32, accuracy: 0.001)
        XCTAssertNil(parseOllamaSpeed(["eval_count": 96, "eval_duration": 0]))
    }
}
