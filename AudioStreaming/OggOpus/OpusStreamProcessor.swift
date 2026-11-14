import AVFoundation

/// Feeds the existing renderer from real Opus PCM. Only the codec's blocking
/// byte reads run elsewhere; conversion, queue accounting and player callbacks
/// retain AudioStreaming's source-queue ownership.
final class OpusStreamProcessor {
    var processorCallback: ((FileStreamProcessorEffect) -> Void)?

    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputFormat: AVAudioFormat
    private let inputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                           channels: 2, interleaved: true)!
    private var decoder: OpusDecoder
    private var converter: AVAudioConverter?
    private var finished = false

    init(playerContext: AudioPlayerContext, rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription) {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        var asbd = outputAudioFormat
        outputFormat = AVAudioFormat(streamDescription: &asbd)!
        decoder = OpusDecoder(fileURL: playerContext.audioReadingEntry?.localFileURL)
        converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        // Identification precedes decoder readiness: truncated Opus headers must
        // still follow the Opus error path when the source reaches EOF.
        if let entry = playerContext.audioReadingEntry {
            entry.lock.lock()
            entry.audioStreamState.isOpus = true
            entry.lock.unlock()
        }
    }

    func cancel() { decoder.cancel() }

    func parse(_ data: Data) -> OSStatus {
        if finished { return noErr }
        for offset in stride(from: 0, to: data.count, by: 65536) {
            if shouldYield { return noErr }
            decoder.append(data.subdata(in: offset..<min(offset + 65536, data.count)))
            let result = drain()
            if result != noErr || finished || shouldYield { return result }
        }
        return noErr
    }

    func finish() -> OSStatus {
        if finished { return noErr }
        decoder.finish()
        return drain()
    }

    func seek() {
        guard let entry = playerContext.audioReadingEntry else { return }
        entry.seekRequest.lock.lock()
        let requested = entry.seekRequest.time
        entry.seekRequest.lock.unlock()
        guard requested.isFinite, requested >= 0, requested < Double(Int64.max) / 48000 else { return }
        let duration = entry.duration()
        let target = duration > 0 ? min(requested, duration) : requested
        decoder.cancel()
        decoder = OpusDecoder(fileURL: entry.localFileURL, startFrame: Int64(target * 48000))
        converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        finished = false
        entry.reset()
        entry.lock.lock()
        entry.seekTime = target
        entry.lock.unlock()
        rendererContext.resetBuffers()
        rendererContext.waitingForDataAfterSeekFrameCount.write { $0 = 0 }
        playerContext.setInternalState(to: .waitingForDataAfterSeek)
        // HTTP inputs are reopened with the original headers by their source.
        // Never guess a compressed byte offset from a nominal bitrate.
        entry.seek(at: 0)
    }

    private func drain() -> OSStatus {
        while true {
            switch decoder.next() {
            case let .format(totalFrames):
                guard let entry = playerContext.audioReadingEntry, converter != nil else {
                    return kAudioFileStreamError_UnsupportedDataFormat
                }
                entry.lock.lock()
                entry.audioStreamFormat = inputFormat.streamDescription.pointee
                entry.sampleRate = 48000
                entry.packetDuration = 1 / 48000
                entry.audioStreamState.isOpus = true
                if let totalFrames { entry.audioStreamState.opusDuration = Double(totalFrames) / 48000 }
                entry.audioStreamState.processedDataFormat = true
                entry.audioStreamState.readyForDecoding = true
                entry.lock.unlock()
            case let .audio(samples):
                if shouldYield { return noErr }
                let status = convert(samples)
                if status != noErr { return status }
            case .needsData:
                return noErr
            case let .finished(totalFrames):
                guard !shouldYield else { return noErr }
                let status = convert(nil)
                guard status == noErr else { return status }
                if let entry = playerContext.audioReadingEntry {
                    entry.lock.lock()
                    entry.audioStreamState.opusDuration = Double(totalFrames) / 48000
                    entry.lock.unlock()
                }
                finished = true
                return noErr
            case .failure:
                return kAudioFileStreamError_InvalidFile
            }
            if shouldYield { return noErr }
        }
    }

    private var shouldYield: Bool {
        let state = playerContext.internalState
        if state == .disposed || state == .pendingNext || state == .stopped || state == .error { return true }
        if let entry = playerContext.audioPlayingEntry {
            entry.lock.lock()
            let formatReady = entry.audioStreamState.processedDataFormat
            entry.lock.unlock()
            entry.seekRequest.lock.lock()
            let requested = entry.seekRequest.requested
            entry.seekRequest.lock.unlock()
            if requested && formatReady {
                processorCallback?(.processSource)
                return true
            }
        }
        return false
    }

    /// nil drains the resampler with endOfStream, preserving the final samples.
    private func convert(_ samples: [Float]?) -> OSStatus {
        guard let converter else { return kAudioFileStreamError_UnsupportedDataFormat }
        var input: AVAudioPCMBuffer?
        if let samples {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count / 2)),
                  let destination = buffer.audioBufferList.pointee.mBuffers.mData else {
                return kAudioFileStreamError_UnspecifiedError
            }
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBytes { bytes in destination.copyMemory(from: bytes.baseAddress!, byteCount: bytes.count) }
            input = buffer
        }
        let capacity = AVAudioFrameCount(ceil(4096 * outputFormat.sampleRate / 48000) + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return kAudioFileStreamError_UnspecifiedError
        }
        var supplied = false
        while true {
            if shouldYield { return noErr }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if let input, !supplied {
                    supplied = true
                    inputStatus.pointee = .haveData
                    return input
                }
                inputStatus.pointee = samples == nil ? .endOfStream : .noDataNow
                return nil
            }
            if status == .error { return kAudioFileStreamError_InvalidFile }
            if output.frameLength > 0, !write(output) { return noErr }
            if status == .endOfStream || status == .inputRanDry || output.frameLength == 0 { return noErr }
        }
    }

    private func write(_ pcm: AVAudioPCMBuffer) -> Bool {
        guard let entry = playerContext.audioReadingEntry,
              let source = pcm.audioBufferList.pointee.mBuffers.mData else { return false }
        let bytesPerFrame = Int(outputFormat.streamDescription.pointee.mBytesPerFrame)
        var offset = 0
        while offset < pcm.frameLength {
            if shouldYield { return false }
            rendererContext.lock.lock()
            let buffer = rendererContext.bufferContext
            let free = Int(buffer.totalFrameCount - buffer.frameUsedCount)
            if free == 0 {
                rendererContext.waiting.write { $0 = true }
                rendererContext.lock.unlock()
                if shouldYield {
                    rendererContext.waiting.write { $0 = false }
                    return false
                }
                rendererContext.packetsSemaphore.wait()
                rendererContext.waiting.write { $0 = false }
                continue
            }
            let end = Int((buffer.frameStartIndex + buffer.frameUsedCount) % buffer.totalFrameCount)
            let count = min(free, Int(pcm.frameLength) - offset, Int(buffer.totalFrameCount) - end)
            guard let destination = rendererContext.audioBuffer.mData else {
                rendererContext.lock.unlock()
                return false
            }
            destination.advanced(by: end * bytesPerFrame).copyMemory(from: source.advanced(by: offset * bytesPerFrame), byteCount: count * bytesPerFrame)
            buffer.frameUsedCount += UInt32(count)
            entry.lock.lock()
            entry.framesState.queued += count
            entry.lock.unlock()
            rendererContext.lock.unlock()
            offset += count
        }
        return true
    }
}
