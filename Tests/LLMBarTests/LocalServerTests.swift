import XCTest
@testable import LLMBar

final class LocalServerTests: XCTestCase {
    private func next(_ s: ServerState, _ p: LcpProbe.Phase) -> ServerState { nextLcpState(s, p) { "why" } }

    func testRunningOnlyWhenHealthSaysReady() {
        XCTAssertEqual(next(.starting, .loading), .starting)
        XCTAssertEqual(next(.starting, .unresponsive), .starting)
        XCTAssertEqual(next(.stopped, .loading), .starting)   // started from a terminal by `lcp`
        XCTAssertEqual(next(.starting, .ready), .running)
    }

    func testBusyServerStaysRunning() {
        XCTAssertEqual(next(.running, .unresponsive), .running)
    }

    func testErrorSurvivesTicksUntilAServerAppears() {
        let e = ServerState.error("needs ~20 GB free")
        XCTAssertEqual(next(e, .absent), e)
        XCTAssertEqual(next(next(e, .absent), .absent), e)
        XCTAssertEqual(next(e, .ready), .running)
    }

    func testVanishingWhileLoadingIsAnErrorAfterRunningIsAStop() {
        XCTAssertEqual(next(.starting, .absent), .error("why"))
        XCTAssertEqual(next(.running, .absent), .stopped)
    }

    func testProjectorsAreNotModels() {
        let g = groupGgufs(["gemma.gguf", "gemma-mmproj-F16.gguf", "MMPROJ-x.gguf", "lenses", "notes.txt"])
        XCTAssertEqual(g.singles, ["gemma.gguf"])
        XCTAssertTrue(g.shards.isEmpty)
    }

    /// The memory check gets `sizeBytes`, so a split model must report every shard.
    func testSplitModelReportsAllShardsAndStartsAtTheFirst() throws {
        let dir = NSTemporaryDirectory() + "llmbar-" + UUID().uuidString
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        setenv("LLMBAR_LCP_DIR", dir, 1)
        defer { unsetenv("LLMBAR_LCP_DIR"); try? fm.removeItem(atPath: dir) }
        for (i, n) in [100, 200, 300].enumerated() {
            fm.createFile(atPath: dir + "/big-0000\(i + 1)-of-00003.gguf", contents: Data(count: n))
        }
        fm.createFile(atPath: dir + "/real.bin", contents: Data(count: 5000))
        try fm.createSymbolicLink(atPath: dir + "/linked.gguf", withDestinationPath: dir + "/real.bin")
        let models = fetchLcpModels(discovered: { [] })
        XCTAssertEqual(models.map(\.sizeBytes), [600, 5000])
        XCTAssertEqual(models.first?.path, dir + "/big-00001-of-00003.gguf")
    }

    func testOnlyLlamaServerCountsAsTheServer() {
        let path = "/x/.local/bin/llama-server"
        XCTAssertTrue(isLlamaServer([path, "--model", "m"], serverPath: path))
        XCTAssertTrue(isLlamaServer(["/bin/sh", path], serverPath: path))
        XCTAssertTrue(isLlamaServer(["/opt/my-server"], serverPath: "/opt/my-server"))
        XCTAssertFalse(isLlamaServer(["/usr/bin/vim", "notes", "llama-server"], serverPath: path))
        XCTAssertFalse(isLlamaServer([], serverPath: path))
    }

    func testReadsTheArgumentsOfARealProcess() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        defer { p.terminate() }
        XCTAssertEqual(processArguments(p.processIdentifier), ["/bin/sleep", "30"])
    }

    func testModelArgument() {
        XCTAssertEqual(modelArgument(["s", "--port", "1", "--model", "/m/a b.gguf"]), "/m/a b.gguf")
        XCTAssertEqual(modelArgument(["s", "-m", "/m/a.gguf"]), "/m/a.gguf")
        XCTAssertEqual(modelArgument(["s", "--model=/m/a.gguf"]), "/m/a.gguf")
        XCTAssertNil(modelArgument(["s", "--model"]))
    }

    func testExitReasonIsTheFirstErrorWithoutItsPrefix() {
        // Real llama-server output for a file that isn't a GGUF.
        let log = """
        0.00.010.000 I srv  main: starting, error reporting on
        0.00.047.679 E gguf_init_from_reader: invalid magic characters: 'AAAA', expected 'GGUF'
        0.00.047.941 E srv    load_model: failed to load model, '/m/bad.gguf'
        0.00.048.068 E srv  server_run_i: exiting due to model loading error
        """
        XCTAssertEqual(firstErrorLine(log), "invalid magic characters: 'AAAA', expected 'GGUF'")
        XCTAssertEqual(firstErrorLine("0.00.1 E srv    load_model: failed to load"), "failed to load")
        XCTAssertEqual(firstErrorLine("loading\n  Failed to bind \nbye"), "Failed to bind")
        XCTAssertNil(firstErrorLine("all good\n"))
    }

    func testDirectorySizeIsMeasuredOncePerTTL() {
        var walks = 0
        let cache = DirectorySizeCache(ttl: 300) { _ in walks += 1; return 7 }
        let t = Date()
        XCTAssertEqual(cache.size("/a", now: t), 7)
        _ = cache.size("/a", now: t.addingTimeInterval(299))
        XCTAssertEqual(walks, 1)
        _ = cache.size("/a", now: t.addingTimeInterval(301))
        XCTAssertEqual(walks, 2)
        cache.clear()
        _ = cache.size("/a", now: t.addingTimeInterval(302))
        XCTAssertEqual(walks, 3)
    }
}
