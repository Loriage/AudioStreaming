import AVFoundation
import XCTest
@testable import AudioStreaming

@MainActor
final class OpusPlayerTests: XCTestCase {
    private func fixture() throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/stereo", withExtension: "opus"))
    }

    private func eventually(_ condition: () -> Bool, timeout: TimeInterval = 8) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "Playback condition timed out")
    }

    func testLocalOpusPauseSeekResumeAndNaturalEnd() async throws {
        let player = AudioPlayer()
        XCTAssertFalse(player.isSeekable, "An unopened player has no seekable stream")
        let observer = OpusPlayerObserver()
        player.delegate = observer
        player.volume = 0
        defer { player.stop() }
        player.play(url: try fixture())
        try await eventually { player.progress > 0.05 && player.isSeekable }
        XCTAssertEqual(player.duration, 2, accuracy: 0.01)
        player.pause()
        player.seek(to: 1)
        try await Task.sleep(nanoseconds: 100_000_000)
        player.resume()
        try await eventually { player.progress > 1.1 }
        try await eventually { observer.ends.count == 1 }
        XCTAssertTrue(observer.errors.isEmpty, "\(observer.errors)")
        XCTAssertEqual(observer.ends.first?.reason, .eof)
        XCTAssertEqual(try XCTUnwrap(observer.ends.first?.duration), 2, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(observer.ends.first?.progress), 2, accuracy: 0.05)
    }

    func testTwoQueuedOpusFilesBothReachTheirEnd() async throws {
        let url = try fixture()
        try await assertQueuedPlayback([url, url])
    }

    func testOpusAACOpusQueueFinishesEveryTrackInOrder() async throws {
        let opus = try fixture()
        let aac = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/stereo-aac", withExtension: "m4a"))
        try await assertQueuedPlayback([opus, aac, opus])
    }

    func testAACOpusAACQueueFinishesEveryTrackInOrder() async throws {
        let opus = try fixture()
        let aac = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/stereo-aac", withExtension: "m4a"))
        try await assertQueuedPlayback([aac, opus, aac])
    }

    private func assertQueuedPlayback(_ urls: [URL]) async throws {
        let player = AudioPlayer()
        let observer = OpusPlayerObserver()
        player.delegate = observer
        player.volume = 0
        defer { player.stop() }
        player.play(url: try XCTUnwrap(urls.first))
        try await eventually { player.progress > 0.05 }
        player.queue(urls: Array(urls.dropFirst()))
        try await eventually({ observer.ends.count >= urls.count }, timeout: Double(urls.count) * 2 + 5)
        XCTAssertTrue(observer.errors.isEmpty, "\(observer.errors)")
        XCTAssertEqual(observer.starts.map(\.id), urls.map(\.absoluteString))
        XCTAssertEqual(observer.ends.map { $0.id.id }, urls.map(\.absoluteString))
        XCTAssertEqual(observer.starts, observer.ends.map(\.id))
        for (index, id) in observer.starts.enumerated() {
            XCTAssertFalse(observer.starts.prefix(index).contains(id), "Repeated URLs must remain distinct queue entries")
        }
        // stopReason describes the player, which keeps running at intermediate
        // handoffs. Only the end of the entire queue must report EOF.
        XCTAssertEqual(observer.ends.last?.reason, .eof)
        for (end, url) in zip(observer.ends, urls) {
            // AAC can expose a priming/padding fraction; Opus must retain the
            // exact trimmed duration even after switching decoder paths.
            XCTAssertEqual(end.duration, 2, accuracy: url.pathExtension == "opus" ? 0.01 : 0.05)
            XCTAssertEqual(end.progress, 2, accuracy: 0.05)
        }
    }

    func testHTTPStreamSeekPreservesAuthentication() async throws {
        let server = try OpusHTTPServer(body: Data(contentsOf: fixture()))
        try server.start()
        defer { server.stop() }
        let player = AudioPlayer()
        let observer = OpusPlayerObserver()
        player.delegate = observer
        player.volume = 0
        defer { player.stop() }
        player.play(url: server.url, headers: ["X-Test-Token": "opus-fixture"])
        try await eventually { player.progress > 0.05 && player.isSeekable }
        player.seek(to: 1)
        try await eventually { player.progress > 1.1 }
        try await eventually { observer.ends.count == 1 }
        XCTAssertTrue(observer.errors.isEmpty, "\(observer.errors)")
        XCTAssertEqual(server.unauthorizedRequests, 0)
        XCTAssertGreaterThan(server.requestCount, 2)
        XCTAssertEqual(try XCTUnwrap(observer.ends.first?.progress), 2, accuracy: 0.05)
    }

    func testChunkedHTTPBodyReachesTheTrueEnd() async throws {
        let server = try OpusHTTPServer(body: Data(contentsOf: fixture()), chunked: true)
        try server.start()
        defer { server.stop() }
        let player = AudioPlayer()
        let observer = OpusPlayerObserver()
        player.delegate = observer
        player.volume = 0
        defer { player.stop() }
        player.play(url: server.url, headers: ["X-Test-Token": "opus-fixture"])
        try await eventually { observer.ends.count == 1 }
        XCTAssertTrue(observer.errors.isEmpty, "\(observer.errors)")
        XCTAssertEqual(try XCTUnwrap(observer.ends.first?.progress), 2, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(observer.ends.first?.duration), 2, accuracy: 0.01)
    }

    func testTruncatedHTTPHeadersRaiseAnErrorInsteadOfFinishingSilently() async throws {
        let bytes = try Data(contentsOf: fixture())
        let server = try OpusHTTPServer(body: Data(bytes.prefix(47))) // OpusHead, no OpusTags or audio
        try server.start()
        defer { server.stop() }
        let player = AudioPlayer()
        let observer = OpusPlayerObserver()
        player.delegate = observer
        player.volume = 0
        defer { player.stop() }
        player.play(url: server.url, headers: ["X-Test-Token": "opus-fixture"])
        try await eventually({ !observer.errors.isEmpty }, timeout: 2)
        XCTAssertTrue(observer.ends.isEmpty, "An incomplete header is an error, not a natural end")
    }

    func testInvalidOpusDoesNotPreventPlayingTheNextTrack() async throws {
        let valid = try fixture()
        var bytes = try Data(contentsOf: valid)
        bytes[36] = 0xFF // corrupt the identification page and its CRC
        let broken = FileManager.default.temporaryDirectory.appendingPathComponent("opus-broken-\(UUID()).opus")
        try bytes.write(to: broken)
        defer { try? FileManager.default.removeItem(at: broken) }
        let player = AudioPlayer()
        let observer = OpusPlayerObserver()
        player.delegate = observer
        player.volume = 0
        defer { player.stop() }
        player.play(url: broken)
        try await eventually { !observer.errors.isEmpty }
        let errorCount = observer.errors.count
        player.play(url: valid)
        try await eventually { player.progress > 0.05 }
        try await eventually { !observer.ends.isEmpty && observer.ends.last!.progress > 1.9 }
        XCTAssertEqual(observer.errors.count, errorCount)
    }
}

private final class OpusPlayerObserver: AudioPlayerDelegate {
    struct End { let id: AudioEntryId; let reason: AudioPlayerStopReason; let progress: Double; let duration: Double }
    var starts: [AudioEntryId] = []
    var ends: [End] = []
    var errors: [AudioPlayerError] = []
    func audioPlayerDidStartPlaying(player: AudioPlayer, with entryId: AudioEntryId) { starts.append(entryId) }
    func audioPlayerDidFinishBuffering(player: AudioPlayer, with entryId: AudioEntryId) {}
    func audioPlayerStateChanged(player: AudioPlayer, with newState: AudioPlayerState, previous: AudioPlayerState) {}
    func audioPlayerDidFinishPlaying(player: AudioPlayer, entryId: AudioEntryId, stopReason: AudioPlayerStopReason,
                                   progress: Double, duration: Double) {
        ends.append(End(id: entryId, reason: stopReason, progress: progress, duration: duration))
    }
    func audioPlayerUnexpectedError(player: AudioPlayer, error: AudioPlayerError) { errors.append(error) }
    func audioPlayerDidCancel(player: AudioPlayer, queuedItems: [AudioEntryId]) {}
    func audioPlayerDidReadMetadata(player: AudioPlayer, metadata: [String: String]) {}
}
