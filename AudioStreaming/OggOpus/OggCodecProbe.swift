import Foundation

/// Identification packets live on the first Ogg page. MIME types identify only
/// the container; this probe makes no assumption about URL extensions or rate.
enum OggCodecProbe {
    enum Result { case needsData, opus, vorbis, unsupported }

    static func inspect(_ data: Data) -> Result {
        let bytes = [UInt8](data.prefix(65536))
        guard bytes.count >= 27 else { return .needsData }
        guard bytes.starts(with: Array("OggS".utf8)), bytes[4] == 0,
              bytes[5] & 2 != 0, bytes[5] & 1 == 0 else { return .unsupported }
        let segments = Int(bytes[26])
        guard segments > 0 else { return .unsupported }
        let body = 27 + segments
        guard bytes.count >= body else { return .needsData }
        var packetSize = 0
        var complete = false
        for size in bytes[27..<body] {
            packetSize += Int(size)
            if size < 255 { complete = true; break }
        }
        // Both supported codecs require their identification packet on the BOS page.
        guard complete, packetSize >= 8 else { return .unsupported }
        guard bytes.count >= body + packetSize else { return .needsData }
        let packet = bytes[body..<(body + packetSize)]
        if packet.starts(with: Array("OpusHead".utf8)) { return .opus }
        if packet.starts(with: [1] + Array("vorbis".utf8)) { return .vorbis }
        return .unsupported
    }
}
