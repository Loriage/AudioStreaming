import XCTest
@testable import AudioStreaming

final class OpusDecoderTests: XCTestCase {
    private struct Result {
        var pcm: [Float] = []
        var duration: Int64?
        var finished = false
        var failures: [Int32] = []
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: "OpusFixtures/\(name)", withExtension: "opus"))
    }

    private func drain(_ decoder: OpusDecoder, result: inout Result) {
        while true {
            switch decoder.next() {
            case let .format(total): result.duration = total
            case let .audio(pcm): result.pcm += pcm
            case .needsData: return
            case let .finished(total): result.duration = total; result.finished = true; return
            case let .failure(code): result.failures.append(code); return
            }
        }
    }

    private func decode(_ data: Data, chunk: Int, startFrame: Int64 = 0) -> Result {
        let decoder = OpusDecoder(startFrame: startFrame)
        var result = Result()
        for start in stride(from: 0, to: data.count, by: chunk) {
            decoder.append(data.subdata(in: start..<min(start + chunk, data.count)))
            drain(decoder, result: &result)
            if !result.failures.isEmpty { return result }
            XCTAssertFalse(result.finished, "Temporary starvation must never become EOF")
            XCTAssertNil(result.duration, "A forward-only stream must not invent a bitrate-based duration")
        }
        decoder.finish()
        drain(decoder, result: &result)
        return result
    }

    func testFragmentedInputMatchesFileDecodingExactly() throws {
        let url = try fixture("stereo")
        var file = Result()
        drain(OpusDecoder(fileURL: url), result: &file)
        let streamed = decode(try Data(contentsOf: url), chunk: 137)
        XCTAssertTrue(file.finished && streamed.finished)
        XCTAssertTrue(file.failures.isEmpty && streamed.failures.isEmpty)
        XCTAssertEqual(streamed.duration, 96000)
        XCTAssertEqual(streamed.pcm.count, 96000 * 2)
        XCTAssertEqual(streamed.pcm, file.pcm)
    }

    func testTinyMonoFileArrivingOneByteAtATime() throws {
        let data = try Data(contentsOf: fixture("short-mono"))
        XCTAssertLessThan(data.count, 16384)
        let result = decode(data, chunk: 1)
        XCTAssertTrue(result.finished)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.duration, 4800)
        XCTAssertEqual(result.pcm.count, 4800 * 2)
        XCTAssertGreaterThan(result.pcm.map { abs($0) }.max() ?? 0, 0.01)
    }

    func testLargeCommentsCanSpanManyNetworkChunks() throws {
        let result = decode(try Data(contentsOf: fixture("large-tags")), chunk: 777)
        XCTAssertTrue(result.finished)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.duration, 4800)
        XCTAssertEqual(result.pcm.count, 4800 * 2)
    }

    func testChainedStereoAndMonoMaintainStableOutputAndDuration() throws {
        let data = try Data(contentsOf: fixture("stereo")) + Data(contentsOf: fixture("short-mono"))
        let result = decode(data, chunk: 2048)
        XCTAssertTrue(result.finished)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.pcm.count, 100800 * 2)
        XCTAssertEqual(result.duration, 100800)
    }

    func testLocalSeekProducesExactlyTheRequestedRemainingFrames() throws {
        var result = Result()
        drain(OpusDecoder(fileURL: try fixture("stereo"), startFrame: 48000), result: &result)
        XCTAssertTrue(result.finished)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.duration, 96000)
        XCTAssertEqual(result.pcm.count, 48000 * 2)
    }

    func testStreamRestartDiscardsUpToExactTargetWithoutChangingDuration() throws {
        let data = try Data(contentsOf: fixture("stereo"))
        let full = decode(data, chunk: 4096)
        let seek = decode(data, chunk: 4096, startFrame: 48000)
        XCTAssertEqual(seek.pcm, Array(full.pcm.dropFirst(48000 * 2)))
        XCTAssertEqual(seek.duration, 96000)
    }

    func testInvalidInputReturnsAnErrorWithoutInventingAudio() {
        let result = decode(Data(repeating: 0x42, count: 2000), chunk: 103)
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertTrue(result.pcm.isEmpty)
    }

    func testCancellationWakesAStarvedDecoder() {
        let decoder = OpusDecoder()
        if case .needsData = decoder.next() {} else { XCTFail("New stream must request data") }
        decoder.cancel()
        if case .failure = decoder.next() {} else { XCTFail("Cancelled reads must terminate") }
    }

    func testTruncatedHeaderIsAnErrorAtRealEOF() {
        let result = decode(Data("OggS".utf8), chunk: 1)
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertTrue(result.pcm.isEmpty)
    }
}
