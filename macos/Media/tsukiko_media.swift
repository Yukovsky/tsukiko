// tsukiko-media: звуковые дорожки файла для приложения и tsukiko-transcribe.
//
//   tsukiko-media probe <файл>                  JSON: длительность, encoder, дорожки
//   tsukiko-media export <файл> <папка> 1,2,3   track<N>.wav: 16 кГц, моно, PCM 16 бит
//
// afconvert выбрать дорожку не умеет, а MethodChannel не виден отдельной
// программе расшифровки, поэтому это отдельный маленький исполняемый файл
// в Contents/Helpers. Не часть цели Runner: собирается в tool/sign.sh.
// Код выхода 0, иначе 2 и текст в stderr; ход экспорта: «progress=0.42».

import AVFoundation
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(2)
}

func fourcc(_ id: UInt32) -> String {
    switch id {
    case kAudioFormatMPEG4AAC: return "aac"
    case kAudioFormatMPEGLayer3: return "mp3"
    case kAudioFormatLinearPCM: return "pcm"
    case kAudioFormatAppleLossless: return "alac"
    case kAudioFormatOpus: return "opus"
    case kAudioFormatFLAC: return "flac"
    default:
        let bytes = [24, 16, 8, 0].map { UInt8((id >> UInt32($0)) & 0xff) }
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "?"
    }
}

func metadataString(_ items: [AVMetadataItem], _ id: AVMetadataIdentifier) async -> String? {
    for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id) {
        if let value = try? await item.load(.stringValue), !value.isEmpty { return value }
    }
    return nil
}

/// handler_name звуковых дорожек MP4/MOV по порядку trak (AVFoundation его не отдаёт).
/// Читается только атом moov (он маленький), сам файл не читается целиком.
/// Не MP4 или что-то не так: пустой список.
func soundHandlers(_ url: URL) -> [String] {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
    defer { try? fh.close() }
    let size = (try? fh.seekToEnd()) ?? 0
    var pos: UInt64 = 0
    var moov: Data?
    while pos + 8 <= size, moov == nil {
        try? fh.seek(toOffset: pos)
        guard let head = try? fh.read(upToCount: 16), head.count >= 8 else { return [] }
        var len = UInt64(head.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        let type = String(bytes: head[4..<8], encoding: .ascii) ?? ""
        var hdr: UInt64 = 8
        if len == 1, head.count >= 16 {
            len = head[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            hdr = 16
        } else if len == 0 {
            len = size - pos
        }
        guard len >= hdr else { return [] }
        if type == "moov" {
            guard len - hdr < 256 << 20 else { return [] }
            try? fh.seek(toOffset: pos + hdr)
            moov = try? fh.read(upToCount: Int(len - hdr))
        }
        pos += len
    }
    guard let moov else { return [] }
    let bytes = [UInt8](moov)
    func boxes(_ from: Int, _ to: Int) -> [(String, Int, Int)] {
        var out: [(String, Int, Int)] = []
        var i = from
        while i + 8 <= to {
            let len = Int(bytes[i..<i + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard len >= 8, i + len <= to else { break }
            out.append((String(bytes: bytes[i + 4..<i + 8], encoding: .ascii) ?? "", i + 8, i + len))
            i += len
        }
        return out
    }
    var names: [String] = []
    for (type, a, b) in boxes(0, bytes.count) where type == "trak" {
        for (t2, c, d) in boxes(a, b) where t2 == "mdia" {
            for (t3, e, f) in boxes(c, d) where t3 == "hdlr" && f - e >= 24 {
                guard String(bytes: bytes[e + 8..<e + 12], encoding: .ascii) == "soun" else { continue }
                var raw = Array(bytes[e + 24..<f])
                // QuickTime пишет имя с байтом длины впереди, MP4 строкой с нулём в конце.
                if let first = raw.first, Int(first) == raw.count - 1 { raw.removeFirst() }
                let name = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                names.append(name)
            }
        }
    }
    return names
}

func probe(_ url: URL) async throws {
    let asset = AVURLAsset(url: url)
    let duration = try await asset.load(.duration)
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    let encoder = await metadataString(try await asset.load(.metadata), .commonIdentifierSoftware)
    let handlers = soundHandlers(url)
    var out: [[String: Any]] = []
    for (i, track) in tracks.enumerated() {
        var channels = 1, rate = 0, codec = ""
        if let desc = try await track.load(.formatDescriptions).first,
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee
        {
            channels = Int(asbd.mChannelsPerFrame)
            rate = Int(asbd.mSampleRate)
            codec = fourcc(asbd.mFormatID)
        }
        let items = (try? await track.load(.metadata)) ?? []
        let title = await metadataString(items, .commonIdentifierTitle)
        let language = try? await track.load(.languageCode)
        out.append([
            "number": i + 1,
            "channels": channels,
            "sampleRate": rate,
            "codec": codec,
            "title": title ?? NSNull(),
            "handler": (handlers.count == tracks.count && !handlers[i].isEmpty) ? handlers[i] : NSNull(),
            "language": language ?? NSNull(),
        ])
    }
    let json: [String: Any] = [
        "durationMs": Int((duration.seconds * 1000).rounded()),
        "encoder": encoder ?? NSNull(),
        "tracks": out,
    ]
    let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
}

func wavHeader() -> Data {
    var d = Data()
    func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
    d.append("RIFF".data(using: .ascii)!); u32(0)
    d.append("WAVEfmt ".data(using: .ascii)!); u32(16)
    u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
    d.append("data".data(using: .ascii)!); u32(0)
    return d
}

func export(_ url: URL, dir: String, numbers: [Int]) async throws {
    let asset = AVURLAsset(url: url)
    let seconds = try await asset.load(.duration).seconds
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]
    let reader = try AVAssetReader(asset: asset)
    var outputs: [AVAssetReaderAudioMixOutput] = []
    var files: [FileHandle] = []
    var written: [UInt32] = []
    for n in numbers {
        guard n >= 1, n <= tracks.count else { fail("нет дорожки \(n): в файле их \(tracks.count)") }
        let output = AVAssetReaderAudioMixOutput(audioTracks: [tracks[n - 1]], audioSettings: settings)
        guard reader.canAdd(output) else { fail("дорожку \(n) нельзя прочитать") }
        reader.add(output)
        outputs.append(output)
        let path = (dir as NSString).appendingPathComponent("track\(n).wav")
        FileManager.default.createFile(atPath: path, contents: wavHeader())
        guard let handle = FileHandle(forWritingAtPath: path) else { fail("не открыть \(path)") }
        handle.seekToEndOfFile()
        files.append(handle)
        written.append(0)
    }
    guard reader.startReading() else { fail("чтение не началось: \(reader.error?.localizedDescription ?? "?")") }

    // Выходы читаются по кругу: если брать один до конца, читатель встанет
    // на остальных (у каждого свой буфер).
    var active = Set(0..<outputs.count)
    var lastShare = -1.0
    while !active.isEmpty {
        for i in active.sorted() {
            guard let sample = outputs[i].copyNextSampleBuffer() else {
                active.remove(i)
                continue
            }
            if let block = CMSampleBufferGetDataBuffer(sample) {
                let length = CMBlockBufferGetDataLength(block)
                var data = Data(count: length)
                let status = data.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
                }
                if status == kCMBlockBufferNoErr {
                    files[i].write(data)
                    written[i] += UInt32(length)
                }
            }
            if seconds > 0 {
                let share = min(1, CMSampleBufferGetPresentationTimeStamp(sample).seconds / seconds)
                if share - lastShare >= 0.01 {
                    lastShare = share
                    FileHandle.standardError.write(String(format: "progress=%.2f\n", share).data(using: .utf8)!)
                }
            }
        }
    }
    if reader.status != .completed {
        fail("чтение прервалось: \(reader.error?.localizedDescription ?? "статус \(reader.status.rawValue)")")
    }
    for (i, handle) in files.enumerated() {
        func put(_ v: UInt32, at offset: UInt64) {
            var x = v.littleEndian
            handle.seek(toFileOffset: offset)
            handle.write(Data(bytes: &x, count: 4))
        }
        put(36 + written[i], at: 4)
        put(written[i], at: 40)
        try handle.close()
    }
    FileHandle.standardError.write("progress=1.00\n".data(using: .utf8)!)
}

let args = CommandLine.arguments
do {
    switch args.count > 1 ? args[1] : "" {
    case "probe" where args.count == 3:
        try await probe(URL(fileURLWithPath: args[2]))
    case "export" where args.count == 5:
        let numbers = args[4].split(separator: ",").compactMap { Int($0) }
        if numbers.isEmpty { fail("не указаны дорожки") }
        try await export(URL(fileURLWithPath: args[2]), dir: args[3], numbers: numbers)
    default:
        fail("использование: tsukiko-media probe <файл> | export <файл> <папка> <n1,n2,…>")
    }
} catch {
    fail("\(error.localizedDescription)")
}
