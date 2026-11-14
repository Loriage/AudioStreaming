import AudioCodecs
import Foundation

/// A bounded push/pull interface around libopusfile's blocking input contract.
/// The codec alone runs on a worker. All player and renderer state stays on the
/// existing source queue. The worker never invents PCM for starvation or errors.
final class OpusDecoder {
    enum Output {
        case format(totalFrames: Int64?)
        case audio([Float]) // interleaved stereo, 48 kHz
        case needsData
        case finished(totalFrames: Int64)
        case failure(Int32)
    }

    private let state: State

    /// A file input supports sample-accurate seeking through libopusfile.
    /// A streamed input restarts at byte zero and discards PCM up to startFrame.
    init(fileURL: URL? = nil, startFrame: Int64 = 0) {
        let state = State(fileURL: fileURL, startFrame: max(0, startFrame))
        self.state = state
        DispatchQueue(label: "AudioStreaming.opus.decoder", qos: .userInitiated).async {
            state.run()
        }
    }

    deinit { state.cancel() }

    /// Feed at most 64 KiB, after next() returned needsData. File inputs ignore
    /// the source's duplicate bytes and read the actual file with seek support.
    func append(_ data: Data) { state.append(data) }
    func finish() { state.finish() }
    func cancel() { state.cancel() }
    func next() -> Output { state.next() }

    private final class State {
        let fileURL: URL?
        let startFrame: Int64
        let condition = NSCondition()
        var input = Data()
        var inputOffset = 0
        var inputEnded = false
        var cancelled = false
        var awaitingInput = false
        var pending: Output?
        var terminal: Output?

        init(fileURL: URL?, startFrame: Int64) {
            self.fileURL = fileURL
            self.startFrame = startFrame
        }

        func append(_ data: Data) {
            guard fileURL == nil else { return }
            condition.lock(); defer { condition.unlock() }
            guard !cancelled, !inputEnded, terminal == nil else { return }
            precondition(data.count <= 65536 && inputOffset == input.count)
            input = data
            inputOffset = 0
            awaitingInput = false
            condition.broadcast()
        }

        func finish() {
            condition.lock(); defer { condition.unlock() }
            inputEnded = true
            awaitingInput = false
            condition.broadcast()
        }

        func cancel() {
            condition.lock(); defer { condition.unlock() }
            cancelled = true
            pending = nil
            input = Data()
            inputOffset = 0
            condition.broadcast()
        }

        func next() -> Output {
            condition.lock(); defer { condition.unlock() }
            while !cancelled && pending == nil && terminal == nil && !awaitingInput {
                condition.wait()
            }
            if cancelled { return .failure(-128) }
            if let result = pending {
                pending = nil
                condition.broadcast()
                return result
            }
            return terminal ?? .needsData
        }

        func emit(_ output: Output, terminal isTerminal: Bool = false) -> Bool {
            condition.lock(); defer { condition.unlock() }
            while pending != nil && !cancelled { condition.wait() }
            guard !cancelled else { return false }
            if isTerminal { terminal = output } else { pending = output }
            condition.broadcast()
            return true
        }

        func read(into destination: UnsafeMutablePointer<UInt8>, count: Int) -> Int32 {
            condition.lock(); defer { condition.unlock() }
            while inputOffset == input.count && !inputEnded && !cancelled {
                awaitingInput = true
                condition.broadcast()
                condition.wait()
            }
            awaitingInput = false
            if cancelled { return -1 }
            let amount = min(count, input.count - inputOffset)
            if amount == 0 { return 0 } // only a real finish() reaches EOF
            input.withUnsafeBytes { bytes in
                destination.update(from: bytes.baseAddress!.advanced(by: inputOffset).assumingMemoryBound(to: UInt8.self), count: amount)
            }
            inputOffset += amount
            return Int32(amount)
        }

        func run() {
            var error: Int32 = 0
            let decoder: OpaquePointer?
            if let fileURL {
                decoder = fileURL.path.withCString { ASOpusOpenFile($0, &error) }
            } else {
                decoder = ASOpusOpenStream(Unmanaged.passUnretained(self).toOpaque(), { context, bytes, count in
                    guard let context, let bytes, count > 0 else { return -1 }
                    return Unmanaged<State>.fromOpaque(context).takeUnretainedValue().read(into: bytes, count: Int(count))
                }, &error)
            }
            guard let decoder else {
                _ = emit(.failure(error), terminal: true)
                return
            }
            defer { ASOpusClose(decoder) }
            let total = ASOpusTotalFrames(decoder)
            guard emit(.format(totalFrames: total >= 0 ? total : nil)) else { return }
            var position: Int64 = 0
            if fileURL != nil && startFrame > 0 {
                let target = total >= 0 ? min(startFrame, total) : startFrame
                let status = ASOpusSeek(decoder, target)
                guard status == 0 else {
                    _ = emit(.failure(status), terminal: true)
                    return
                }
                position = target
            }
            var pcm = [Float](repeating: 0, count: 4096 * 2)
            while true {
                condition.lock()
                let shouldStop = cancelled
                condition.unlock()
                if shouldStop { return }
                let frames = pcm.withUnsafeMutableBufferPointer { ASOpusReadStereo(decoder, $0.baseAddress, 4096) }
                if frames < 0 {
                    _ = emit(.failure(frames), terminal: true)
                    return
                }
                if frames == 0 {
                    _ = emit(.finished(totalFrames: total >= 0 ? total : position), terminal: true)
                    return
                }
                let skip = min(Int64(frames), max(0, startFrame - position))
                position += Int64(frames)
                if skip < frames {
                    let audio = Array(pcm[(Int(skip) * 2)..<(Int(frames) * 2)])
                    if !emit(.audio(audio)) { return }
                }
            }
        }
    }
}
