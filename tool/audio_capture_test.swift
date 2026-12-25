import AVFoundation
import Foundation

@main
struct AudioCaptureTests {
  static func main() {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("tsukiko-wav-test-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }

    do {
      let writer = try WavFileWriter(url: url, sampleRate: 16000, channels: 1, bitsPerSample: 16)
      // Write 0.5 s of 440 Hz sine wave (8000 Int16 samples = 16000 bytes).
      var samples = [Int16](repeating: 0, count: 8000)
      for i in 0..<samples.count {
        let val = sin(2.0 * Double.pi * 440.0 * Double(i) / 16000.0) * 16000.0
        samples[i] = Int16(val)
      }
      let data = samples.withUnsafeBytes { Data($0) }
      writer.append(data)
      assert(writer.writtenDataBytes == 16000)
      writer.close()

      let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
      let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
      assert(fileSize == 44 + 16000, "Expected 16044 bytes, got \(fileSize)")

      let file = try AVAudioFile(forReading: url)
      assert(file.fileFormat.sampleRate == 16000.0)
      assert(file.fileFormat.channelCount == 1)
      assert(file.length == 8000)
      print("macOS AudioCapture WavFileWriter: all checks passed")
    } catch {
      fputs("AudioCaptureTests failed: \(error)\n", stderr)
      exit(1)
    }
  }
}
