import AVFoundation
import XCTest
@testable import AudioStreaming

final class OpusPlaybackTests: XCTestCase {
    func testOpusProducesAudioThroughThePlayerPipeline() throws {
        try assertPlayback(fixture: "stereo", expectedFrames: 88200)
    }

    func testBytesOverrideAnIncorrectOrMissingMIMEHint() throws {
        try assertPlayback(fixture: "stereo", expectedFrames: 88200, hint: kAudioFileMP3Type)
        try assertPlayback(fixture: "short-mono", expectedFrames: 4410, hint: 0, chunkSize: 1)
    }

    func testShortOpusHasNoMinimumCompressedSizeGate() throws {
        try assertPlayback(fixture: "short-mono", expectedFrames: 4410)
    }

    func testGaplessAACAndOpusCommitExactlyTheirOwnFramesAcrossTransitions() throws {
        let aac = try GaplessFixture.data("aac.m4a")
        let opusURL = try XCTUnwrap(Bundle.module.url(forResource: "OpusFixtures/short-mono", withExtension: "opus"))
        let opus = try Data(contentsOf: opusURL)
        // Keep all three entries in the same ring buffer so the two boundaries are exact.
        let harness = DecodeHarness(bufferSeconds: 10)
        let tracks = [("first", aac, kAudioFileM4AType, 44100),
                      ("opus", opus, kAudioFileOggType, 4410),
                      ("last", aac, kAudioFileM4AType, 44100)]
        var total = 0
        for (name, data, hint, frames) in tracks {
            let source = StubAudioSource(length: data.count, audioFileHint: hint)
            let entry = AudioEntry(source: source, entryId: AudioEntryId(id: name), outputAudioFormat: harness.outputFormat)
            harness.playerContext.audioReadingEntry = entry
            if harness.playerContext.audioPlayingEntry == nil { harness.playerContext.audioPlayingEntry = entry }
            XCTAssertEqual(harness.processor.openFileStream(with: hint), noErr)
            defer { harness.processor.closeFileStreamIfNeeded() }
            XCTAssertEqual(harness.processor.parseFileStreamBytes(data: data), noErr)
            XCTAssertEqual(harness.processor.finishStream(), noErr)
            total += frames
            XCTAssertEqual(entry.framesState.queued, frames, name)
            XCTAssertEqual(Int(harness.rendererContext.bufferContext.frameUsedCount), total, name)
        }
        XCTAssertTrue(harness.raisedErrors.isEmpty, "\(harness.raisedErrors)")
    }

    private func assertPlayback(fixture: String, expectedFrames: Int, hint: AudioFileTypeID = kAudioFileOggType,
                                chunkSize: Int = 4096) throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "OpusFixtures/\(fixture)", withExtension: "opus"))
        let data = try Data(contentsOf: url)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100,
                                               channels: 2, interleaved: true))
        let context = AudioPlayerContext()
        let renderer = AudioRendererContext(configuration: .default, outputAudioFormat: format)
        defer { renderer.clean() }
        let processor = AudioFileStreamProcessor(playerContext: context, rendererContext: renderer,
                                                outputAudioFormat: format.basicStreamDescription)
        let entry = AudioEntry(source: OpusFixtureSource(length: data.count), entryId: AudioEntryId(id: "opus"),
                               outputAudioFormat: format)
        context.audioReadingEntry = entry
        context.setInternalState(to: .playing)
        var errors: [AudioPlayerError] = []
        processor.fileStreamCallback = { if case let .raiseError(error) = $0 { errors.append(error) } }
        XCTAssertEqual(processor.openFileStream(with: hint), noErr)
        defer { processor.closeFileStreamIfNeeded() }
        for start in stride(from: 0, to: data.count, by: chunkSize) {
            let chunk = data.subdata(in: start..<min(start + chunkSize, data.count))
            XCTAssertEqual(processor.parseFileStreamBytes(data: chunk), noErr)
        }
        XCTAssertEqual(processor.finishStream(), noErr)
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        XCTAssertEqual(entry.framesState.queued, expectedFrames, "Pre-skip, resampling and EOF must preserve the exact duration")
        XCTAssertEqual(entry.duration(), Double(expectedFrames) / 44100, accuracy: 1.0 / 48000)
        if let samples = renderer.audioBuffer.mData?.assumingMemoryBound(to: Float.self), entry.framesState.queued > 0 {
            let pcm = UnsafeBufferPointer(start: samples, count: entry.framesState.queued * 2)
            XCTAssertGreaterThan(pcm.map { abs($0) }.max() ?? 0, 0.01, "Decoded audio must not be fabricated silence")
        }
    }
}

private final class OpusFixtureSource: CoreAudioStreamSource {
    let position = 0
    let length: Int
    weak var delegate: AudioStreamSourceDelegate?
    let audioFileHint = kAudioFileOggType
    let underlyingQueue = DispatchQueue(label: "opus-fixture")
    init(length: Int) { self.length = length }
    func close() {}
    func suspend() {}
    func resume() {}
    func seek(at _: Int) {}
}
